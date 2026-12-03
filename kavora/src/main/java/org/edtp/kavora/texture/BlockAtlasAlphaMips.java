/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.texture;

import com.mojang.blaze3d.platform.NativeImage;
import com.mojang.blaze3d.platform.Transparency;
import net.minecraft.client.renderer.texture.MipmapGenerator;
import net.minecraft.client.renderer.texture.MipmapStrategy;
import net.minecraft.client.renderer.texture.SpriteContents;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.resources.Identifier;
import org.edtp.kavora.mixin.SpriteAtlasAccessor;
import org.edtp.kavora.mixin.SpriteContentsAccessor;
import org.edtp.kavora.sdk.RemixAPI;
import org.edtp.kavora.sdk.TextureBatchEntry;
import org.edtp.kavora.sdk.TextureFormat;
import org.edtp.kavora.sdk.TexturePatch;
import org.edtp.kavora.sdk.TexturePatchInfo;

import java.lang.foreign.Arena;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.IntFunction;

/** Minecraft's per-sprite alpha mip chain, applied to the existing block albedo atlas. */
final class BlockAtlasAlphaMips {
    private BlockAtlasAlphaMips() {}

    static int firstFrame(SpriteContents contents) {
        var animation = ((SpriteContentsAccessor) contents).getAnimation();
        return animation == null ? 0 : animation.frames.getFirst().index;
    }

    static Map<Identifier, SpriteMips> uploadInitial(RemixAPI api, TextureAtlas atlas, long handle) {
        Map<Identifier, SpriteMips> animated = new HashMap<>();
        if (handle == 0) return animated;

        try (Arena arena = Arena.ofConfined()) {
            List<TexturePatch> patches = new ArrayList<>();
            for (TextureAtlasSprite sprite : ((SpriteAtlasAccessor) atlas).getSprites().values()) {
                SpriteContents contents = sprite.contents();
                if (contents.transparency().isOpaque()) continue;

                var source = (SpriteContentsAccessor) contents;
                SpriteMips mips = capture(contents.name(), source.getMipImages(), source.getMipmapStrategy(),
                        source.getAlphaCutoffBias(), contents.transparency(), contents.width(), contents.height(),
                        SpriteAtlasContent.x(sprite), SpriteAtlasContent.y(sprite), sprite.getX(), sprite.getY());
                if (mips.levels.isEmpty()) continue;

                int frame = firstFrame(contents);
                mips.append(frame, frame, 0f, patches, size -> arena.allocate(size).asByteBuffer());
                if (contents.isAnimated()) animated.put(contents.name(), mips);
            }
            if (!patches.isEmpty()) {
                TextureBatchEntry entry = new TextureBatchEntry();
                entry.handle = handle;
                entry.patches = patches.toArray(TexturePatch[]::new);
                TexturePatchInfo batch = new TexturePatchInfo();
                batch.entries = new TextureBatchEntry[] { entry };
                api.updateTextureFromMemory(batch);
            }
        }
        return animated;
    }

    static SpriteMips capture(Identifier name, NativeImage[] vanilla, MipmapStrategy strategy, float cutoffBias,
            Transparency transparency, int width, int height, int x, int y, int left, int top) {
        int maxMip = 31 - Integer.numberOfLeadingZeros(Math.min(width, height));
        int columns = vanilla[0].getWidth() / width;
        int rows = vanilla[0].getHeight() / height;
        while (maxMip > 0 && (Math.ceilDiv(left, 1 << maxMip) >= (2 * x + width - left) >> maxMip
                || Math.ceilDiv(top, 1 << maxMip) >= (2 * y + height - top) >> maxMip)) {
            maxMip--;
        }

        NativeImage[] generated = null;
        int framePitchX = width;
        int framePitchY = height;
        NativeImage baseCopy = null;
        try {
            if (maxMip >= vanilla.length) {
                int alignment = 1 << maxMip;
                // With low client mip settings, non-power-of-two frame strips can need extra
                // levels. Repeat the edge texels so those levels cannot mix unrelated frames.
                if (columns > 1) framePitchX = Math.ceilDiv(width, alignment) * alignment;
                if (rows > 1) framePitchY = Math.ceilDiv(height, alignment) * alignment;
                baseCopy = copySource(vanilla[0], width, height, columns, rows, framePitchX, framePitchY);
                // The generator can modify its input images. A private base also keeps Minecraft's
                // current mip chain untouched while it supplies the levels it already made.
                generated = MipmapGenerator.generateMipLevels(name, new NativeImage[] { baseCopy }, maxMip,
                        strategy, cutoffBias, transparency);
            }

            List<Level> levels = new ArrayList<>(maxMip);
            for (int mip = 1; mip <= maxMip; mip++) {
                int cell = 1 << mip;
                // Own only complete footprint cells, including the stitcher's edge padding.
                int patchX = Math.ceilDiv(left, cell), patchY = Math.ceilDiv(top, cell);
                int patchWidth = ((2 * x + width - left) >> mip) - patchX;
                int patchHeight = ((2 * y + height - top) >> mip) - patchY;
                if (patchWidth <= 0 || patchHeight <= 0) continue;

                boolean existing = mip < vanilla.length;
                NativeImage image = existing ? vanilla[mip] : generated[mip];
                ByteBuffer rgba = image.getPixelBytes();
                byte[] alpha = new byte[image.getWidth() * image.getHeight()];
                for (int pixel = 0; pixel < alpha.length; pixel++) alpha[pixel] = rgba.get(pixel * 4 + 3);

                int sourceX = ((patchX << mip) + cell / 2 - x) >> mip;
                int sourceY = ((patchY << mip) + cell / 2 - y) >> mip;
                int sampleWidth = (existing || framePitchX == width) ? width >> mip : Math.ceilDiv(width, cell);
                int sampleHeight = (existing || framePitchY == height) ? height >> mip : Math.ceilDiv(height, cell);
                levels.add(new Level(mip, patchX, patchY, patchWidth, patchHeight, sourceX, sourceY,
                        sampleWidth, sampleHeight, existing ? width : framePitchX, existing ? height : framePitchY,
                        image.getWidth(), alpha));
            }
            return new SpriteMips(columns, levels);
        } finally {
            if (generated != null) {
                for (int mip = 1; mip < generated.length; mip++) generated[mip].close();
            }
            if (baseCopy != null) baseCopy.close();
        }
    }

    private static NativeImage copySource(NativeImage source, int width, int height, int columns, int rows,
            int framePitchX, int framePitchY) {
        NativeImage copy = new NativeImage(columns * framePitchX, rows * framePitchY, false);
        try {
            if (copy.getWidth() == source.getWidth() && copy.getHeight() == source.getHeight()) {
                copy.copyFrom(source);
            } else {
                for (int y = 0; y < copy.getHeight(); y++) {
                    int sy = y / framePitchY * height + Math.min(y % framePitchY, height - 1);
                    for (int x = 0; x < copy.getWidth(); x++) {
                        int sx = x / framePitchX * width + Math.min(x % framePitchX, width - 1);
                        copy.setPixel(x, y, source.getPixel(sx, sy));
                    }
                }
            }
            return copy;
        } catch (RuntimeException | Error failure) {
            copy.close();
            throw failure;
        }
    }

    record SpriteMips(int columns, List<Level> levels) {
        void append(int current, int next, float blend, List<TexturePatch> patches, IntFunction<ByteBuffer> allocate) {
            for (Level level : levels) level.append(columns, current, next, blend, patches, allocate);
        }
    }

    record Level(int mip, int x, int y, int width, int height, int sourceX, int sourceY,
                 int sampleWidth, int sampleHeight, int sourceFrameWidth, int sourceFrameHeight,
                 int stride, byte[] alpha) {
        void append(int columns, int current, int next, float blend, List<TexturePatch> patches,
                IntFunction<ByteBuffer> allocate) {
            int currentX = ((current % columns) * sourceFrameWidth) >> mip;
            int currentY = ((current / columns) * sourceFrameHeight) >> mip;
            int nextX = ((next % columns) * sourceFrameWidth) >> mip;
            int nextY = ((next / columns) * sourceFrameHeight) >> mip;
            TexturePatch patch = new TexturePatch();
            patch.mipLevel = mip;
            patch.dstX = x;
            patch.dstY = y;
            patch.width = width;
            patch.height = height;
            patch.rowPitch = width;
            patch.format = TextureFormat.R8_UNORM;
            patch.pixelData = allocate.apply(width * height);
            for (int dy = 0; dy < height; dy++) {
                int sy = Math.clamp(sourceY + dy, 0, sampleHeight - 1);
                int a = (currentY + sy) * stride + currentX;
                int b = (nextY + sy) * stride + nextX;
                for (int dx = 0; dx < width; dx++) {
                    int sx = Math.clamp(sourceX + dx, 0, sampleWidth - 1);
                    int value = alpha[a + sx] & 255;
                    if (blend != 0f) value = Math.round(value * (1f - blend) + (alpha[b + sx] & 255) * blend);
                    patch.pixelData.put((byte) value);
                }
            }
            patch.pixelData.flip();
            patches.add(patch);
        }
    }
}

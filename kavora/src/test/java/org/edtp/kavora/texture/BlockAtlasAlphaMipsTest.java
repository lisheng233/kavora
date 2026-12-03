/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.texture;

import com.mojang.blaze3d.platform.NativeImage;
import com.mojang.blaze3d.platform.Transparency;
import net.minecraft.client.renderer.texture.MipmapGenerator;
import net.minecraft.client.renderer.texture.MipmapStrategy;
import net.minecraft.resources.Identifier;
import org.edtp.kavora.sdk.TextureFormat;
import org.edtp.kavora.sdk.TexturePatch;
import org.junit.jupiter.api.Test;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Objects;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

class BlockAtlasAlphaMipsTest {
    @Test
    void kelpFramesAndInterpolationUseVanillaCoverageWithOrWithoutClientMips() throws IOException {
        for (String name : new String[] { "kelp", "kelp_plant" }) {
            Identifier id = Identifier.withDefaultNamespace("block/" + name);
            try (var input = Objects.requireNonNull(getClass().getResourceAsStream(
                    "/assets/minecraft/textures/block/" + name + ".png"));
                 NativeImage original = NativeImage.read(input);
                 NativeImage reference = new NativeImage(original.getWidth(), original.getHeight(), false)) {
                reference.copyFrom(original);
                NativeImage[] vanilla = MipmapGenerator.generateMipLevels(id, new NativeImage[] { reference }, 4,
                        MipmapStrategy.AUTO, .1f, Transparency.TRANSPARENT);
                try {
                    var cached = captureKelp(id, vanilla);
                    var generated = captureKelp(id, new NativeImage[] { original });
                    int visibleFrames = 0;
                    int frameCount = original.getHeight() / 16;
                    for (int frame = 0; frame < frameCount; frame++) {
                        int next = (frame + 1) % frameCount;
                        boolean visible = false;
                        for (float blend : new float[] { 0f, .35f, 1f }) {
                            TexturePatch patch = patch(cached, 3, frame, next, blend);
                            assertEquals(patch.pixelData, patch(generated, 3, frame, next, blend).pixelData, name);
                            assertEquals(TextureFormat.R8_UNORM, patch.format);
                            assertEquals(2, patch.width);
                            assertEquals(2, patch.height);
                            for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) {
                                int a = vanilla[3].getPixel(x, frame * 2 + y) >>> 24;
                                int b = vanilla[3].getPixel(x, next * 2 + y) >>> 24;
                                int actual = patch.pixelData.get(y * 2 + x) & 255;
                                assertEquals(Math.round(a * (1f - blend) + b * blend), actual, name + " frame " + frame);
                                if (blend == 0f && actual > 128) visible = true;
                            }
                        }
                        if (visible) visibleFrames++;
                    }
                    assertEquals(20, frameCount);
                    assertTrue(visibleFrames > frameCount / 2, name + " visible mip-three frames " + visibleFrames);
                } finally {
                    for (int mip = 1; mip < vanilla.length; mip++) vanilla[mip].close();
                }
            }
        }
    }

    @Test
    void meanMipsKeepTranslucentFramesAndExtrudeOwnedGutters() {
        try (NativeImage source = new NativeImage(5, 10, false)) {
            source.fillRect(0, 0, 5, 5, 0x50123456);
            source.fillRect(0, 5, 5, 5, 0xa0654321);
            var mips = BlockAtlasAlphaMips.capture(Identifier.withDefaultNamespace("block/translucent"),
                    new NativeImage[] { source }, MipmapStrategy.MEAN, 0f, Transparency.TRANSLUCENT,
                    5, 5, 3, 3, 0, 0);
            TexturePatch patch = patch(mips, 2, 0, 1, .25f);
            assertEquals(0, patch.dstX);
            assertEquals(0, patch.dstY);
            assertEquals(2, patch.width);
            assertEquals(2, patch.height);
            while (patch.pixelData.hasRemaining()) assertEquals(100, patch.pixelData.get() & 255);
            assertEquals(0x50123456, source.getPixel(0, 0));
            assertEquals(0xa0654321, source.getPixel(0, 5));
        }
    }

    private static BlockAtlasAlphaMips.SpriteMips captureKelp(Identifier id, NativeImage[] images) {
        return BlockAtlasAlphaMips.capture(id, images, MipmapStrategy.AUTO, .1f, Transparency.TRANSPARENT,
                16, 16, 16, 16, 16, 16);
    }

    private static TexturePatch patch(BlockAtlasAlphaMips.SpriteMips mips, int level, int current, int next, float blend) {
        var patches = new ArrayList<TexturePatch>();
        mips.append(current, next, blend, patches, ByteBuffer::allocate);
        return patches.stream().filter(patch -> patch.mipLevel == level).findFirst().orElseThrow();
    }
}

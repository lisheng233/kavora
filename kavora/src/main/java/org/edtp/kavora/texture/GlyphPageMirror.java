/*
 * SPDX-FileCopyrightText: Copyright (c) 2024-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.texture;

import java.nio.ByteBuffer;

/**
 * CPU copy of one font page assembled from RenderPearl texture uploads.
 * Colour pages retain RGBA bytes. Intensity pages expand their red coverage
 * across all channels to match Minecraft's text shader sampling.
 * Uploads and consumers run on the render thread.
 */
public final class GlyphPageMirror {

    /** Default side of a vanilla glyph page in pixels. Mods such as ImmediatelyFast may resize it. */
    public static final int PAGE_SIZE = 256;
    private static final int CHANNELS = 4;

    /** Implemented by the glyph atlas texture, so the page is reachable from the texture object. */
    public interface Owner {
        GlyphPageMirror kavora$glyphPageMirror();
    }

    /**
     * Shared by every page so that a page re-created under the same texture id after a
     * font reload is newer than the page it replaces: its consumer must re-upload rather
     * than keep the predecessor's slots.
     */

    private final boolean intensity;
    private byte[] data = new byte[PAGE_SIZE * PAGE_SIZE * CHANNELS];
    private int width = PAGE_SIZE;
    private int height = PAGE_SIZE;
    private long version;

    /**
     * @param intensity whether the page is an R8 texture read as coverage, which is the
     *                  case for a font whose glyphs report no colour, such as TrueType
     */
    public GlyphPageMirror(boolean intensity) {
        this.intensity = intensity;
    }

    /** Tightly packed RGBA rows, {@link #width} by {@link #height}. Mutated in place by {@link #blit}. */
    public byte[] data() {
        return data;
    }

    /** Current page width in pixels; follows the backing GpuTexture. */
    public int width() {
        return width;
    }

    /** Current page height in pixels; follows the backing GpuTexture. */
    public int height() {
        return height;
    }

    /**
     * Matches the mirror to the backing font page. ImmediatelyFast and similar
     * mods can resize font atlases above the vanilla 256 square. Existing glyphs
     * stay where they were written.
     */
    public void resize(int width, int height) {
        if (width <= 0 || height <= 0 || (width == this.width && height == this.height)) return;
        byte[] resized = new byte[width * height * CHANNELS];
        int copyWidth = Math.min(this.width, width);
        int copyHeight = Math.min(this.height, height);
        for (int row = 0; row < copyHeight; row++) {
            System.arraycopy(data, row * this.width * CHANNELS,
                    resized, row * width * CHANNELS, copyWidth * CHANNELS);
        }
        this.width = width;
        this.height = height;
        data = resized;
        version = DynamicTextureCache.allocateVersion();
    }

    /** Advances with every glyph; 0 until the first glyph lands. */
    public long version() {
        return version;
    }

    /**
     * Copies one uploaded glyph into the page.
     *
     * @param x           slot column in the page
     * @param y           slot row in the page
     * @param width       uploaded rectangle width in pixels
     * @param height      uploaded rectangle height in pixels
     * @param channels    bytes per source pixel, in channel order: red, green, blue, alpha
     * @param src         source bytes, positioned at the rectangle's first pixel
     * @param srcRowPitch bytes from one source row to the next
     * @throws IllegalArgumentException if the rectangle does not fit the page; a slot always does
     */
    public void blit(int x, int y, int width, int height, int channels, ByteBuffer src, int srcRowPitch) {
        if (x < 0 || y < 0 || width < 0 || height < 0
                || x + width > this.width || y + height > this.height) {
            throw new IllegalArgumentException("glyph " + width + "x" + height + " at " + x + "," + y
                    + " does not fit a " + this.width + "x" + this.height + " page");
        }
        int srcRow = src.position();
        for (int row = 0; row < height; row++, srcRow += srcRowPitch) {
            int s = srcRow;
            int d = ((y + row) * this.width + x) * CHANNELS;
            for (int col = 0; col < width; col++, s += channels, d += CHANNELS) {
                int r = src.get(s) & 0xFF;
                int g = channels > 1 ? src.get(s + 1) & 0xFF : 0;
                int b = channels > 2 ? src.get(s + 2) & 0xFF : 0;
                int a = channels > 3 ? src.get(s + 3) & 0xFF : 0xFF;
                if (intensity) {
                    g = r;
                    b = r;
                    a = r;
                }
                data[d] = (byte) r;
                data[d + 1] = (byte) g;
                data[d + 2] = (byte) b;
                data[d + 3] = (byte) a;
            }
        }
        version = DynamicTextureCache.allocateVersion();
    }

}

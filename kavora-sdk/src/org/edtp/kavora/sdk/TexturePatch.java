/*
 * SPDX-FileCopyrightText: Copyright (c) 2024-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.sdk;

import java.nio.ByteBuffer;

/**
 * Describes a rectangular update to an authored mip or a generated texture's base image.
 * An R8_UNORM patch above level zero replaces only alpha in a generated RGBA/BGRA color mip.
 */
public class TexturePatch {
    public int dstX;
    public int dstY;
    public int width;
    public int height;
    public ByteBuffer pixelData;
    public int rowPitch;
    public int format = TextureFormat.RGBA8_UNORM;
    public int mipLevel;
}

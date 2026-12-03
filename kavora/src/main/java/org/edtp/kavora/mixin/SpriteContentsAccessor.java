/*
 * SPDX-FileCopyrightText: Copyright (c) 2024-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import com.mojang.blaze3d.platform.NativeImage;
import net.minecraft.client.renderer.texture.SpriteContents;
import net.minecraft.client.renderer.texture.MipmapStrategy;
import org.jetbrains.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

@Mixin(SpriteContents.class)
public interface SpriteContentsAccessor {
    @Accessor("originalImage")
    NativeImage getImage();

    @Accessor("byMipLevel")
    NativeImage[] getMipImages();

    @Accessor("mipmapStrategy")
    MipmapStrategy getMipmapStrategy();

    @Accessor("alphaCutoffBias")
    float getAlphaCutoffBias();

    @Accessor("animatedTexture")
    @Nullable SpriteContents.AnimatedTexture getAnimation();
}

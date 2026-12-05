/*
 * SPDX-FileCopyrightText: Copyright (c) 2024-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import org.edtp.kavora.texture.GlyphPageMirror;
import org.edtp.kavora.texture.TextureSourceRegistry;
import java.util.function.Supplier;
import net.minecraft.client.gui.font.FontTexture;
import net.minecraft.client.gui.font.GlyphRenderTypes;
import net.minecraft.client.renderer.texture.AbstractTexture;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Mirrors font pages at the common RenderPearl CPU upload boundary. */
@Mixin(FontTexture.class)
public abstract class GlyphAtlasTextureMixin implements GlyphPageMirror.Owner {

    @Unique private GlyphPageMirror kavora$mirror;

    @Inject(method = "<init>", at = @At("RETURN"))
    private void kavora$registerMirror(Supplier<String> label, GlyphRenderTypes types, boolean colored, CallbackInfo ci) {
        kavora$mirror = TextureSourceRegistry.registerGlyph(
                ((AbstractTexture) (Object) this).getTexture(), !colored);
    }

    @Override
    public GlyphPageMirror kavora$glyphPageMirror() {
        return kavora$mirror;
    }

}

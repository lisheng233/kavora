/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import org.edtp.kavora.entity.BakedQuadItemModelLayer;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import net.minecraft.client.resources.model.ModelBaker;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.client.resources.model.geometry.QuadCollection;

/** Records the texture layer on every quad ItemModelGenerator bakes. */
@Mixin(targets = "net.minecraft.client.resources.model.cuboid.ItemModelGenerator$ItemLayerKey")
public class ItemModelGeneratorLayerMixin {

    @Shadow @Final private int layerIndex;

    @Inject(method = "compute(Lnet/minecraft/client/resources/model/ModelBaker;)"
                    + "Lnet/minecraft/client/resources/model/geometry/QuadCollection;",
            at = @At("RETURN"))
    private void kavora$recordItemModelLayer(ModelBaker baker,
                                             CallbackInfoReturnable<QuadCollection> cir) {
        for (BakedQuad quad : cir.getReturnValue().getAll()) {
            ((BakedQuadItemModelLayer) (Object) quad).kavora$setItemModelLayer(layerIndex);
        }
    }
}

/*
 * SPDX-FileCopyrightText: 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.worldselection.CreateWorldScreen;
import org.edtp.kavora.KavoraShaderCompilationScreen;
import org.spongepowered.asm.mixin.Mixin;

@Mixin(CreateWorldScreen.class)
public abstract class CreateWorldScreenMixin {
    @WrapMethod(method = "onCreate")
    private void kavora$compileBeforeCreating(Operation<Void> original) {
        KavoraShaderCompilationScreen.beforeJoining(Minecraft.getInstance(), (Screen) (Object) this,
                () -> original.call());
    }
}

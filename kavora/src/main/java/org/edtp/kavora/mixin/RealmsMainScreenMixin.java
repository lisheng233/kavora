/*
 * SPDX-FileCopyrightText: 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.mojang.realmsclient.RealmsMainScreen;
import com.mojang.realmsclient.dto.RealmsServer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.Screen;
import org.edtp.kavora.KavoraShaderCompilationScreen;
import org.spongepowered.asm.mixin.Mixin;

@Mixin(RealmsMainScreen.class)
public abstract class RealmsMainScreenMixin {
    @WrapMethod(method = "play(Lcom/mojang/realmsclient/dto/RealmsServer;Lnet/minecraft/client/gui/screens/Screen;Z)V")
    private static void kavora$compileBeforePlaying(RealmsServer realm, Screen parent, boolean confirmed,
            Operation<Void> original) {
        if (realm == null) {
            original.call(null, parent, confirmed);
            return;
        }
        KavoraShaderCompilationScreen.beforeJoining(Minecraft.getInstance(), parent,
                () -> original.call(realm, parent, confirmed));
    }
}

/*
 * SPDX-FileCopyrightText: 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.ConnectScreen;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.multiplayer.ServerData;
import net.minecraft.client.multiplayer.TransferState;
import net.minecraft.client.multiplayer.resolver.ServerAddress;
import org.edtp.kavora.KavoraShaderCompilationScreen;
import org.spongepowered.asm.mixin.Mixin;

@Mixin(ConnectScreen.class)
public abstract class ConnectScreenMixin {
    @WrapMethod(method = "startConnecting")
    private static void kavora$compileBeforeConnecting(Screen parent, Minecraft client, ServerAddress address,
            ServerData data, boolean quickPlay, TransferState transfer, Operation<Void> original) {
        KavoraShaderCompilationScreen.beforeJoining(client, parent,
                () -> original.call(parent, client, address, data, quickPlay, transfer));
    }
}

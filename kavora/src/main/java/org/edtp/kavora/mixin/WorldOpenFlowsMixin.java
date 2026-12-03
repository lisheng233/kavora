/*
 * SPDX-FileCopyrightText: 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.mixin;

import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.worldselection.WorldOpenFlows;
import net.minecraft.core.HolderLookup;
import net.minecraft.world.level.LevelSettings;
import net.minecraft.world.level.levelgen.WorldDimensions;
import net.minecraft.world.level.levelgen.WorldOptions;
import org.edtp.kavora.KavoraShaderCompilationScreen;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;

import java.util.function.Function;

@Mixin(WorldOpenFlows.class)
public abstract class WorldOpenFlowsMixin {
    @Shadow @Final private Minecraft minecraft;

    @WrapMethod(method = "openWorld")
    private void kavora$compileBeforeOpening(String levelId, Runnable onFailure, Operation<Void> original) {
        Screen parent = minecraft.gui.screen();
        KavoraShaderCompilationScreen.beforeJoining(minecraft, parent, () -> original.call(levelId, onFailure), () -> {
            Screen current = minecraft.gui.screen();
            onFailure.run();
            if (minecraft.gui.screen() == current) minecraft.gui.setScreen(parent);
        });
    }

    @WrapMethod(method = "createFreshLevel")
    private void kavora$compileBeforeCreating(String levelId, LevelSettings settings, WorldOptions options,
            Function<HolderLookup.Provider, WorldDimensions> dimensions, Screen parent, Operation<Void> original) {
        KavoraShaderCompilationScreen.beforeJoining(minecraft, parent,
                () -> original.call(levelId, settings, options, dimensions, parent));
    }
}

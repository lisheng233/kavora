/*
 * SPDX-FileCopyrightText: 2026 Kavora contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora;

import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.GuiGraphicsExtractor;
import net.minecraft.client.gui.components.Button;
import net.minecraft.client.gui.screens.AlertScreen;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.network.chat.CommonComponents;
import net.minecraft.network.chat.Component;
import org.edtp.kavora.sdk.RemixAPI;
import org.edtp.kavora.sdk.RemixException;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Delays the requested client entry point while the shared Vulkan device precompiles its pipelines. */
public final class KavoraShaderCompilationScreen extends Screen {
    private static final Logger LOGGER = LoggerFactory.getLogger(KavoraShaderCompilationScreen.class);
    private static final int BAR_WIDTH = 220;
    private static final int BAR_HEIGHT = 6;

    private final Screen parent;
    private final Runnable join;
    private final Runnable cancel;
    private final RemixAPI api;
    private RemixAPI.ShaderCompilationProgress progress;
    private Component progressText;

    private KavoraShaderCompilationScreen(Screen parent, Runnable join, Runnable cancel, RemixAPI api,
                                          RemixAPI.ShaderCompilationProgress progress) {
        super(Component.translatable("kavora.compilingShaders"));
        this.parent = parent;
        this.join = join;
        this.cancel = cancel;
        this.api = api;
        updateProgress(progress);
    }

    public static void beforeJoining(Minecraft client, Screen parent, Runnable join) {
        beforeJoining(client, parent, join, () -> client.gui.setScreen(parent));
    }

    public static void beforeJoining(Minecraft client, Screen parent, Runnable join, Runnable cancel) {
        KavoraRenderer renderer = KavoraMod.renderer;
        if (!KavoraMod.isRtxEnabled() || renderer == null || !renderer.isInitialized()) {
            join.run();
            return;
        }

        RemixAPI api = renderer.getRemixApi();
        RemixAPI.ShaderCompilationProgress progress;
        try {
            progress = api.getShaderCompilationProgress();
        } catch (RemixException failure) {
            showFailure(client, cancel, failure);
            return;
        }
        if (progress.remaining() == 0) {
            join.run();
            return;
        }
        LOGGER.info("Waiting for {} of {} RTX shader compilation jobs before joining", progress.remaining(), progress.total());
        client.gui.setScreen(new KavoraShaderCompilationScreen(parent, join, cancel, api, progress));
    }

    @Override
    protected void init() {
        addRenderableWidget(Button.builder(CommonComponents.GUI_CANCEL, button -> onClose())
                .bounds(width / 2 - 50, height / 2 + 27, 100, 20).build());
    }

    @Override
    public void tick() {
        if (minecraft.gui.screen() != this) return;
        RemixAPI.ShaderCompilationProgress next;
        try {
            next = api.getShaderCompilationProgress();
        } catch (RemixException failure) {
            showFailure(minecraft, cancel, failure);
            return;
        }
        if (next.remaining() == 0) {
            LOGGER.info("RTX shader compilation complete, continuing world entry");
            minecraft.gui.setScreen(parent);
            join.run();
        } else if (!next.equals(progress)) {
            updateProgress(next);
        }
    }

    private void updateProgress(RemixAPI.ShaderCompilationProgress progress) {
        this.progress = progress;
        progressText = Component.translatable("kavora.shaderCompilationProgress", progress.completed(), progress.total());
    }

    private static void showFailure(Minecraft client, Runnable cancel, RemixException failure) {
        LOGGER.error("Could not read RTX shader compilation progress", failure);
        client.gui.setScreen(new AlertScreen(cancel,
                Component.translatable("kavora.shaderCompilationFailed"),
                Component.translatable("kavora.shaderCompilationFailed.description")));
    }

    @Override
    public void extractRenderState(GuiGraphicsExtractor gui, int mouseX, int mouseY, float partialTick) {
        int centerX = width / 2;
        int barY = height / 2;
        int barWidth = Math.clamp(width - 24, 0, BAR_WIDTH);
        int barX = centerX - barWidth / 2;
        int filled = (int) (barWidth * progress.completed() / progress.total());
        gui.centeredText(font, title, centerX, barY - 23, 0xffffffff);
        gui.fill(barX, barY, barX + barWidth, barY + BAR_HEIGHT, 0xff343434);
        if (filled > 0) {
            gui.fill(barX, barY, barX + filled, barY + BAR_HEIGHT, 0xff80c25a);
        }
        gui.centeredText(font, progressText, centerX, barY + 12, 0xffdddddd);
        super.extractRenderState(gui, mouseX, mouseY, partialTick);
    }

    @Override
    public Component getNarrationMessage() {
        return CommonComponents.joinForNarration(title, progressText);
    }

    @Override
    public void onClose() {
        cancel.run();
    }
}

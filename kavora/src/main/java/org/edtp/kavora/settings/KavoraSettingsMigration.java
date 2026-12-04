/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.settings;

import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import org.edtp.kavora.QualityPreset;
import org.edtp.kavora.logic.AtmosphereDimension;

import java.math.BigDecimal;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/** Converts saved visual settings between released schemas before the registry loads them. */
final class KavoraSettingsMigration {
    private static final int FIRST_RELEASE_SCHEMA = 3;
    static final int CURRENT_SCHEMA = 7;

    private static final List<String> REMOVED_IN_SCHEMA_7 = List.of(
            "fog.translucentShadows", "fog.grid", "fog.initialSamples", "fog.spatialSamples",
            "fog.lightingGrid", "fog.lightingDepthSlices", "fog.depthSlices", "fog.depthDistribution", "fog.history",
            "lighting.indirect", "cache.records", "cache.primary", "cache.filter",
            "cache.spatialJitter", "cache.lodJitter", "materials.pomRestir");

    // The 1.2.4 file stored every preset value, including those never edited by the player.
    private static final Map<String, PresetBudget> RELEASE_1_2_4_BUDGETS = Map.ofEntries(
            Map.entry("clouds.samples", new PresetBudget(64, 40, 28, 16)),
            Map.entry("clouds.distance", new PresetBudget(24000, 24000, 18000, 12000)),
            Map.entry("clouds.highSamples", new PresetBudget(20, 12, 8, 4)),
            Map.entry("clouds.highDistance", new PresetBudget(24000, 24000, 20000, 16000)),
            Map.entry("clouds.shadowSamples", new PresetBudget(16, 12, 8, 4)),
            Map.entry("lighting.bounces", new PresetBudget(2, 2, 1, 1)),
            Map.entry("lighting.initialSamples", new PresetBudget(4, 3, 2, 1)),
            Map.entry("lighting.spatialSamples", new PresetBudget(2, 2, 1, 1)),
            Map.entry("lighting.disocclusionSamples", new PresetBudget(4, 3, 2, 2)),
            Map.entry("lighting.risSamples", new PresetBudget(7, 5, 3, 2)),
            Map.entry("reflection.bounces", new PresetBudget(10, 8, 4, 2)),
            Map.entry("refraction.bounces", new PresetBudget(10, 8, 4, 2)),
            Map.entry("materials.pom", new PresetBudget(2, 2, 1, 3)),
            Map.entry("materials.pomIterations", new PresetBudget(64, 48, 24, 8)));
    private static final PresetBudget RELEASE_1_2_4_FOG_MODE = new PresetBudget(0, 1, 1, 1);
    private static final PresetBudget RELEASE_1_2_4_FOG_WIDTH = new PresetBudget(2, 8, 12, 16);

    private KavoraSettingsMigration() {}

    static boolean supports(int version) {
        return version >= FIRST_RELEASE_SCHEMA && version <= CURRENT_SCHEMA;
    }

    static void upgrade(JsonObject root, JsonObject values, int version) {
        while (version < CURRENT_SCHEMA) {
            switch (version) {
                case 3 -> migrate3To4(values);
                case 4 -> migrate4To5(values);
                case 5 -> migrate5To6(root.getAsJsonObject("quality"), values);
                case 6 -> migrate6To7(root.getAsJsonObject("quality"), values);
                default -> throw new IllegalArgumentException("No migration from settings schema " + version);
            }
            root.addProperty("version", ++version);
        }
    }

    private static void migrate3To4(JsonObject values) {
        values.remove("image.saturation");
        for (String suffix : List.of("range", "anisotropy", "baseHeight", "heightFalloff",
                "transmittance.red", "transmittance.green", "transmittance.blue",
                "scatteringAlbedo.red", "scatteringAlbedo.green", "scatteringAlbedo.blue")) {
            JsonElement value = values.remove("fog." + suffix);
            if (value == null) continue;
            for (var dimension : AtmosphereDimension.values()) {
                String scopedId = "fog." + dimension.id() + "." + suffix;
                if (!values.has(scopedId)) values.add(scopedId, value.deepCopy());
            }
        }
    }

    private static void migrate4To5(JsonObject values) {
        // The normal strength control applies to all translucent materials.
        JsonElement strength = values.remove("water.normalStrength");
        if (strength != null && !values.has("materials.translucentNormalStrength")) {
            values.add("materials.translucentNormalStrength", strength);
        }
    }

    private static void migrate5To6(JsonObject selection, JsonObject values) {
        values.remove("clouds.transport");
        values.remove("clouds.skyResolution");
        values.remove("clouds.anisotropy");
        values.remove("cache.combine");
        if (selection == null) return;
        JsonElement custom = selection.get("custom");
        if (custom == null || !custom.isJsonPrimitive() || !custom.getAsJsonPrimitive().isBoolean()
                || custom.getAsBoolean()) return;
        Optional<QualityPreset> base = savedPreset(selection);
        if (base.isEmpty()) return;
        int previousViewSamples = switch (base.get()) {
            case ULTRA -> 160;
            case HIGH -> 128;
            case MEDIUM -> 96;
            case LOW -> 64;
        };
        int previousShadowSamples = switch (base.get()) {
            case ULTRA, HIGH -> 6;
            case MEDIUM -> 4;
            case LOW -> 3;
        };
        dropDefault(values, "clouds.samples", previousViewSamples);
        dropDefault(values, "clouds.shadowSamples", previousShadowSamples);
    }

    private static void migrate6To7(JsonObject selection, JsonObject values) {
        REMOVED_IN_SCHEMA_7.forEach(values::remove);
        savedPreset(selection).ifPresent(base -> {
            RELEASE_1_2_4_BUDGETS.forEach((id, budget) -> dropDefault(values, id, budget.forPreset(base)));
            migrateFogSampling(values, base);
        });
    }

    private static void migrateFogSampling(JsonObject values, QualityPreset base) {
        String mode = "fog.integration";
        String width = "fog.integrationResolution";
        int oldMode = RELEASE_1_2_4_FOG_MODE.forPreset(base);
        int oldWidth = RELEASE_1_2_4_FOG_WIDTH.forPreset(base);
        boolean modeEdited = values.has(mode) && !matchesDefault(values.get(mode), oldMode);
        boolean widthEdited = values.has(width) && !matchesDefault(values.get(width), oldWidth);
        // Both settings define the effective column width. Carry the complete pair when either was edited.
        if (modeEdited || widthEdited) {
            if (!values.has(mode)) values.addProperty(mode, oldMode);
            if (!values.has(width)) values.addProperty(width, oldWidth);
        } else {
            values.remove(mode);
            values.remove(width);
        }
    }

    private static Optional<QualityPreset> savedPreset(JsonObject selection) {
        return selection == null || !selection.has("base") ? Optional.empty()
                : QualityPreset.byId(selection.get("base").getAsString());
    }

    private static void dropDefault(JsonObject values, String id, int previousDefault) {
        if (matchesDefault(values.get(id), previousDefault)) values.remove(id);
    }

    private static boolean matchesDefault(JsonElement value, int previousDefault) {
        return value != null && value.isJsonPrimitive() && value.getAsJsonPrimitive().isNumber()
                && value.getAsBigDecimal().compareTo(BigDecimal.valueOf(previousDefault)) == 0;
    }

    private record PresetBudget(int ultra, int high, int medium, int low) {
        int forPreset(QualityPreset preset) {
            return switch (preset) {
                case ULTRA -> ultra;
                case HIGH -> high;
                case MEDIUM -> medium;
                case LOW -> low;
            };
        }
    }
}

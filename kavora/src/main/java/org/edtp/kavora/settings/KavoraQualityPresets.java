/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.settings;

import org.edtp.kavora.QualityPreset;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Function;

/** Editable visual profiles. Display resolution, reconstruction and frame generation have separate owners. */
public final class KavoraQualityPresets {
    private static final int RAY_TRACED_FOG = 0;
    private static final int PRIMARY_FOG = 1;
    private static final int DISTANCE_FOG = 2;
    private static final int POM_OFF = 0;
    private static final int POM_QUADTREE = 2;
    private static final int POM_OFFSET = 3;
    private static final Map<QualityPreset, Map<String, Object>> PROFILES = java.util.Arrays.stream(QualityPreset.values())
            .collect(java.util.stream.Collectors.toUnmodifiableMap(preset -> preset, KavoraQualityPresets::build));
    private KavoraQualityPresets() {}

    public static Map<String, Object> values(QualityPreset preset) { return PROFILES.get(preset); }

    public static boolean owns(String id) { return values(QualityPreset.ULTRA).containsKey(id); }

    static KavoraQualitySelection selection(KavoraSettings settings, QualityPreset base,
                                            Function<KavoraSetting<?>, Object> currentValue) {
        for (var entry : values(base).entrySet()) {
            var setting = settings.byId(entry.getKey());
            if (setting == null) continue;
            var current = currentValue.apply(setting);
            var expected = entry.getValue();
            boolean matches = setting.kind() == KavoraSetting.Kind.FLOAT
                    ? Float.compare(((Number) current).floatValue(), ((Number) expected).floatValue()) == 0
                    : expected.equals(current);
            if (!matches) return new KavoraQualitySelection(base, true);
        }
        return new KavoraQualitySelection(base, false);
    }

    private static Map<String, Object> build(QualityPreset preset) {
        Map<String, Object> values = new LinkedHashMap<>();
        boolean sceneLit = preset == QualityPreset.ULTRA || preset == QualityPreset.HIGH;
        values.put("clouds.procedural", preset != QualityPreset.LOW);
        values.put("clouds.samples", tier(preset, 64, 40, 40, 40));
        values.put("clouds.distance", 24000.0);
        values.put("clouds.highSamples", tier(preset, 20, 12, 12, 12));
        values.put("clouds.highDistance", 24000.0);
        values.put("clouds.shadowSamples", tier(preset, 16, 10, 10, 8));
        values.put("fog.lighting", tier(preset, RAY_TRACED_FOG, PRIMARY_FOG, DISTANCE_FOG, DISTANCE_FOG));
        values.put("water.scattering", sceneLit);

        // The runtime clamps the maximum to the current minimum.
        values.put("lighting.minBounces", 0);
        values.put("lighting.bounces", tier(preset, 2, 1, 1, 1));
        values.put("lighting.initialSamples", tier(preset, 4, 3, 2, 2));
        values.put("lighting.spatialSamples", tier(preset, 2, 1, 1, 1));
        values.put("lighting.disocclusionSamples", tier(preset, 4, 4, 3, 3));
        values.put("lighting.rtxdiRayTracedCorrection", preset == QualityPreset.ULTRA);
        values.put("lighting.risSamples", tier(preset, 7, 6, 5, 4));

        values.put("reflection.bounces", tier(preset, 10, 8, 4, 4));
        values.put("refraction.bounces", tier(preset, 10, 8, 6, 4));
        values.put("materials.pom", tier(preset, POM_QUADTREE, POM_QUADTREE, POM_OFFSET, POM_OFF));
        values.put("materials.pomIterations", tier(preset, 64, 48, 32, 32));
        values.put("materials.pomTransmissionSilhouettes", preset == QualityPreset.ULTRA);
        return Map.copyOf(values);
    }

    static Object defaultValue(String id) { return values(QualityPreset.ULTRA).get(id); }

    /** Applies through the same editable registry as the shader menu. Does not save the selection. */
    public static void apply(KavoraSettings settings, QualityPreset preset) {
        var session = new KavoraSettingsSession(settings);
        session.stagePreset(preset, values(preset));
        session.apply();
    }

    private static int tier(QualityPreset preset, int ultra, int high, int medium, int low) {
        return switch (preset) {
            case ULTRA -> ultra;
            case HIGH -> high;
            case MEDIUM -> medium;
            case LOW -> low;
        };
    }
}

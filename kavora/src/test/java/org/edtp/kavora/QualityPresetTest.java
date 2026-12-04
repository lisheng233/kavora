/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora;

import org.edtp.kavora.settings.KavoraQualityPresets;
import org.junit.jupiter.api.Test;

import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class QualityPresetTest {

    @Test
    void idsAreListedCheapestFirst() {
        assertEquals(List.of("low", "medium", "high", "ultra"), QualityPreset.ids());
    }

    @Test
    void everyTierOwnsTheSameVisualSettings() {
        var owned = KavoraQualityPresets.values(QualityPreset.ULTRA).keySet();
        assertTrue(owned.containsAll(Set.of("clouds.samples", "lighting.bounces")));
        for (QualityPreset preset : QualityPreset.values()) {
            assertEquals(owned, KavoraQualityPresets.values(preset).keySet(), preset.id());
        }
        for (String id : owned) {
            String key = id.toLowerCase(Locale.ROOT);
            assertFalse(key.startsWith("video.") || key.contains("dlss") || key.contains("dlfg")
                    || key.contains("framegeneration") || key.contains("frame_generation")
                    || key.contains("reconstruction") || key.contains("upscaler"), id);
        }
    }

    @Test
    void lookupMatchesTheIdExactly() {
        assertEquals(Optional.of(QualityPreset.HIGH), QualityPreset.byId("high"));
        assertTrue(QualityPreset.byId("High").isEmpty());
        assertTrue(QualityPreset.byId("Custom").isEmpty());
    }

    @Test
    void stockProfilesSetBudgetsAndKeepIndependentFeatureSwitches() {
        for (QualityPreset preset : QualityPreset.values()) {
            var values = KavoraQualityPresets.values(preset);
            for (String effect : List.of("clouds.coverage", "clouds.highCoverage", "clouds.windSpeed",
                    "clouds.multipleScattering", "fog.enabled", "fog.integration", "fog.integrationResolution",
                    "lighting.samplingRate", "lighting.direct", "lighting.secondary", "lighting.rtxdi",
                    "reflection.psrr", "reflection.pstr",
                    "water.ior", "water.fog.range", "materials.pomDirect", "materials.pomIndirect")) {
                assertFalse(values.containsKey(effect), preset.id() + ": " + effect);
            }
            for (String budget : List.of("clouds.samples", "clouds.shadowSamples", "lighting.bounces",
                    "refraction.bounces", "lighting.risSamples")) {
                assertTrue(((Integer) values.get(budget)) > 0, preset.id() + ": " + budget);
            }
        }
    }

    @Test
    void tiersRetainDistinctTransportAndLightingFeatures() {
        var ultra = KavoraQualityPresets.values(QualityPreset.ULTRA);
        var high = KavoraQualityPresets.values(QualityPreset.HIGH);
        var medium = KavoraQualityPresets.values(QualityPreset.MEDIUM);
        var low = KavoraQualityPresets.values(QualityPreset.LOW);
        assertEquals(List.of(0, 1, 2, 2), List.of(ultra.get("fog.lighting"), high.get("fog.lighting"),
                medium.get("fog.lighting"), low.get("fog.lighting")));
        assertEquals(true, high.get("water.scattering"));
        assertEquals(false, medium.get("water.scattering"));
        assertEquals(true, medium.get("clouds.procedural"));
        assertEquals(false, low.get("clouds.procedural"));
        assertEquals(0, low.get("materials.pom"));
    }

    @Test
    void higherCloudPresetsIncreaseSamplingWithoutShorteningTheViewRange() {
        for (String id : List.of("clouds.samples", "clouds.highSamples", "clouds.shadowSamples")) {
            int previous = 0;
            for (QualityPreset preset : QualityPreset.values()) {
                int budget = (int) KavoraQualityPresets.values(preset).get(id);
                assertTrue(budget >= previous, preset.id() + ": " + id);
                previous = budget;
            }
        }
        for (String id : List.of("clouds.distance", "clouds.highDistance")) {
            Object ultraValue = KavoraQualityPresets.values(QualityPreset.ULTRA).get(id);
            for (QualityPreset preset : QualityPreset.values()) {
                assertEquals(ultraValue, KavoraQualityPresets.values(preset).get(id), preset.id() + ": " + id);
            }
        }
    }
}

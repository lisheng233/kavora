/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.settings;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import org.edtp.kavora.QualityPreset;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

class KavoraSettingsStoreTest {

    private static final int ULTRA_CLOUD_SAMPLES = (int) KavoraQualityPresets.values(QualityPreset.ULTRA).get("clouds.samples");

    private KavoraSettings registryWith(double[] f, int[] i, boolean[] b) {
        int[] cloudSamples = {ULTRA_CLOUD_SAMPLES};
        return new KavoraSettings(List.of(
                KavoraSetting.ofFloat("f", SettingGroup.MATERIALS, "l", "t", 0.0, 10.0, 1.0,
                        () -> f[0], v -> f[0] = v),
                KavoraSetting.ofInt("i", SettingGroup.RENDER_DISTANCE, "l", "t", 0, 100, 0,
                        () -> i[0], v -> i[0] = v),
                KavoraSetting.ofBool("b", SettingGroup.SKY, "l", "t", true,
                        () -> b[0], v -> b[0] = v),
                KavoraSetting.ofInt("clouds.samples", SettingGroup.CLOUDS, "l", "t", 8, 512, ULTRA_CLOUD_SAMPLES,
                        () -> cloudSamples[0], v -> cloudSamples[0] = v)));
    }

    @Test
    void roundTripsAppliedVisualValuesAndTheirCustomizedSource(@TempDir Path dir) {
        Path file = dir.resolve("kavora.json");
        double[] f = {1.0}; int[] i = {42}; boolean[] b = {true};
        KavoraSettings settings = registryWith(f, i, b);
        var edit = new KavoraSettingsSession(settings);
        edit.stagePreset(QualityPreset.HIGH, Map.of("clouds.samples",
                KavoraQualityPresets.values(QualityPreset.HIGH).get("clouds.samples")));
        @SuppressWarnings("unchecked")
        var artistic = (KavoraSetting<Boolean>) settings.byId("b");
        @SuppressWarnings("unchecked")
        var material = (KavoraSetting<Double>) settings.byId("f");
        edit.stage(material, 3.5);
        edit.stage(artistic, false);
        edit.apply();
        KavoraSettingsStore store = new KavoraSettingsStore(file);
        store.save(settings);

        double[] f2 = {0}; int[] i2 = {0}; boolean[] b2 = {true};
        KavoraSettings restored = registryWith(f2, i2, b2);
        store.load(restored);
        assertEquals(3.5, f2[0]);
        assertEquals(42, i2[0]);
        assertFalse(b2[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.HIGH, false), restored.quality());
    }

    @Test
    void blockLightMultiplierPersistsAcrossTheFullRange(@TempDir Path dir) {
        for (double candidate : new double[]{0.0, 50.0}) {
            Path file = dir.resolve("kavora-" + (int) candidate + ".json");
            double[] source = {candidate};
            KavoraSetting<Double> sourceSetting = KavoraSetting.ofFloat(
                    "blockLights.torch",
                    SettingGroup.BLOCK_LIGHTS,
                    "label",
                    "tooltip",
                    0.0,
                    50.0,
                    1.0,
                    () -> source[0],
                    value -> source[0] = value);
            KavoraSettingsStore store = new KavoraSettingsStore(file);
            store.save(new KavoraSettings(List.of(sourceSetting)));

            double[] restored = {1.0};
            KavoraSetting<Double> restoredSetting = KavoraSetting.ofFloat(
                    "blockLights.torch",
                    SettingGroup.BLOCK_LIGHTS,
                    "label",
                    "tooltip",
                    0.0,
                    50.0,
                    1.0,
                    () -> restored[0],
                    value -> restored[0] = value);
            store.load(new KavoraSettings(List.of(restoredSetting)));

            assertEquals(candidate, restored[0]);
        }
    }

    @Test
    void saveWritesOwnedDefaultsAndOverriddenPerformanceValues(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        double[] f = {1.0}; int[] i = {42}; boolean[] b = {true};

        new KavoraSettingsStore(file).save(registryWith(f, i, b));

        JsonObject root = JsonParser.parseString(Files.readString(file)).getAsJsonObject();
        assertEquals(7, root.get("version").getAsInt());
        JsonObject values = root.getAsJsonObject("settings");
        assertEquals(ULTRA_CLOUD_SAMPLES, values.get("clouds.samples").getAsInt());
        assertEquals(42, values.get("i").getAsInt());
        assertFalse(values.has("f"));
        assertFalse(values.has("b"));
    }

    @Test
    void saveRetainsQualityWhenEveryValueMatchesItsDefault(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        double[] f = {1.0}; int[] i = {0}; boolean[] b = {true};
        KavoraSettings settings = registryWith(f, i, b);
        settings.setQuality(new KavoraQualitySelection(QualityPreset.MEDIUM, false));

        new KavoraSettingsStore(file).save(settings);

        JsonObject root = JsonParser.parseString(Files.readString(file)).getAsJsonObject();
        JsonObject quality = root.getAsJsonObject("quality");
        assertEquals("medium", quality.get("base").getAsString());
        assertFalse(quality.get("custom").getAsBoolean());
        JsonObject values = root.getAsJsonObject("settings");
        assertEquals(ULTRA_CLOUD_SAMPLES, values.get("clouds.samples").getAsInt());
        assertFalse(values.has("i"));
        assertFalse(values.has("f"));
        assertFalse(values.has("b"));
    }

    @Test
    void loadUsesTheSavedPresetForNewOptionsAndPreservesExplicitOverrides(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, """
                {"version":3,"quality":{"base":"high","custom":true},"settings":{"clouds.samples":96}}
                """);
        boolean[] silhouettes = {true};
        int[] samples = {160};
        var settings = new KavoraSettings(List.of(
                KavoraSetting.ofBool("materials.pomTransmissionSilhouettes", SettingGroup.PARALLAX, "l", "t", true,
                        () -> silhouettes[0], value -> silhouettes[0] = value),
                KavoraSetting.ofInt("clouds.samples", SettingGroup.CLOUDS, "l", "t", 8, 512, 384,
                        () -> samples[0], value -> samples[0] = value)));

        new KavoraSettingsStore(file).load(settings);

        assertEquals(KavoraQualityPresets.values(QualityPreset.HIGH).get("materials.pomTransmissionSilhouettes"), silhouettes[0]);
        assertEquals(96, samples[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.HIGH, true), settings.quality());
    }

    @Test
    void loadSkipsUnknownIdsAndOutOfRange(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file,
                "{\"version\":3,\"settings\":{\"i\":9999,\"ghost\":5,\"f\":2.0}}");
        double[] f = {0}; int[] i = {7}; boolean[] b = {true};
        KavoraSettings settings = registryWith(f, i, b);
        new KavoraSettingsStore(file).load(settings);
        assertEquals(2.0, f[0]);
        assertEquals(7, i[0]);
        assertTrue(b[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.ULTRA, false), settings.quality());
    }

    @Test
    void loadAppliesExplicitDefaultsOverDifferentLiveValues(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, """
                {"version":3,"quality":{"base":"low","custom":false},"settings":{"f":1.0,"i":0,"b":true}}
                """);
        double[] f = {8.0}; int[] i = {9}; boolean[] b = {false};
        KavoraSettings settings = registryWith(f, i, b);

        new KavoraSettingsStore(file).load(settings);

        assertEquals(1.0, f[0]);
        assertEquals(0, i[0]);
        assertTrue(b[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.LOW, false), settings.quality());
    }

    @Test
    void loadWritesMatchingOwnedValuesBeforePublishingChanges(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, """
                {"version":3,"settings":{"clouds.samples":160,"reflection.psrr":true,"clouds.coverage":0.5}}
                """);
        var operations = new ArrayList<String>();
        var samples = KavoraSetting.ofInt("clouds.samples", SettingGroup.CLOUDS, "k", "t", 8, 512, 384,
                () -> 160, next -> operations.add("samples=" + next));
        var psrr = KavoraSetting.ofBool("reflection.psrr", SettingGroup.REFLECTIONS, "k", "t", true,
                () -> true, next -> operations.add("psrr=" + next));
        var coverage = KavoraSetting.ofFloat("clouds.coverage", SettingGroup.CLOUDS, "k", "t", 0, 1, 0.5,
                () -> 0.5, next -> operations.add("coverage=" + next));
        var settings = new KavoraSettings(List.of(samples, psrr, coverage), () -> operations.add("publish"));

        new KavoraSettingsStore(file).load(settings);

        assertEquals(List.of("samples=160", "publish"), operations);
    }

    @Test
    void loadSkipsFloatMatchingTheCurrentValueAtRuntimePrecision(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, "{\"version\":3,\"settings\":{\"post.exposure\":0.45}}");
        int[] applies = {0};
        KavoraSetting<Double> exposure = KavoraSetting.ofFloat(
                "post.exposure", SettingGroup.TONEMAPPING, "l", "t",
                0.0, 2.0, 0.5, () -> (double) 0.45f,
                value -> applies[0]++);

        new KavoraSettingsStore(file).load(new KavoraSettings(List.of(exposure)));

        assertEquals(0, applies[0]);
    }

    @Test
    void loadWithoutQualityLeavesPerformanceOnlyOverridesUncustomized(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, "{\"version\":3,\"settings\":{\"i\":42}}");
        double[] f = {1.0}; int[] i = {0}; boolean[] b = {true};
        KavoraSettings settings = registryWith(f, i, b);

        new KavoraSettingsStore(file).load(settings);

        assertEquals(42, i[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.ULTRA, false), settings.quality());
    }

    @Test
    void loadMissingFileIsNoop(@TempDir Path dir) {
        double[] f = {1}; int[] i = {1}; boolean[] b = {true};
        new KavoraSettingsStore(dir.resolve("nope.json")).load(registryWith(f, i, b));
        assertEquals(1.0, f[0]);
    }

    @Test
    void loadRejectsAnyVersionItDoesNotOwn(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        for (int version : new int[]{2, 8}) {
            Files.writeString(file, """
                    {"version":%d,"quality":{"base":"low","custom":true},"settings":{"f":9.0,"i":50,"b":false}}
                    """.formatted(version));
            double[] f = {1.0}; int[] i = {5}; boolean[] b = {true};
            KavoraSettings settings = registryWith(f, i, b);

            var store = new KavoraSettingsStore(file);
            String original = Files.readString(file);
            store.load(settings);
            store.save(settings);

            assertEquals(1.0, f[0]);
            assertEquals(5, i[0]);
            assertTrue(b[0]);
            assertEquals(new KavoraQualitySelection(QualityPreset.ULTRA, false), settings.quality());
            assertEquals(original, Files.readString(file));
        }
    }

    @Test
    void upgradesSchema3ThroughEveryReleasedSchema(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, """
                {"version":3,"quality":{"base":"high","custom":true},
                 "settings":{"fog.heightFalloff":22,"fog.transmittance.red":0.8,
                             "fog.end.heightFalloff":14,"image.saturation":0.85,"unknown":9,
                             "water.normalStrength":1.25,"clouds.transport":1,"fog.grid":16,"lighting.indirect":2}}
                """);
        double[] overworldFalloff = {0}, netherFalloff = {0}, endFalloff = {4}, red = {0.999};
        var settings = new KavoraSettings(List.of(
                fog("fog.overworld.heightFalloff", overworldFalloff, 0, 128),
                fog("fog.nether.heightFalloff", netherFalloff, 0, 128),
                fog("fog.end.heightFalloff", endFalloff, 4, 128),
                fog("fog.overworld.transmittance.red", red, 0.999, 1)));
        var store = new KavoraSettingsStore(file);
        store.load(settings);

        assertEquals(22, overworldFalloff[0]);
        assertEquals(22, netherFalloff[0]);
        assertEquals(14, endFalloff[0]);
        assertEquals(0.8, red[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.HIGH, false), settings.quality());
        String migrated = Files.readString(file);
        JsonObject root = JsonParser.parseString(migrated).getAsJsonObject();
        assertEquals(7, root.get("version").getAsInt());
        var values = root.getAsJsonObject("settings");
        assertFalse(values.has("fog.heightFalloff"));
        assertFalse(values.has("image.saturation"));
        assertFalse(values.has("water.normalStrength"));
        assertFalse(values.has("clouds.transport"));
        assertFalse(values.has("fog.grid"));
        assertFalse(values.has("lighting.indirect"));
        assertEquals(1.25, values.get("materials.translucentNormalStrength").getAsDouble());
        assertEquals(22, values.get("fog.overworld.heightFalloff").getAsInt());
        assertEquals(22, values.get("fog.nether.heightFalloff").getAsInt());
        assertEquals(9, values.get("unknown").getAsInt());
        store.load(settings);
        assertEquals(migrated, Files.readString(file));
    }

    @Test
    void migratesSchema4WaterWithoutFreezingNewDefaultsOrChangingQuality(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("kavora.json");
        Files.writeString(file, """
                {"version":4,"quality":{"base":"medium","custom":false},
                 "settings":{"water.ior":1.4,"water.red":0.7,"water.normalStrength":1.25,"water.simulation":true}}
                """);
        var optics = new LinkedHashMap<String, Double>(Map.of(
                "water.ior", 1.33, "water.red", 0.6, "materials.translucentNormalStrength", 1.0,
                "water.cameraTransmittance", 0.98, "water.fog.range", 23.0, "water.windStrength", 1.0));
        var controls = new ArrayList<KavoraSetting<?>>();
        optics.forEach((id, baseline) -> controls.add(KavoraSetting.ofFloat(id, SettingGroup.WATER,
                "l", "t", 0.0, 128.0, baseline, () -> optics.get(id), next -> optics.put(id, next))));
        boolean[] simulation = {false};
        controls.add(KavoraSetting.ofBool("water.simulation", SettingGroup.WATER_WAVES, "l", "t", false,
                () -> simulation[0], next -> simulation[0] = next));
        var settings = new KavoraSettings(controls);
        var store = new KavoraSettingsStore(file);
        store.load(settings);

        assertEquals(1.4, optics.get("water.ior"));
        assertEquals(0.7, optics.get("water.red"));
        assertEquals(1.25, optics.get("materials.translucentNormalStrength"));
        assertTrue(simulation[0]);
        assertEquals(0.98, optics.get("water.cameraTransmittance"));
        assertEquals(23.0, optics.get("water.fog.range"));
        assertEquals(1.0, optics.get("water.windStrength"));
        assertEquals(new KavoraQualitySelection(QualityPreset.MEDIUM, false), settings.quality());
        String migrated = Files.readString(file);
        JsonObject root = JsonParser.parseString(migrated).getAsJsonObject();
        assertEquals(7, root.get("version").getAsInt());
        var values = root.getAsJsonObject("settings");
        assertFalse(values.has("water.normalStrength"));
        assertEquals(1.25, values.get("materials.translucentNormalStrength").getAsDouble());
        assertFalse(values.has("water.fog.range"));
        assertFalse(values.has("water.windStrength"));

        store.load(settings);
        assertEquals(migrated, Files.readString(file));
        optics.put("water.windStrength", 0.5);
        optics.put("water.fog.range", 38.0);
        store.save(settings);
        optics.put("water.windStrength", 1.0);
        optics.put("water.fog.range", 23.0);
        store.load(settings);
        assertEquals(0.5, optics.get("water.windStrength"));
        assertEquals(38.0, optics.get("water.fog.range"));
        assertEquals(new KavoraQualitySelection(QualityPreset.MEDIUM, false), settings.quality());
    }

    @Test
    void updatesStockCloudBudgetsWithoutOverwritingCustomValues(@TempDir Path dir) throws Exception {
        Map<QualityPreset, Integer> previous = Map.of(QualityPreset.ULTRA, 160, QualityPreset.HIGH, 128,
                QualityPreset.MEDIUM, 96, QualityPreset.LOW, 64);
        Map<QualityPreset, Integer> previousShadows = Map.of(QualityPreset.ULTRA, 6, QualityPreset.HIGH, 6,
                QualityPreset.MEDIUM, 4, QualityPreset.LOW, 3);
        for (var entry : previous.entrySet()) {
            var profile = KavoraQualityPresets.values(entry.getKey());
            for (boolean custom : new boolean[]{false, true}) {
                Path file = dir.resolve(entry.getKey().id() + "-" + custom + ".json");
                Files.writeString(file, """
                        {"version":5,"quality":{"base":"%s","custom":%s},
                         "settings":{"clouds.samples":%d,"clouds.shadowSamples":%d,
                                     "clouds.transport":1,"clouds.skyResolution":768,"clouds.anisotropy":0.74,
                                     "cache.combine":false,"f":2.5,"unknown":9}}
                        """.formatted(entry.getKey().id(), custom, entry.getValue(), previousShadows.get(entry.getKey())));
                double[] artistic = {1};
                var controls = new ArrayList<>(registryWith(artistic, new int[]{0}, new boolean[]{true}).all());
                int[] shadows = {16};
                int[] highSamples = {20};
                controls.add(KavoraSetting.ofInt("clouds.shadowSamples", SettingGroup.CLOUD_QUALITY, "l", "t", 1, 16, shadows[0],
                        () -> shadows[0], v -> shadows[0] = v));
                controls.add(KavoraSetting.ofInt("clouds.highSamples", SettingGroup.CLOUD_QUALITY, "l", "t", 1, 160, highSamples[0],
                        () -> highSamples[0], v -> highSamples[0] = v));
                var settings = new KavoraSettings(controls);
                var store = new KavoraSettingsStore(file);
                store.load(settings);

                Object expected = custom ? entry.getValue() : profile.get("clouds.samples");
                assertEquals(expected, settings.byId("clouds.samples").get());
                assertEquals(custom ? previousShadows.get(entry.getKey()) : profile.get("clouds.shadowSamples"), shadows[0]);
                assertEquals(profile.get("clouds.highSamples"), highSamples[0]);
                assertEquals(2.5, artistic[0]);
                assertEquals(new KavoraQualitySelection(entry.getKey(), custom), settings.quality());
                String migrated = Files.readString(file);
                var root = JsonParser.parseString(migrated).getAsJsonObject();
                assertEquals(7, root.get("version").getAsInt());
                assertEquals(9, root.getAsJsonObject("settings").get("unknown").getAsInt());
                assertFalse(root.getAsJsonObject("settings").has("clouds.transport"));
                assertFalse(root.getAsJsonObject("settings").has("clouds.skyResolution"));
                assertFalse(root.getAsJsonObject("settings").has("clouds.anisotropy"));
                assertFalse(root.getAsJsonObject("settings").has("cache.combine"));
                store.load(settings);
                assertEquals(migrated, Files.readString(file));
            }
        }
    }

    @Test
    void retainsExplicitCloudValuesEvenWhenTheOldQualityLabelWasNotCustomized(@TempDir Path dir) throws Exception {
        Path file = dir.resolve("edited-clouds.json");
        Files.writeString(file, """
                {"version":5,"quality":{"base":"ultra","custom":false},
                 "settings":{"clouds.samples":112,"clouds.shadowSamples":11,"clouds.distance":48000}}
                """);
        var controls = new ArrayList<>(registryWith(new double[]{1}, new int[]{0}, new boolean[]{true}).all());
        int[] shadows = {16};
        double[] distance = {24000};
        controls.add(KavoraSetting.ofInt("clouds.shadowSamples", SettingGroup.CLOUD_QUALITY, "l", "t", 1, 16, shadows[0],
                () -> shadows[0], v -> shadows[0] = v));
        controls.add(KavoraSetting.ofFloat("clouds.distance", SettingGroup.CLOUD_QUALITY, "l", "t", 512, 160000, distance[0],
                () -> distance[0], v -> distance[0] = v));
        var settings = new KavoraSettings(controls);

        new KavoraSettingsStore(file).load(settings);

        assertEquals(112, settings.byId("clouds.samples").get());
        assertEquals(11, shadows[0]);
        assertEquals(48000, distance[0]);
        assertEquals(new KavoraQualitySelection(QualityPreset.ULTRA, true), settings.quality());
    }

    private static KavoraSetting<Double> fog(String id, double[] value, double baseline, double max) {
        return KavoraSetting.ofFloat(id, SettingGroup.FOG, "l", "t", 0, max, baseline,
                () -> value[0], next -> value[0] = next);
    }

    @Test
    void rebasesUnedited124BudgetsAndPreservesEditedValues(@TempDir Path dir) throws Exception {
        var low = KavoraQualityPresets.values(QualityPreset.LOW);
        for (boolean custom : new boolean[]{false, true}) {
            Path file = dir.resolve("low-" + custom + ".json");
            Files.writeString(file, """
                    {"version":6,"quality":{"base":"low","custom":%s},
                     "settings":{"clouds.samples":%d,"clouds.distance":12000.0,
                                 "fog.integration":1,"fog.integrationResolution":%d,"reflection.bounces":2,"f":3.5}}
                    """.formatted(custom, custom ? 48 : 16, custom ? 12 : 16));
            double[] artistic = {1.0};
            var controls = new ArrayList<>(registryWith(artistic, new int[]{0}, new boolean[]{true}).all());
            double[] cloudDistance = {24000.0};
            int[] fogMode = {0};
            int[] columnWidth = {8};
            int[] reflectionBounces = {10};
            controls.add(KavoraSetting.ofFloat("clouds.distance", SettingGroup.CLOUD_QUALITY, "l", "t", 512, 160000,
                    24000, () -> cloudDistance[0], v -> cloudDistance[0] = v));
            controls.add(KavoraSetting.ofInt("fog.integration", SettingGroup.FOG_QUALITY, "l", "t", 0, 1,
                    0, () -> fogMode[0], v -> fogMode[0] = v));
            controls.add(KavoraSetting.ofInt("fog.integrationResolution", SettingGroup.FOG_QUALITY, "l", "t", 2, 32,
                    8, () -> columnWidth[0], v -> columnWidth[0] = v));
            controls.add(KavoraSetting.ofInt("reflection.bounces", SettingGroup.REFLECTIONS, "l", "t", 1, 16,
                    10, () -> reflectionBounces[0], v -> reflectionBounces[0] = v));
            var settings = new KavoraSettings(controls);
            var store = new KavoraSettingsStore(file);
            store.load(settings);

            assertEquals(custom ? 48 : low.get("clouds.samples"), settings.byId("clouds.samples").get());
            assertEquals(low.get("clouds.distance"), cloudDistance[0]);
            assertEquals(custom ? 1 : 0, fogMode[0]);
            assertEquals(custom ? 12 : 8, columnWidth[0]);
            assertEquals(low.get("reflection.bounces"), reflectionBounces[0]);
            assertEquals(3.5, artistic[0]);
            assertEquals(new KavoraQualitySelection(QualityPreset.LOW, custom), settings.quality());
            String migrated = Files.readString(file);
            store.load(settings);
            assertEquals(migrated, Files.readString(file));
        }
    }

    @Test
    void retiresLegacyLightingControlsAndPreservesNrcAndVisualEdits(@TempDir Path dir) throws Exception {
        int highSamples = (int) KavoraQualityPresets.values(QualityPreset.HIGH).get("clouds.samples");
        for (int cloudSamples : new int[]{highSamples, highSamples + 1}) {
            Path file = dir.resolve("kavora-" + cloudSamples + ".json");
            Files.writeString(file, """
                    {"version":6,"quality":{"base":"high","custom":true},
                     "settings":{"lighting.indirect":0,"cache.records":4096,"cache.primary":false,
                                 "cache.filter":1,"cache.spatialJitter":false,"cache.lodJitter":true,
                                 "fog.translucentShadows":false,"fog.grid":16,"fog.initialSamples":24,"fog.spatialSamples":6,
                                 "fog.lightingGrid":4,"fog.lightingDepthSlices":96,"fog.depthSlices":48,
                                 "fog.depthDistribution":2.0,"fog.history":128,
                                 "materials.pomRestir":false,"clouds.samples":%d,"nrc.trainingIterations":8,"f":2.5}}
                    """.formatted(cloudSamples));
            double[] artistic = {1.0};
            int[] trainingIterations = {2};
            var controls = new ArrayList<>(registryWith(artistic, new int[]{0}, new boolean[]{true}).all());
            controls.add(KavoraSetting.ofInt("nrc.trainingIterations", SettingGroup.NRC, "l", "t", 1, 16, 2,
                    () -> trainingIterations[0], next -> trainingIterations[0] = next));
            var settings = new KavoraSettings(controls);
            var store = new KavoraSettingsStore(file);

            store.load(settings);

            boolean customized = cloudSamples != highSamples;
            assertEquals(new KavoraQualitySelection(QualityPreset.HIGH, customized), settings.quality());
            assertEquals(cloudSamples, settings.byId("clouds.samples").get());
            assertEquals(8, trainingIterations[0]);
            assertEquals(2.5, artistic[0]);
            var root = JsonParser.parseString(Files.readString(file)).getAsJsonObject();
            assertEquals(7, root.get("version").getAsInt());
            assertEquals(customized, root.getAsJsonObject("quality").get("custom").getAsBoolean());
            assertEquals(customized ? java.util.Set.of("clouds.samples", "nrc.trainingIterations", "f")
                            : java.util.Set.of("nrc.trainingIterations", "f"),
                    root.getAsJsonObject("settings").keySet());
        }
    }
}

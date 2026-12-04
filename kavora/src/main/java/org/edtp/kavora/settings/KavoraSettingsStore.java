/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.settings;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.google.gson.JsonPrimitive;
import org.edtp.kavora.QualityPreset;
import org.edtp.kavora.logic.AtmosphereDimension;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.io.Reader;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.List;
import java.util.Map;
import java.util.LinkedHashMap;
import java.util.Optional;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Persists the visual selection and its editable values independently of display reconstruction. */
public final class KavoraSettingsStore {

    private static final Logger LOGGER = LoggerFactory.getLogger(KavoraSettingsStore.class);
    private static final int FIRST_RELEASE_SCHEMA = 3;
    private static final int VERSION = 7;
    private static final Gson GSON = new GsonBuilder().setPrettyPrinting().create();

    private final Path file;
    private boolean preserveFile;

    public KavoraSettingsStore(Path file) {
        this.file = file;
    }

    public void save(KavoraSettings settings) {
        settings.afterVisualApply();
        if (preserveFile) return;
        JsonObject root = new JsonObject();
        root.addProperty("version", VERSION);
        JsonObject quality = new JsonObject();
        quality.addProperty("base", settings.quality().base().id());
        quality.addProperty("custom", settings.quality().customized());
        root.add("quality", quality);
        JsonObject values = new JsonObject();
        for (KavoraSetting<?> s : settings.all()) {
            // Unedited artistic defaults must remain available to world/biome conf layers.
            if (!KavoraQualityPresets.owns(s.id()) && s.isDefault()) {
                continue;
            }
            switch (s.kind()) {
                case BOOL -> values.addProperty(s.id(), (Boolean) s.get());
                case INT -> values.addProperty(s.id(), (Integer) s.get());
                case FLOAT -> values.addProperty(s.id(), (Double) s.get());
            }
        }
        root.add("settings", values);
        write(root);
    }

    private void write(JsonObject root) {
        try {
            if (file.getParent() != null) {
                Files.createDirectories(file.getParent());
            }
            Path temporary = file.resolveSibling(file.getFileName() + ".tmp");
            try (Writer w = new OutputStreamWriter(Files.newOutputStream(temporary), StandardCharsets.UTF_8)) {
                GSON.toJson(root, w);
            }
            try {
                Files.move(temporary, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            } catch (AtomicMoveNotSupportedException e) {
                Files.move(temporary, file, StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (IOException e) {
            LOGGER.warn("Failed to save RTX settings to {}", file, e);
        }
    }

    public void load(KavoraSettings settings) {
        preserveFile = false;
        if (!Files.exists(file)) {
            return;
        }
        JsonObject root;
        JsonObject values;
        QualityPreset base = settings.quality().base();
        int version;
        try (Reader r = new InputStreamReader(Files.newInputStream(file), StandardCharsets.UTF_8)) {
            root = JsonParser.parseReader(r).getAsJsonObject();
            version = root.has("version") ? root.get("version").getAsBigDecimal().intValueExact() : 0;
            if (version < FIRST_RELEASE_SCHEMA || version > VERSION) {
                preserveFile = true;
                LOGGER.warn("RTX settings file {} has unsupported schema {}; preserving it", file, version);
                return;
            }
            migrate(root, version);
            values = root.getAsJsonObject("settings");
            if (values == null) throw new IllegalArgumentException("Missing settings object");
            if (root.has("quality")) {
                JsonObject selection = root.getAsJsonObject("quality");
                base = QualityPreset.byId(selection.get("base").getAsString()).orElse(base);
            }
        } catch (Exception e) {
            preserveFile = true;
            LOGGER.warn("Failed to read RTX settings from {}, ignoring", file, e);
            return;
        }
        Map<KavoraSetting<?>, Object> loaded = new LinkedHashMap<>();
        if (root.has("quality")) {
            KavoraQualityPresets.values(base).forEach((id, value) -> {
                KavoraSetting<?> setting = settings.byId(id);
                if (setting != null) loaded.put(setting, value);
            });
        }
        for (Map.Entry<String, JsonElement> entry : values.entrySet()) {
            KavoraSetting<?> setting = settings.byId(entry.getKey());
            if (setting == null) {
                LOGGER.warn("Unknown RTX setting id '{}' in config, skipping", entry.getKey());
                continue;
            }
            Object value = readEntry(setting, entry.getValue());
            if (value != null) loaded.put(setting, value);
        }
        loaded.forEach(KavoraSettingsStore::applyEntry);
        settings.afterVisualApply();
        settings.setQuality(KavoraQualityPresets.selection(settings, base, KavoraSetting::get));
        if (version < VERSION) {
            JsonObject quality = root.has("quality") ? root.getAsJsonObject("quality") : new JsonObject();
            quality.addProperty("base", base.id());
            quality.addProperty("custom", settings.quality().customized());
            root.add("quality", quality);
            write(root);
        }
    }

    private static void migrate(JsonObject root, int version) {
        while (version < VERSION) {
            switch (version) {
                case 3 -> migrateRelease3To4(root.getAsJsonObject("settings"));
                case 4 -> migrateRelease4To5(root.getAsJsonObject("settings"));
                case 5 -> migrateRelease5To6(root);
                case 6 -> migrateRelease6To7(root);
                default -> throw new IllegalArgumentException("No migration from settings schema " + version);
            }
            root.addProperty("version", ++version);
        }
    }

    private static void migrateRelease3To4(JsonObject values) {
        values.remove("image.saturation");
        for (String suffix : java.util.List.of("range", "anisotropy", "baseHeight", "heightFalloff",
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

    private static void migrateRelease4To5(JsonObject values) {
        // This control has always affected all translucent materials.
        JsonElement strength = values.remove("water.normalStrength");
        if (strength != null && !values.has("materials.translucentNormalStrength")) {
            values.add("materials.translucentNormalStrength", strength);
        }
        // Absent water settings inherit the former constants and the installed underwater profile.
    }

    private static void migrateRelease5To6(JsonObject root) {
        JsonObject selection = root.getAsJsonObject("quality");
        JsonObject values = root.getAsJsonObject("settings");
        if (values == null) return;
        values.remove("clouds.transport");
        values.remove("clouds.skyResolution");
        values.remove("clouds.anisotropy");
        values.remove("cache.combine");
        var base = stockPreset(selection);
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
        // Schema 5 saved stock sample budgets. An explicit distance was a separate user edit.
        dropStockValue(values, "clouds.samples", previousViewSamples);
        dropStockValue(values, "clouds.shadowSamples", previousShadowSamples);
    }

    private static Optional<QualityPreset> stockPreset(JsonObject selection) {
        if (selection == null || !selection.has("base")) return Optional.empty();
        JsonElement custom = selection.get("custom");
        if (custom == null || !custom.isJsonPrimitive() || !custom.getAsJsonPrimitive().isBoolean()
                || custom.getAsBoolean()) return Optional.empty();
        return QualityPreset.byId(selection.get("base").getAsString());
    }

    private static void migrateRelease6To7(JsonObject root) {
        JsonObject values = root.getAsJsonObject("settings");
        if (values == null) return;
        for (String id : List.of("lighting.indirect", "cache.records", "cache.primary", "cache.filter",
                "cache.spatialJitter", "cache.lodJitter", "materials.pomRestir")) {
            values.remove(id);
        }

        var stock = stockPreset(root.getAsJsonObject("quality"));
        if (stock.isEmpty() || stock.get() == QualityPreset.ULTRA) return;
        QualityPreset base = stock.get();
        // Only remove the released preset's saved values. Explicit edits still override the new profile.
        dropStockValue(values, "clouds.samples", release6Budget(base, 40, 28, 16));
        dropStockValue(values, "clouds.distance", release6Budget(base, 24000, 18000, 12000));
        dropStockValue(values, "clouds.highSamples", release6Budget(base, 12, 8, 4));
        dropStockValue(values, "clouds.highDistance", release6Budget(base, 24000, 20000, 16000));
        dropStockValue(values, "clouds.shadowSamples", release6Budget(base, 12, 8, 4));
        if (matchesStockInt(values, "fog.integration", 1)
                && matchesStockInt(values, "fog.integrationResolution", release6Budget(base, 8, 12, 16))) {
            values.remove("fog.integration");
            values.remove("fog.integrationResolution");
        }
        dropStockValue(values, "lighting.bounces", release6Budget(base, 2, 1, 1));
        dropStockValue(values, "lighting.initialSamples", release6Budget(base, 3, 2, 1));
        dropStockValue(values, "lighting.spatialSamples", release6Budget(base, 2, 1, 1));
        dropStockValue(values, "lighting.disocclusionSamples", release6Budget(base, 3, 2, 2));
        dropStockValue(values, "lighting.risSamples", release6Budget(base, 5, 3, 2));
        int opticalBounces = release6Budget(base, 8, 4, 2);
        dropStockValue(values, "reflection.bounces", opticalBounces);
        dropStockValue(values, "refraction.bounces", opticalBounces);
        dropStockValue(values, "materials.pom", release6Budget(base, 2, 1, 3));
        dropStockValue(values, "materials.pomIterations", release6Budget(base, 48, 24, 8));
        if (base == QualityPreset.HIGH && new JsonPrimitive(false).equals(values.get("materials.pomTransmissionSilhouettes"))) {
            values.remove("materials.pomTransmissionSilhouettes");
        }
    }

    private static int release6Budget(QualityPreset base, int high, int medium, int low) {
        return switch (base) {
            case HIGH -> high;
            case MEDIUM -> medium;
            case LOW -> low;
            case ULTRA -> throw new IllegalArgumentException("The Ultra budgets did not change");
        };
    }

    private static void dropStockValue(JsonObject values, String id, int previousDefault) {
        if (matchesStockInt(values, id, previousDefault)) values.remove(id);
    }

    private static boolean matchesStockInt(JsonObject values, String id, int previousDefault) {
        JsonElement value = values.get(id);
        return value != null && value.isJsonPrimitive() && value.getAsJsonPrimitive().isNumber()
                && value.getAsBigDecimal().compareTo(java.math.BigDecimal.valueOf(previousDefault)) == 0;
    }

    private Object readEntry(KavoraSetting<?> setting, JsonElement value) {
        try {
            return switch (setting.kind()) {
                case BOOL -> value.getAsBoolean();
                case INT -> {
                    int v = value.getAsInt();
                    if (!setting.inRange(v)) {
                        warnRange(setting, v);
                        yield null;
                    }
                    yield v;
                }
                case FLOAT -> {
                    double v = value.getAsDouble();
                    if (!setting.inRange(v)) {
                        warnRange(setting, v);
                        yield null;
                    }
                    yield v;
                }
            };
        } catch (Exception e) {
            LOGGER.warn("Failed to read saved RTX setting '{}', skipping", setting.id(), e);
            return null;
        }
    }

    @SuppressWarnings("unchecked")
    private static <T> void applyEntry(KavoraSetting<T> setting, Object value) {
        boolean different = setting.kind() == KavoraSetting.Kind.FLOAT
                ? Float.compare(((Number) setting.get()).floatValue(), ((Number) value).floatValue()) != 0
                : !setting.get().equals(value);
        if (different || KavoraQualityPresets.owns(setting.id())) setting.apply((T) value);
    }

    private void warnRange(KavoraSetting<?> setting, double v) {
        LOGGER.warn("Saved RTX setting '{}' value {} out of range [{}, {}], skipping",
                setting.id(), v, setting.min(), setting.max());
    }
}

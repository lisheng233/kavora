/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.texture;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

class BlockTextureManagerEmissionTest {

    @Test
    void automaticMaterialDetailCommitsOnceWithOtherMaterialChanges() {
        BlockTextureManager manager = new BlockTextureManager(null);
        assertTrue(manager.isAutoPbr());
        manager.setAutoPbr(false);
        manager.setTerrainEmissionMultiplier(.5f);
        assertTrue(manager.commitMaterialSettings());
        assertFalse(manager.commitMaterialSettings());
        assertFalse(manager.isAutoPbr());
        assertEquals(50f, manager.terrainEmissionIntensity());
    }

    @Test
    void terrainEmissionMultiplierScalesTheAuthoredMaterialIntensity() {
        BlockTextureManager manager = new BlockTextureManager(null);

        assertEquals(1.0f, manager.getTerrainEmissionMultiplier());
        assertEquals(100.0f, manager.terrainEmissionIntensity());

        manager.setTerrainEmissionMultiplier(0.25f);
        assertEquals(0.25f, manager.getTerrainEmissionMultiplier());
        assertEquals(100.0f, manager.terrainEmissionIntensity());
        assertTrue(manager.commitMaterialSettings());
        assertEquals(25.0f, manager.terrainEmissionIntensity());
        assertFalse(manager.commitMaterialSettings());

        manager.setTerrainEmissionMultiplier(0.0f);
        assertEquals(25.0f, manager.terrainEmissionIntensity());
        assertTrue(manager.commitMaterialSettings());
        assertEquals(0.0f, manager.terrainEmissionIntensity());
    }

    @Test
    void terrainEmissionMultiplierStaysWithinItsSettingsRange() {
        BlockTextureManager manager = new BlockTextureManager(null);

        manager.setTerrainEmissionMultiplier(-1.0f);
        assertEquals(0.0f, manager.getTerrainEmissionMultiplier());

        manager.setTerrainEmissionMultiplier(100.0f);
        assertEquals(
                BlockTextureManager.MAX_TERRAIN_EMISSION_MULTIPLIER,
                manager.getTerrainEmissionMultiplier());
    }

    @Test
    void itemGlowAlphaBlendsWithoutBecomingARefractiveVolume() {
        assertEquals(BlockTextureManager.L_ITEM_BLEND,
                BlockTextureManager.layerType("item_blend"));
        assertTrue(BlockTextureManager.isBlendedLayer(BlockTextureManager.L_ITEM_BLEND));
        assertFalse(BlockTextureManager.isTranslucentLayer(BlockTextureManager.L_ITEM_BLEND));
    }

    @Test
    void lensMaterialScalesItsEmissionIndependently() {
        assertEquals(0.0f, BlockTextureManager.scaledEmissionIntensity(100.0f, 0.0f));
        assertEquals(100.0f, BlockTextureManager.scaledEmissionIntensity(100.0f, 1.0f));
        assertEquals(
                100_000.0f,
                BlockTextureManager.scaledEmissionIntensity(100.0f, 1000.0f));
        assertEquals(0.0f, BlockTextureManager.scaledEmissionIntensity(100.0f, -1.0f));
    }
}

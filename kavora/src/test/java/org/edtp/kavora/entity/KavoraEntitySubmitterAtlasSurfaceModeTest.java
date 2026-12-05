/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.entity;

import org.edtp.kavora.texture.BlockTextureManager;
import net.minecraft.resources.Identifier;
import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class KavoraEntitySubmitterAtlasSurfaceModeTest {

    private static final Identifier ENTITY_TEXTURE =
            Identifier.fromNamespaceAndPath("minecraft", "textures/entity/creeper/creeper.png");

    @Test
    void aHeldTranslucentBlockKeepsItsTranslucentSurface() {
        assertEquals(RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                        BlockTextureManager.L_TRANS, false));
    }

    @Test
    void aGeneratedItemCardKeepsItsCapturedTransparency() {
        // The generated card's overlay is drawn through Minecraft's translucent
        // item layer. Alpha blending keeps its authored coverage instead of
        // alpha testing it into solid texels.
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_TRANSLUCENT,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, true));
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_TRANSLUCENT,
                KavoraEntitySubmitter.atlasSurfaceMode(ENTITY_TEXTURE,
                        RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, true));
    }

    @Test
    void aMovingBlockIsNotAnItemCard() {
        // MovingBlockFeatureRenderer also supplies a QuadInstance, but its quads
        // are not tagged by ItemModelGenerator. The captured translucent atlas
        // mode must narrow exactly as it did before the item path existed.
        assertEquals(RenderLayerUtils.SurfaceMode.CUTOUT,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, false));
    }

    @Test
    void generatedItemOpaqueAndCutoutModesBecomeCardModes() {
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_OPAQUE,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.OPAQUE,
                        EntityRenderContext.NO_BLOCK_ITEM, true));
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_CUTOUT,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.CUTOUT,
                        EntityRenderContext.NO_BLOCK_ITEM, true));
    }

    @Test
    void anEnchantedItemKeepsItsGlintWithoutTerrainPom() {
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_GLINT_CUTOUT_CARD,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.ITEM_GLINT_TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, true));
        // A non-card item keeps the original glint material, including POM.
        assertEquals(RenderLayerUtils.SurfaceMode.ITEM_GLINT_CUTOUT,
                KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                        RenderLayerUtils.SurfaceMode.ITEM_GLINT_TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, false));
    }

    @Test
    void aHeldClearGlassBlockTakesTheGlassSurfaceWhateverItWasCapturedAs() {
        // Vanilla draws clear glass through its cutout item layer, while terrain
        // gives the placed block a refracting layer of its own.
        for (RenderLayerUtils.SurfaceMode captured : new RenderLayerUtils.SurfaceMode[] {
                RenderLayerUtils.SurfaceMode.CUTOUT, RenderLayerUtils.SurfaceMode.TRANSLUCENT}) {
            for (boolean generated : new boolean[] {false, true}) {
                assertEquals(RenderLayerUtils.SurfaceMode.GLASS,
                        KavoraEntitySubmitter.atlasSurfaceMode(BlockTextureManager.BLOCK_ATLAS_ID,
                                captured, BlockTextureManager.L_GLASS, generated),
                        captured.name() + " generated=" + generated);
            }
        }
    }

    @Test
    void otherAtlasSurfaceModesAreLeftAloneForOrdinaryGeometry() {
        for (RenderLayerUtils.SurfaceMode mode : RenderLayerUtils.SurfaceMode.values()) {
            if (mode.base() == RenderLayerUtils.SurfaceMode.TRANSLUCENT) {
                continue;
            }
            assertEquals(mode, KavoraEntitySubmitter.atlasSurfaceMode(
                    BlockTextureManager.BLOCK_ATLAS_ID, mode, EntityRenderContext.NO_BLOCK_ITEM, false),
                    mode.name());
        }
    }

    @Test
    void texturesOtherThanTheAtlasAreNeverNarrowed() {
        // A genuinely translucent entity layer, a ghast or a slime, must keep it,
        // and an entity texture is never glass.
        assertEquals(RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                KavoraEntitySubmitter.atlasSurfaceMode(ENTITY_TEXTURE,
                        RenderLayerUtils.SurfaceMode.TRANSLUCENT,
                        EntityRenderContext.NO_BLOCK_ITEM, false));
        assertEquals(RenderLayerUtils.SurfaceMode.CUTOUT,
                KavoraEntitySubmitter.atlasSurfaceMode(ENTITY_TEXTURE,
                        RenderLayerUtils.SurfaceMode.CUTOUT, BlockTextureManager.L_GLASS, false));
    }

    @Test
    void aHeldBlockBorrowsTheAtlasMaterialItsPlacedCounterpartUses() {
        assertEquals(BlockTextureManager.L_TRANS,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.TRANSLUCENT));
        assertEquals(BlockTextureManager.layerType("glass"),
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.GLASS));
        assertEquals(BlockTextureManager.L_CUTOUT,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.CUTOUT));
        assertEquals(BlockTextureManager.L_CUTOUT,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.OPAQUE));
    }

    @Test
    void aGeneratedItemCardBorrowsANonRefractiveMaterialWithoutTerrainPom() {
        assertEquals(BlockTextureManager.L_ITEM_BLEND,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.ITEM_TRANSLUCENT));
        assertEquals(BlockTextureManager.L_CUTOUT,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.ITEM_CUTOUT));
        assertEquals(BlockTextureManager.L_SOLID,
                KavoraEntitySubmitter.atlasLayerType(RenderLayerUtils.SurfaceMode.ITEM_OPAQUE));
        assertEquals(BlockTextureManager.L_CUTOUT,
                KavoraEntitySubmitter.atlasLayerType(
                        RenderLayerUtils.SurfaceMode.ITEM_GLINT_CUTOUT_CARD));
        assertTrue(BlockTextureManager.isBlendedLayer(BlockTextureManager.L_ITEM_BLEND));
        assertFalse(BlockTextureManager.isTranslucentLayer(BlockTextureManager.L_ITEM_BLEND));
    }
}

/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.entity;

/**
 * ItemModelGenerator layer recorded on each quad it bakes.
 *
 * <p>A tint index is not enough to identify a texture layer: ordinary block and
 * item models use it for dyeing, and moving blocks also render baked quads with
 * a QuadInstance. Only quads tagged here came from a generated item model, so
 * only those get a per-layer shell offset or the item-card material.
 */
public interface BakedQuadItemModelLayer {

    int NO_ITEM_MODEL_LAYER = -1;

    int kavora$itemModelLayer();

    void kavora$setItemModelLayer(int layer);
}

/* SPDX-License-Identifier: MIT */
#pragma once

#define AIR_SHADOW_RESOLUTION 256
#define AIR_SHADOW_PROJECTION_SCALE_KM 0.064f
#define AIR_SHADOW_TILE_SIZE 8
#define AIR_SHADOW_TILE_COUNT (AIR_SHADOW_RESOLUTION / AIR_SHADOW_TILE_SIZE)
// Store one depth bound per workgroup after the base projection. Both light
// layers keep a single image/view and are produced in the same dispatch.
#define AIR_SHADOW_BOUND_ROWS ((AIR_SHADOW_TILE_COUNT * AIR_SHADOW_TILE_COUNT + AIR_SHADOW_RESOLUTION - 1) / AIR_SHADOW_RESOLUTION)
#define AIR_SHADOW_BUILD_BINDING 40

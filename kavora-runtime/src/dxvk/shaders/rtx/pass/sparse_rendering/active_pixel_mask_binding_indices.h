/*
* Copyright (c) 2025-2026, NVIDIA CORPORATION. All rights reserved.
*
* Permission is hereby granted, free of charge, to any person obtaining a
* copy of this software and associated documentation files (the "Software"),
* to deal in the Software without restriction, including without limitation
* the rights to use, copy, modify, merge, publish, distribute, sublicense,
* and/or sell copies of the Software, and to permit persons to whom the
* Software is furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
* THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
* LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
* FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
* DEALINGS IN THE SOFTWARE.
*/
#pragma once

#include "rtx/pass/common_binding_indices.h"

#define ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH 8
#define ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT 4

#define ACTIVE_PIXEL_MASK_BLOCK_WIDTH 4
#define ACTIVE_PIXEL_MASK_BLOCK_HEIGHT 2

#define ADAPTIVE_MACRO_TILE_WIDTH 16
#define ADAPTIVE_MACRO_TILE_HEIGHT 16
#define ADAPTIVE_MACRO_TILE_THREADS (ADAPTIVE_MACRO_TILE_WIDTH * ADAPTIVE_MACRO_TILE_HEIGHT)
#define ADAPTIVE_TILE_ALLOCATION_BINDING 212
#define ADAPTIVE_PREVIOUS_COLOR_BINDING 213
#define ADAPTIVE_PREVIOUS_DEPTH_BINDING 214
#define ADAPTIVE_PREVIOUS_MOTION_BINDING 215
#define ADAPTIVE_PREVIOUS_NORMAL_BINDING 216
#define ADAPTIVE_OLDER_LUMINANCE_BINDING 217
#define ADAPTIVE_PREVIOUS_LUMINANCE_BINDING 218
#define ADAPTIVE_PREVIOUS_SPECULAR_MOTION_BINDING 219

// Input-Outputs

#define ACTIVE_PIXEL_MASK_BINDING_RADIANCE_CACHE_UPDATE_QUERY_RESERVOIR_INPUT_OUTPUT 205

// Outputs

#define ACTIVE_PIXEL_MASK_BINDING_ACTIVE_PIXEL_MASK_OUTPUT             210
#define ACTIVE_PIXEL_MASK_BINDING_PIXEL_SAMPLING_RATE_OUTPUT           211

#define ACTIVE_PIXEL_MASK_MIN_BINDING ACTIVE_PIXEL_MASK_BINDING_RADIANCE_CACHE_UPDATE_QUERY_RESERVOIR_INPUT_OUTPUT

#if ACTIVE_PIXEL_MASK_MIN_BINDING <= COMMON_MAX_BINDING
#error "Increase the base index of Sparse Pixel Mask bindings to avoid overlap with common bindings!"
#endif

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

enum class SparseRenderingMode : uint32_t {
  Off = 0,
  Uniform = 1,
};

enum class PerPixelRateNoiseSource : uint32_t {
  WhiteNoise = 0,
  BlueNoise = 1,
};

inline uint32_t sparseRelativeRank(uint32_t rank, uint32_t start) {
  return (rank - start) & 255u;
}

inline bool sparseRankIsActive(uint32_t rank, uint32_t start, uint32_t count) {
  return sparseRelativeRank(rank, start) < count;
}

inline float sparseConditionalQuantile(uint32_t relativeRank, uint32_t count, float jitter, float phase) {
  const float shifted = (float(relativeRank) + jitter) / float(count) + phase;
  return shifted >= 1.0f ? shifted - 1.0f : shifted;
}

// Note: ensure 16B alignment
struct SparseRenderingArgs
{
  // Every mode other than Off also compacts the GBuffer.
  // Compaction runs ahead of the GBuffer, active pixels store their GBuffer at their compacted slot,
  // and inactive pixels store only the per-pixel outputs.
  // Code that holds only a pixel coordinate reaches the compacted outputs through CompactedPixelIndices.
  SparseRenderingMode mode;
  PerPixelRateNoiseSource perPixelRateNoiseSource;
  float pixelSamplingRate;
  uint resampledNrcTrainingPaths;

  uint enableSparsePrimaryRayMissComposition;
  uint enableSparseVolumetricsPrimaryHit;
  uint enableSparseVolumetricsPrimaryMiss;
  uint enableLightIdentityResolution;

  // Cyclic interval in the 256 ranks of the spatial blue-noise tile.
  uint blueNoiseStartRank;
  uint activeRankCount;
  // Holds the number of 64x64 Morton squares that fit across the compacted storage.
  uint compactedStorageSquaresPerRow;
  // Holds the number of usable compacted storage slots. Active pixels past it are clamped to inactive.
  uint compactedStorageCapacity;

  // These are the albedo guide settings of the prepare RR pass, which the compacted GBuffer applies itself.
  uint pad3;
  float guideRoughnessDemodulationMultiplier;
  float guideRoughnessDemodulationOffset;
  uint resampledSharcUpdatePaths;

  uint enableSparseAwareAlphaBlendSearch;
  uint pad0;
  uint pad1;
  uint pad2;
};

#ifdef __cplusplus
static_assert(sizeof(SparseRenderingArgs) % 16 == 0);
#endif

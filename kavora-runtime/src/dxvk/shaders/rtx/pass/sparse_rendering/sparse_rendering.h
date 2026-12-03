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

inline uint32_t sparseReverseBits(uint32_t bits) {
#ifdef __cplusplus
  bits = ((bits >> 1) & 0x55555555u) | ((bits & 0x55555555u) << 1);
  bits = ((bits >> 2) & 0x33333333u) | ((bits & 0x33333333u) << 2);
  bits = ((bits >> 4) & 0x0f0f0f0fu) | ((bits & 0x0f0f0f0fu) << 4);
  bits = ((bits >> 8) & 0x00ff00ffu) | ((bits & 0x00ff00ffu) << 8);
  return (bits >> 16) | (bits << 16);
#else
  return reversebits(bits);
#endif
}

inline float sparseOpticalQuantile(uint32_t rank, uint32_t pixelJitter, uint32_t sweep) {
  // A cyclic active interval is balanced in the low rank bits. Reversing them makes
  // those the leading bits of the spatial strata, regardless of the interval length.
  const uint32_t spatial = sparseReverseBits(rank) | (pixelJitter & 0x00ffffffu);
  // The digital shift permutes the spatial strata. For a fixed pixel, each aligned
  // block of sweeps visits every matching stratum even as the activity rate changes.
  const uint32_t bits = spatial ^ sparseReverseBits(sweep) ^ 0x0d73e62bu;
  return float(bits >> 8) * (1.0f / 16777216.0f);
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
  float guideRoughnessDemodulationMultiplier;
  float guideRoughnessDemodulationOffset;

  uint enableSparseAwareAlphaBlendSearch;
  // Complete sweeps share one optical phase, including ranks revisited by the final interval.
  uint blueNoiseSweep;
};

#ifdef __cplusplus
static_assert(sizeof(SparseRenderingArgs) % 16 == 0);
#endif

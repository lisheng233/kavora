/*
* Copyright (c) 2026, NVIDIA CORPORATION. All rights reserved.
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
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/sparse_rendering/active_pixel_mask_binding_indices.h"
#include "rtx/pass/sparse_rendering/sparse_rendering.slangh"
#include "rtx/pass/sparse_rendering/per_pixel_rate.slangh"
#include "rtx/pass/sharc/sharc_update_grid.slangh"
#include "rtx/pass/gbuffer/primary_intersection.slangh"

groupshared float HitDistances[ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT][ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH];

float relativeDepthDiscontinuity(float center, float adjacent)
{
  return abs(center - adjacent) / max(1e-3f, max(center, adjacent));
}

// Differences of rounded prefix offsets spend exactly the original quantized
// budget across valid lanes, even when the last workgroup is partial.
uint allocateDepthEdgeRate(uint score, uint level, uint range, bool inBounds)
{
  const int count = int(WaveActiveCountBits(inBounds));
  const int lane = int(WavePrefixCountBits(inBounds));
  const int total = int(WaveActiveSum(score));
  const int before = count * int(WavePrefixSum(score)) - lane * total;
  const int after = before + count * int(score) - total;
  const float scale = float(range) / float(16 * count);
  const int adjustment = int(floor(float(after) * scale + 0.5f)) - int(floor(float(before) * scale + 0.5f));
  return uint(int(level) + adjustment);
}

// The low three Morton bits belong to one 4x2 active-mask block.
uint2 samplingTilePixel(uint morton)
{
  return uint2((morton & 1u) | ((morton >> 1) & 2u) | ((morton >> 2) & 4u),
    ((morton >> 1) & 1u) | ((morton >> 2) & 2u));
}

bool selectStratifiedPixel(uint2 tileOrigin, uint2 extent, uint baseLevel, uint pixelLevel, uint noiseRank)
{
  const uint rows = min(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT, extent.y - tileOrigin.y);
  const uint columns = min(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH, extent.x - tileOrigin.x);
  const uint precedingPixels = tileOrigin.y * extent.x + tileOrigin.x * rows;
  const uint phase = uintHash(cb.frameIdx ^ 0x6a1208ebu) % 255u;
  const uint tilePhase = ((precedingPixels % 255u) * baseLevel + phase) % 255u;
  const uint remainder = (rows * columns * baseLevel) % 255u;
  const uint split = 255u - remainder;
  // Rotate the phase inside its fixed-count interval. This preserves the
  // frame budget and the marginal probabilities while decorrelating tiles.
  const bool extraSample = tilePhase >= split;
  const uint start = extraSample ? split : 0u;
  const uint size = extraSample ? remainder : split;
  const uint localPhase = start + (tilePhase - start + noiseRank) % size;
  return (localPhase + WavePrefixSum(pixelLevel)) % 255u + pixelLevel >= 255u;
}

// Input-Outputs

layout(r32ui, binding = ACTIVE_PIXEL_MASK_BINDING_RADIANCE_CACHE_UPDATE_QUERY_RESERVOIR_INPUT_OUTPUT)
RWTexture2D<uint> RadianceCacheUpdateQueryReservoir;

// Outputs

layout(r8, binding = ACTIVE_PIXEL_MASK_BINDING_PIXEL_SAMPLING_RATE_OUTPUT)
RWTexture2D<float> PixelSamplingRate;

layout(r8ui, binding = ACTIVE_PIXEL_MASK_BINDING_ACTIVE_PIXEL_MASK_OUTPUT)
RWTexture2D<uint> ActivePixelMask;

[shader("compute")]
[numthreads(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT, 1)]
void main(uint3 groupId : SV_GroupID)
{
  const SparseRenderingArgs args = cb.sparseRenderingArgs;
  const bool adaptive = args.mode == SparseRenderingMode::ContentAdaptive;
  const uint lane = WaveGetLaneIndex();
  const uint2 tileOrigin = groupId.xy * uint2(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT);
  // The frame's blue-noise layer decorrelates each tile's Morton ordering.
  const uint noiseRank = adaptive ? quantizeSamplingRate(BlueNoise.Load(int4(groupId.xy & 127u, cb.frameIdx & 63u, 0)).r) : 0u;
  const uint scramble = noiseRank >> 3u;
  const uint2 local = samplingTilePixel(lane ^ scramble);
  const uint2 pixelCoordinate = tileOrigin + local;
  const bool inBounds = all(pixelCoordinate < cb.camera.resolution);
  const uint baseLevel = quantizeSamplingRate(args.pixelSamplingRate);
  uint level = inBounds ? baseLevel : 0;
  if (adaptive)
  {
    bool materialChanged;
    HitDistances[local.y][local.x] = loadPrimaryIntersectionDepth(min(pixelCoordinate, cb.camera.resolution - 1), materialChanged);
    GroupMemoryBarrierWithGroupSync();

    const float depth = HitDistances[local.y][local.x];
    const float left = HitDistances[local.y][max(1u, local.x) - 1u];
    const float right = HitDistances[local.y][min(local.x + 1u, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH - 1u)];
    const float top = HitDistances[max(1u, local.y) - 1u][local.x];
    const float bottom = HitDistances[min(local.y + 1u, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT - 1u)][local.x];
    const float dx = max(relativeDepthDiscontinuity(depth, left), relativeDepthDiscontinuity(depth, right));
    const float dy = max(relativeDepthDiscontinuity(depth, top), relativeDepthDiscontinuity(depth, bottom));
    const float risk = materialChanged ? 1.0f : smoothstep(0.02f, 0.15f, max(dx, dy));
    const uint score = inBounds ? uint(round(16.0f * risk)) : 0u;
    const uint range = min(baseLevel / 2u, 255u - baseLevel);
    const uint allocated = allocateDepthEdgeRate(score, baseLevel, range, inBounds);
    level = inBounds ? allocated : 0u;
  }

  // Use the same quantized level for the mask and for the R8 radiance compensation input.
  const float quantizedRate = dequantizeSamplingRate(level);
  const bool active = adaptive ? selectStratifiedPixel(tileOrigin, cb.camera.resolution, baseLevel, level, noiseRank)
    : inBounds && isActivePixelFromSamplingRate(pixelCoordinate, quantizedRate, args, cb.frameIdx);
  const uint ballot = WaveActiveBallot(active).x;
  if (lane < 4u)
  {
    const uint2 block = activePixelMaskCoordinate(tileOrigin) + uint2(lane >> 1, lane & 1u);
    if (all(block < args.activePixelMaskExtent))
    {
      const uint bits = (ballot >> (8u * (lane ^ (scramble >> 3)))) & 255u;
      uint mask = 0;
      [unroll]
      for (uint i = 0; i < 8; ++i)
      {
        const uint2 pixel = samplingTilePixel(i);
        mask |= ((bits >> (i ^ (scramble & 7u))) & 1u) << (pixel.x + ACTIVE_PIXEL_MASK_BLOCK_WIDTH * pixel.y);
      }
      ActivePixelMask[block] = mask;
    }
  }
  if (!inBounds)
  {
    return;
  }
  PixelSamplingRate[pixelCoordinate] = quantizedRate;

  // All active pixels compete, with inverse-rate weights in the training reservoirs.
  if (cb.sparseRenderingArgs.resampledNrcTrainingPaths && active)
  {
    const uvec2 trainingPixelCoordinate = Nrc::calculateTrainingPixelCoordinate(pixelCoordinate, cb.nrcArgs);
    if (all(trainingPixelCoordinate < uvec2(cb.nrcArgs.activeTrainingDimensions)))
    {
      const uvec2 cellOrigin =
        Nrc::calculateTrainingCellOriginInQuerySpace(trainingPixelCoordinate, cb.nrcArgs);
      const uvec2 queryPixelOffsetInCell = pixelCoordinate - cellOrigin;

      // Only enter candidates the offset field can address. Storing a wrapped offset would hand the cell's training
      // path to a different pixel, which may not even be active this frame.
      if (Nrc::isNrcTrainingQueryPixelOffsetRepresentable(queryPixelOffsetInCell))
      {
        const uint key = calculateNrcTrainingQueryKey(pixelCoordinate, cb.frameIdx, quantizedRate);

        InterlockedMax(RadianceCacheUpdateQueryReservoir[trainingPixelCoordinate],
          Nrc::packNrcTrainingQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }

  if (cb.sparseRenderingArgs.resampledSharcUpdatePaths && active)
  {
    const uvec2 updatePixelCoordinate = Sharc::calculateUpdatePixelCoordinate(pixelCoordinate, cb.sharcArgs);
    if (all(updatePixelCoordinate < uvec2(cb.sharcArgs.activeUpdateDimensions)))
    {
      const uvec2 cellOrigin = Sharc::calculateUpdateCellOriginInQuerySpace(updatePixelCoordinate, cb.sharcArgs);
      const uvec2 queryPixelOffsetInCell = pixelCoordinate - cellOrigin;

      // Being unsigned, the offset also fails this when the separately rounded scales put the cell origin past the pixel.
      if (isCacheUpdateQueryPixelOffsetRepresentable(queryPixelOffsetInCell))
      {
        const uint key = calculateNrcTrainingQueryKey(pixelCoordinate, cb.frameIdx, quantizedRate);
        InterlockedMax(RadianceCacheUpdateQueryReservoir[updatePixelCoordinate],
          packCacheUpdateQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }
}

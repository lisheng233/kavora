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
uint allocateDepthEdgeRate(uint score, uint level, uint range)
{
  const int count = int(WaveActiveCountBits(true));
  const int lane = int(WavePrefixCountBits(true));
  const int total = int(WaveActiveSum(score));
  const int before = count * int(WavePrefixSum(score)) - lane * total;
  const int after = before + count * int(score) - total;
  const float scale = float(range) / float(16 * count);
  const int adjustment = int(floor(float(after) * scale + 0.5f)) - int(floor(float(before) * scale + 0.5f));
  return uint(int(level) + adjustment);
}

// Input-Outputs

layout(r32ui, binding = ACTIVE_PIXEL_MASK_BINDING_RADIANCE_CACHE_UPDATE_QUERY_RESERVOIR_INPUT_OUTPUT)
RWTexture2D<uint> RadianceCacheUpdateQueryReservoir;

// Outputs

layout(r8, binding = ACTIVE_PIXEL_MASK_BINDING_PIXEL_SAMPLING_RATE_OUTPUT)
RWTexture2D<float> PixelSamplingRate;

[shader("compute")]
[numthreads(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT, 1)]
void main(uint3 dispatchThreadId : SV_DispatchThreadID, uint3 groupThreadId : SV_GroupThreadID)
{
  const uvec2 pixelCoordinate = dispatchThreadId.xy;
  const SparseRenderingArgs args = cb.sparseRenderingArgs;
  const bool adaptive = args.mode == SparseRenderingMode::ContentAdaptive;
  if (adaptive)
  {
    const RayHitInfo hit = loadPrimaryIntersection(min(pixelCoordinate, cb.camera.resolution - 1));
    HitDistances[groupThreadId.y][groupThreadId.x] = hit.hasHit ? hit.hitDistance : 0.0f;
    GroupMemoryBarrierWithGroupSync();
  }
  if (any(pixelCoordinate >= cb.camera.resolution))
  {
    return;
  }

  uint level = args.mode == SparseRenderingMode::Off ? 255u : quantizeSamplingRate(args.pixelSamplingRate);
  uint trainingLevel = level;
  if (adaptive)
  {
    const uint2 local = groupThreadId.xy;
    const float depth = HitDistances[local.y][local.x];
    const float dx = relativeDepthDiscontinuity(depth, HitDistances[local.y][local.x ^ 1u]);
    const float dy = relativeDepthDiscontinuity(depth, HitDistances[local.y ^ 1u][local.x]);
    const uint score = uint(round(16.0f * smoothstep(0.02f, 0.15f, max(dx, dy))));
    const uint range = min(level / 2, 255u - level);
    // Cache paths compete at the minimum sampling probability using the same draw.
    // Every training candidate is active and each pixel has the same chance to compete.
    trainingLevel = level - range;
    level = allocateDepthEdgeRate(score, level, range);
  }

  // The rate is stored in an R8_UNORM texture (8-bit / 256 levels). Hardware UNORM
  // rounding is implementation-defined, so explicitly round-to-nearest here. This ensures the
  // value seen by every consumer is as intended, keeping the per-pixel sampling rate used for sample
  // drawing in sync with the scale used for radiance reconstruction.
  // Store the dequantized value so the mask pass reads back exactly what the activity test here used.
  const float quantizedRate = dequantizeSamplingRate(level);
  PixelSamplingRate[pixelCoordinate] = quantizedRate;

  // Enter uniformly eligible active pixels into their training cells' reservoirs.
  const float trainingRate = dequantizeSamplingRate(trainingLevel);
  const bool isCacheUpdateCandidate = isActivePixelFromSamplingRate(pixelCoordinate, trainingRate, args, cb.frameIdx);
  if (cb.sparseRenderingArgs.resampledNrcTrainingPaths && isCacheUpdateCandidate)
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
        const uint key = calculateNrcTrainingQueryKey(pixelCoordinate, cb.frameIdx, trainingRate);

        InterlockedMax(RadianceCacheUpdateQueryReservoir[trainingPixelCoordinate],
          Nrc::packNrcTrainingQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }

  if (cb.sparseRenderingArgs.resampledSharcUpdatePaths && isCacheUpdateCandidate)
  {
    const uvec2 updatePixelCoordinate = Sharc::calculateUpdatePixelCoordinate(pixelCoordinate, cb.sharcArgs);
    if (all(updatePixelCoordinate < uvec2(cb.sharcArgs.activeUpdateDimensions)))
    {
      const uvec2 cellOrigin = Sharc::calculateUpdateCellOriginInQuerySpace(updatePixelCoordinate, cb.sharcArgs);
      const uvec2 queryPixelOffsetInCell = pixelCoordinate - cellOrigin;

      // Being unsigned, the offset also fails this when the separately rounded scales put the cell origin past the pixel.
      if (isCacheUpdateQueryPixelOffsetRepresentable(queryPixelOffsetInCell))
      {
        const uint key = calculateNrcTrainingQueryKey(pixelCoordinate, cb.frameIdx, trainingRate);
        InterlockedMax(RadianceCacheUpdateQueryReservoir[updatePixelCoordinate],
          packCacheUpdateQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }
}

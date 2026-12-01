/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/sparse_rendering/active_pixel_mask_binding_indices.h"
#include "rtx/pass/sparse_rendering/per_pixel_rate.slangh"
#include "rtx/pass/gbuffer/primary_intersection.slangh"
#include "rtx/pass/ray_reconstruction/specular_motion.slangh"
import "rtx/concept/camera/camera.slang";

layout(binding = ADAPTIVE_PREVIOUS_COLOR_BINDING)
Texture2D<float4> PreviousColor;
layout(binding = ADAPTIVE_PREVIOUS_DEPTH_BINDING)
Texture2D<float> PreviousViewZ;
layout(binding = ADAPTIVE_PREVIOUS_MOTION_BINDING)
Texture2D<float2> PreviousMotion;
layout(binding = ADAPTIVE_PREVIOUS_NORMAL_BINDING)
Texture2D<float4> PreviousNormalRoughness;
layout(binding = ADAPTIVE_PREVIOUS_SPECULAR_MOTION_BINDING)
Texture2D<float2> PreviousSpecularMotion;
layout(binding = ADAPTIVE_OLDER_LUMINANCE_BINDING)
Texture2D<float> OlderLuminance;
layout(r16f, binding = ADAPTIVE_PREVIOUS_LUMINANCE_BINDING)
RWTexture2D<float> PreviousLuminance;
layout(rg32ui, binding = ADAPTIVE_TILE_ALLOCATION_BINDING)
RWTexture2D<uint2> TileAllocation;

static const uint2 kPixelTile = uint2(ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_WIDTH, ACTIVE_PIXEL_MASK_THREADGROUP_SIZE_HEIGHT);
static const uint2 kMacroTiles = uint2(ADAPTIVE_MACRO_TILE_WIDTH, ADAPTIVE_MACRO_TILE_HEIGHT);
groupshared uint ScoreSum[ADAPTIVE_MACRO_TILE_THREADS / 32];

float logLuminance(uint2 pixel)
{
  return log2(1.0f + max(0.0f, calcBt709Luminance(PreviousColor[pixel].rgb)));
}

float opticalRisk(uint2 pixel, uint2 extent, uint historyFrames)
{
  bool changed;
  const float depth = loadPrimaryIntersectionDepth(pixel, changed);
  if (changed)
  {
    return 1.0f;
  }
  if (historyFrames == 0 || depth <= 0.0f)
  {
    return 0.0f;
  }

  const Ray ray = rayCreatePrimaryFromPixel(cb.camera, pixel);
  // Both camera transforms are already expressed in the current scene frame.
  const float3 world = ray.origin + ray.direction * depth;
  const float4 clip = mul(cb.camera.prevWorldToProjection, float4(world, 1));
  if (clip.w <= 0.0f)
  {
    return 1.0f;
  }
  const int2 previous = cameraNDCToPixelCoordinate(cb.camera, clip.xy / clip.w);
  if (any(previous < 0) || any(previous >= int2(extent)))
  {
    return 1.0f;
  }
  const float expected = abs(mul(cb.camera.prevWorldToView, float4(world, 1)).z);
  const float observed = abs(PreviousViewZ[previous]);
  const float depthRisk = smoothstep(0.015f, 0.08f, abs(observed - expected) / max(expected, 0.25f));
  const float4 guide = PreviousNormalRoughness[previous];
  const float2 motion = PreviousMotion[previous];
  const float2 specular = PreviousSpecularMotion[previous];
  const float opticalMotion = validRRSpecularMotion(specular) ? length(specular - motion) : 0.0f;
  const float specularRisk = dot(guide.xyz, guide.xyz) > 0.5f
    ? (1.0f - smoothstep(0.12f, 0.5f, guide.w)) * smoothstep(0.2f, 6.0f, max(length(motion), opticalMotion)) : 0.0f;

  float lightRisk = 0;
  const int2 older = int2(round(float2(previous) + motion));
  if (historyFrames >= 2 && all(older >= 0) && all(older < int2(extent)))
  {
    const float prior = OlderLuminance[uint2(older) / kPixelTile];
    lightRisk = smoothstep(0.12f, 0.65f, abs(logLuminance(previous) - prior));
  }
  return max(depthRisk, max(specularRisk, lightRisk));
}

[shader("compute")]
[numthreads(ADAPTIVE_MACRO_TILE_WIDTH, ADAPTIVE_MACRO_TILE_HEIGHT, 1)]
void main(uint3 group : SV_GroupID, uint2 local : SV_GroupThreadID, uint lane : SV_GroupIndex)
{
  const uint2 extent = cb.camera.resolution;
  const uint2 macroOrigin = group.xy * kMacroTiles * kPixelTile;
  const uint2 macroSize = min(kMacroTiles * kPixelTile, extent - macroOrigin);
  const uint2 tile = group.xy * kMacroTiles + local;
  const uint2 origin = local * kPixelTile;
  const uint2 size = min(kPixelTile, macroSize - min(macroSize, origin));
  const uint count = size.x * size.y;
  const uint countPrefix = min(origin.y, macroSize.y) * macroSize.x + min(origin.x, macroSize.x) * size.y;
  const uint historyFrames = cb.sparseRenderingArgs.adaptiveHistoryFrames;
  uint score = 0;
  if (count > 0)
  {
    const uint2 center = macroOrigin + origin + size / 2;
    const uint2 nearCorner = macroOrigin + origin + min(uint2(1, 1), size - 1);
    const float risk = max(opticalRisk(center, extent, historyFrames), opticalRisk(nearCorner, extent, historyFrames));
    score = uint(round(16.0f * risk)) * count;
    PreviousLuminance[tile] = historyFrames > 0 ? logLuminance(center) : 0;
  }

  const uint wave = lane / 32;
  const uint waveTotal = WaveActiveSum(score);
  if (WaveIsFirstLane())
  {
    ScoreSum[wave] = waveTotal;
  }
  GroupMemoryBarrierWithGroupSync();
  uint prefix = WavePrefixSum(score);
  uint total = 0;
  [unroll]
  for (uint i = 0; i < ADAPTIVE_MACRO_TILE_THREADS / 32; i++)
  {
    total += ScoreSum[i];
    prefix += i < wave ? ScoreSum[i] : 0;
  }
  if (count == 0)
  {
    return;
  }

  const uint base = quantizeSamplingRate(cb.sparseRenderingArgs.pixelSamplingRate);
  const float mean = float(total) / float(macroSize.x * macroSize.y);
  const float range = float(min(base / 4, (255 - base) / 2)) / 16.0f;
  const int adjustmentBefore = int(round(range * (float(prefix) - mean * float(countPrefix))));
  const int adjustmentAfter = int(round(range * (float(prefix + score) - mean * float(countPrefix + count))));
  const uint first = uint(int(base * countPrefix) + adjustmentBefore);
  const uint mass = uint(int(base * count) + adjustmentAfter - adjustmentBefore);
  // Macro tiles retain the exact total budget. Their child masks share a single
  // systematic phase, including partial macro tiles at right and bottom edges.
  const uint preceding = macroOrigin.y * extent.x + macroOrigin.x * macroSize.y;
  TileAllocation[tile] = uint2(((preceding % 255u) * base + first) % 255u, mass);
}

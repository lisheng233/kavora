/* SPDX-License-Identifier: MIT */
#define ENABLE_VOLUMETRIC_RADIANCE_SCALE 1
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
#include "rtx/algorithm/volume_nrc_transport.slangh"
import "rtx/concept/volume/volume_nrc_grid.slang";

struct VolumeNrcSkyStats
{
  int3 brick;
  uint count;
  float visibility;
};

layout(binding = VOLUME_NRC_SKY_STATS_BINDING)
RWStructuredBuffer<VolumeNrcSkyStats> SkyStatistics;
layout(binding = VOLUME_NRC_SKY_SAMPLES_BINDING)
Texture2D<float4> SkySamples;
layout(binding = VOLUME_NRC_OBSERVATIONS_BINDING)
RWStructuredBuffer<VolumeNrcRootRecord> Roots;

[shader("compute")]
[numthreads(8, 4, 2)]
void main(uint3 task : SV_DispatchThreadID)
{
  const uint level = task.x / VOLUME_NRC_BRICKS_X;
  const int3 cell = int3(task.x % VOLUME_NRC_BRICKS_X, task.yz);
  const VolumeNrcGrid grid = VolumeNrcGrid(level, cb.volumeArgs.fogSceneOrigin,
    cb.volumeArgs.fogCacheCamera);
  const int3 key = grid.worldBase + cell;
  const uint index = grid.modelIndex(key);
  VolumeNrcSkyStats sky = SkyStatistics[index];
  const bool fresh = !sky.count || any(sky.brick != key);
  const uint keyHash = uintHash(uint3(key));
  // Keep previously learned bricks when the camera moves. Stagger distant
  // updates without leaving newly exposed bricks uninitialized.
  if (!fresh && level != 0 && ((keyHash + cb.frameIdx) & 3) != 0)
  {
    Roots[index].active = 0;
    return;
  }
  RAB_RandomSamplerState random = RAB_InitRandomSampler(uint2(index, keyHash), cb.frameIdx, 0);
  const float3 offset = float3(RAB_GetNextRandom(random), RAB_GetNextRandom(random), RAB_GetNextRandom(random));
  float skyTransmission;
  const float3 position = grid.position(cell, offset);
  VolumeNrcRootRecord root = {};
  root.radiance = volumeNrcRootTarget(position, SkySamples, fresh ? 0 : sky.visibility, random, root.path.medium, skyTransmission);
  root.active = 1;
  root.position = position;
  root.path.randomSeed = random.seed;
  root.path.randomIndex = random.index;
  root.path.allowBootstrap = !fresh && sky.count >= 2;
  Roots[index] = root;
  sky.brick = key;
  sky.count = fresh ? 1 : min(sky.count + 1, cb.volumeArgs.fogCacheMaxSamples);
  sky.visibility = lerp(sky.visibility, skyTransmission, rcp(float(sky.count)));
  SkyStatistics[index] = sky;
}

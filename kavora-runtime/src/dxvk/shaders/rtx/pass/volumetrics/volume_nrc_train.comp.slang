/* SPDX-License-Identifier: MIT */
#define ENABLE_VOLUMETRIC_RADIANCE_SCALE 1
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
#include "rtx/algorithm/volume_nrc_transport.slangh"
import "rtx/concept/volume/volume_nrc_grid.slang";
import "rtx/algorithm/volume_nrc_model.slang";

layout(binding = VOLUME_NRC_MODELS_BINDING)
RWStructuredBuffer<VolumeNrcModel> Models;
layout(binding = VOLUME_NRC_SKY_SAMPLES_BINDING)
Texture2D<float4> SkySamples;
layout(binding = VOLUME_NRC_WEIGHTS_BINDING)
RWByteAddressBuffer Weights;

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
  const bool fresh = Models[index].sampleCount == 0 || any(Models[index].brick != key);
  const uint keyHash = uintHash(uint3(key));
  // Keep previously learned bricks when the camera moves. Stagger distant
  // updates without leaving newly exposed bricks uninitialized.
  if (!fresh && level != 0 && ((keyHash + cb.frameIdx) & 3) != 0)
  {
    return;
  }
  RAB_RandomSamplerState random = RAB_InitRandomSampler(uint2(index, keyHash), cb.frameIdx, 0);
  const float3 offset = float3(RAB_GetNextRandom(random), RAB_GetNextRandom(random), RAB_GetNextRandom(random));
  float target[VOLUME_NRC_OUTPUTS];
  float skyTransmission;
  const float skyVisibility = fresh ? 0 : Models[index].skyVisibility;
  volumeNrcTraceTarget(grid.position(cell, offset), SkySamples, skyVisibility, random, target, skyTransmission);
  VolumeNrcModel model = fresh ? VolumeNrcModel::create(key) : Models[index];
  model.train(offset, target, skyTransmission, cb.volumeArgs.fogCacheMaxSamples);
  Models[index] = model;
  model.publish(Weights, index);
}

// SPDX-License-Identifier: MIT
import "rtx/algorithm/fog_radiance_cache.slang";
import "rtx/algorithm/volume_nrc_network.slang";
import "rtx/pass/volume_parameters.slang";
#include "rtx/pass/volumetrics/volume_nrc.h"

StructuredBuffer<float4> Parameters;
StructuredBuffer<VolumeNrcFeature> Features;
RWStructuredBuffer<int> Gradients;
ByteAddressBuffer PackedWeights;
StructuredBuffer<float4> Queries;
Sampler3D<float4>.Handle Atlas;
RWStructuredBuffer<float4> Results;
uint Count;

[shader("compute")]
[numthreads(32, 1, 1)]
void decode(uint lane : SV_GroupIndex)
{
  CoopVec<half, VOLUME_NRC_WIDTH> features = CoopVec<half, VOLUME_NRC_WIDTH>(0);
  features[0] = half(1);
  const VolumeRadiance value = predictVolumeRadiance(PackedWeights, features);
  if (lane < 3)
  {
    Results[lane] = value.moments[lane];
  }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void trainRareLight(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  VolumeArgs volume = {};
  VolumeRadiance target = {};
  [unroll]
  for (uint c = 0; c < 3; c++)
  {
    target.moments[c].w = index == 0 ? 128.0f : 0.0f;
  }
  trainVolumeRadiance(VolumeNrcEncoding(volume, Features, float3(0)), Parameters, target, Gradients);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void lookup(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  VolumeArgs volume = {};
  const float3 position = Queries[2 * index].xyz;
  const float4 view = Queries[2 * index + 1];
  const VolumeRadiance incident = fogIncidentRadiance(volume, Sampler3D<float4>(Atlas), position);
  Results[index] = float4(incident.evaluate(projectFogPhase(view.w, view.xyz)), fogRadianceCoverage(volume, position));
}

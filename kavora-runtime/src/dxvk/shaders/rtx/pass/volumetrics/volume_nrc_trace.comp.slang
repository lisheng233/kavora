/* SPDX-License-Identifier: MIT */
#define ENABLE_VOLUMETRIC_RADIANCE_SCALE 1
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
#include "rtx/algorithm/volume_nrc_transport.slangh"

layout(binding = VOLUME_NRC_SKY_SAMPLES_BINDING)
Texture2D<float4> SkySamples;
layout(binding = VOLUME_NRC_OBSERVATIONS_BINDING)
RWStructuredBuffer<VolumeNrcRootRecord> Roots;
layout(binding = VOLUME_NRC_SURFACE_PARAMS_BINDING)
RWStructuredBuffer<NrcRadianceParams> NrcSurfaceParams;
layout(binding = VOLUME_NRC_SURFACE_COUNTER_BINDING)
RWStructuredBuffer<uint> NrcSurfaceCounters;
layout(binding = VOLUME_NRC_SURFACE_RADIANCE_BINDING)
StructuredBuffer<float3> NrcSurfaceRadiance;
layout(binding = VOLUME_NRC_WEIGHTS_BINDING)
ByteAddressBuffer VolumeWeights;
layout(binding = VOLUME_NRC_ENCODING_BINDING)
Sampler3D<float2> VolumeEncoding;

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint index : SV_DispatchThreadID)
{
  if (!Roots[index].active) return;
  const VolumeNrcRootState root = Roots[index].path;
  RAB_RandomSamplerState random = { root.randomSeed, root.randomIndex };
  const VolumeNrcSurfaceCache surfaceCache = { NrcSurfaceParams, NrcSurfaceCounters, NrcSurfaceRadiance };
  const VolumeNrcContinuationTarget target = volumeNrcTraceContinuation(Roots[index].position, root.medium, SkySamples,
    surfaceCache, VolumeWeights, VolumeEncoding, root.allowBootstrap, random);

  // The trainer reads this slot as VolumeNrcObservation after the surface SDK batch.
  Roots[index].path = reinterpret<VolumeNrcRootState>(target.surface);
  VolumeRadiance radiance = Roots[index].radiance;
  radiance.addRadiance(target.radiance, target.direction);
  Roots[index].radiance = radiance;
}

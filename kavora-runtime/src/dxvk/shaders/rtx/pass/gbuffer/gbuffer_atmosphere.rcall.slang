/* SPDX-License-Identifier: MIT */
#define RAY_PIPELINE 1
import "rtx/utility/cloud_density.slang";

#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/common_bindings.slangh"
#include "rtx/algorithm/scene_air.slangh"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/utility/shader_types.slangh"
#include "rtx/utility/brdf.slangh"

layout(binding = GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
SamplerState LinearWrapSampler;
layout(binding = GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_Y_INPUT)
Sampler3D<float4> VolumeFilteredRadianceY;
layout(binding = GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_CO_CG_INPUT)
Sampler3D<float2> VolumeFilteredRadianceCoCg;
layout(binding = GBUFFER_BINDING_SKYPROBE)
SamplerCube<float3> SkyProbe;

#include "rtx/pass/gbuffer/atmosphere_call.slangh"
import "rtx/algorithm/atmosphere.slang";
#include "rtx/algorithm/scene_atmosphere.slangh"
import "rtx/algorithm/volume_optical_sampling.slang";
#include "rtx/algorithm/material_medium.slangh"

[shader("callable")]
void main(inout AtmosphereCallData data)
{
  AtmosphereSegment segment;
  FogScatterSample fog = {};
  if (data.medium != SURFACE_INDEX_INVALID)
  {
    const float u = volumeLightingSampleOffset(data.cameraPixel, cb.frameIdx);
    const float3 extinction = materialMediumExtinction(data.medium);
    const OpticalSample sample = sampleWaterScattering(extinction, cb.volumeArgs.waterScattering, data.distance, u);
    fog = { sample.weight, sample.distance };
    segment = emptyAtmosphereSegment();
    segment.transmittance = volumeTransmittance(extinction, data.distance);
  }
  else
  {
    segment = resolveSceneAtmosphere<true, true>(data.origin, data.direction, fog,
      data.distance, data.volumeHint, data.cloudAngularFootprint, data.cameraPixel);
  }
  data.radiance = segment.radiance;
  data.transmittance = segment.transmittance;
  data.cloudMoments = segment.cloudMoments;
  data.fogScatterWeight = fog.weight;
  data.fogScatterDistance = fog.distance;
}

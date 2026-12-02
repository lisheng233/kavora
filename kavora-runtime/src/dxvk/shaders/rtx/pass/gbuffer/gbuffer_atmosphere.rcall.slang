/* SPDX-License-Identifier: MIT */
#define RAY_PIPELINE 1
#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/common_bindings.slangh"
#include "rtx/algorithm/scene_air.slangh"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/utility/shader_types.slangh"
#include "rtx/utility/brdf.slangh"

layout(binding = GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
SamplerState LinearWrapSampler;
layout(binding = GBUFFER_BINDING_SKY_BACKGROUND_SAMPLER)
SamplerState SkyBackgroundSampler;
layout(binding = GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT)
Sampler3D<float4> VolumeFilteredRadiance;
layout(binding = GBUFFER_BINDING_SKYPROBE)
SamplerCube<float3> SkyProbe;

#include "rtx/pass/gbuffer/atmosphere_call.slangh"
import "rtx/algorithm/atmosphere.slang";
#include "rtx/algorithm/scene_atmosphere.slangh"

[shader("callable")]
void main(inout AtmosphereCallData data)
{
  FogScatterSample fog;
  uint packedFogIncident;
  const CloudScatteringKey cameraSample = { data.cameraPixel, 0 };
  const AtmosphereSegment segment = resolveSceneAtmosphere<SceneAtmosphereConsumer::OpticalCamera, true>(
    data.origin, data.direction, fog, packedFogIncident, data.distance, data.volumeHint,
    data.cloudAngularFootprint, cameraSample, data.sky, SkyBackgroundSampler);
  data.radiance = segment.radiance;
  data.transmittance = segment.transmittance;
  data.cloudMoments = segment.cloudMoments;
  data.fogScatterWeight = fog.weight;
  data.fogScatterDistance = fog.distance;
  data.packedFogIncident = packedFogIncident;
}

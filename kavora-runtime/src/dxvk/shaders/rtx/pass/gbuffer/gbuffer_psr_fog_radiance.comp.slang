/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/psr_fog_query.slangh"
#include "rtx/algorithm/scene_air.slangh"
#define AIR_SHADOW_HAS_GEOMETRY
#include "rtx/algorithm/scene_air_shadow.slangh"
#undef AIR_SHADOW_HAS_GEOMETRY
#include "rtx/algorithm/volume_nrc_inference.slangh"
import "rtx/algorithm/fog_radiance_cache.slang";

layout(binding = GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
SamplerState LinearWrapSampler;
layout(binding = GBUFFER_BINDING_VOLUME_NRC_WEIGHTS)
ByteAddressBuffer Weights;
layout(binding = GBUFFER_BINDING_VOLUME_NRC_ENCODING)
Sampler3D<float2> Encoding;
layout(rg16f, binding = GBUFFER_BINDING_SHARED_RADIANCE_RG_OUTPUT)
RWTexture2D<float2> SharedRadianceRG;
layout(r16f, binding = GBUFFER_BINDING_SHARED_RADIANCE_B_OUTPUT)
RWTexture2D<float> SharedRadianceB;

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 pixel : SV_DispatchThreadID)
{
  if (any(pixel >= cb.camera.resolution))
  {
    return;
  }
  const PsrFogQuery query = loadPsrFogQuery(pixel.y * cb.camera.resolution.x + pixel.x);
  if (query.total <= 0)
  {
    return;
  }
  const float3 direction = snorm2x16ToSphereDirection(query.direction);
  const VolumeArgs volume = cb.volumeArgs;
  const AirTables air = sceneAirTables(volume.air, LinearWrapSampler);
  float3 incident = sampleFogDirectLight<SceneAtmosphereFog, SceneAirVisibility>(volume, air, direction, query.position);
  if (fogRadianceContains(volume, query.position))
  {
    const SphericalHarmonic indirect = volumeNrcIncident(Weights, Encoding, volume, query.position);
    incident += indirect.evaluateHenyeyGreenstein(direction, volume.volumetricFogAnisotropy);
  }
  const float3 radiance = (query.total * query.weight) * incident;
  SharedRadianceRG[pixel] += radiance.rg;
  SharedRadianceB[pixel] += radiance.b;
}

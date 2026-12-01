/* SPDX-License-Identifier: MIT */
import "rtx/concept/camera/camera.slang";
import "rtx/algorithm/cloud_sky.slang";
import "rtx/algorithm/atmosphere.slang";
#include "rtx/pass/common_bindings.slangh"
#include "rtx/algorithm/scene_air.slangh"
#include "rtx/algorithm/scene_air_shadow.slangh"
#include "rtx/algorithm/scene_cloud_lighting.slangh"
#include "rtx/algorithm/environment_radiance.slangh"
#include "rtx/pass/clouds/cloud_sky_binding_indices.h"
#include "rtx/utility/math.slangh"
#include "rtx/utility/noise.slangh"

layout(binding = CLOUD_SKY_BINDING_OUTPUT)
RWTexture2DArray<float4> CloudSky;
layout(binding = CLOUD_SKY_BINDING_PROBE)
SamplerCube<float3> CloudSkyProbe;
layout(binding = CLOUD_SKY_BINDING_AIR_SAMPLER)
SamplerState CloudAirSampler;

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 pixel : SV_DispatchThreadID)
{
  const uint2 extent = uint2(CLOUD_SKY_RESOLUTION * 2, CLOUD_SKY_RESOLUTION);
  if (any(pixel >= extent))
  {
    return;
  }
  const VolumeArgs volume = cb.volumeArgs;
  const float3 direction = cloudSkyDirection((float2(pixel) + 0.5f) / float2(extent), volume.clouds.up);
  const float3 origin = cameraGetWorldPosition(cb.camera);
  const AtmosphereRay ray = createAtmosphereRay<ClearAtmosphereFog>(volume, origin, direction,
    floatMax, 0, kCloudSkyTexelAngle, volumeLightingSampleOffset(pixel, cb.frameIdx));
  const float split = cloudSkyTailStart(volume, origin, direction);
  const CloudRayLighting cloudLight = sceneCloudRayLighting(volume.clouds, direction, ray.firstCloud < ray.endpoint);
  const CloudLightingCache lighting = sceneCloudLightingCache();
  const AirTables air = sceneAirTables(volume.air, CloudAirSampler);
  const AtmosphereSegment tail = integrateAtmosphereRange<ClearAtmosphereFog, ClearFogRadiance, SceneAirVisibility>(volume, {},
    CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, lighting, ray, split, floatMax, cloudLight, air);
  CloudSky[uint3(pixel, kCloudSkyTailRadianceLayer)] = float4(tail.radiance, tail.cloudMoments.y);
  CloudSky[uint3(pixel, kCloudSkyTailTransmittanceLayer)] = float4(tail.transmittance, tail.cloudMoments.x);
  // The sky bank samples this layer every frame, including clear skies and
  // underwater transport when camera fog and Ray Reconstruction are off.
  const AtmosphereSegment near = integrateAtmosphereRange<ClearAtmosphereFog, ClearFogRadiance, SceneAirVisibility>(volume, {},
    CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, lighting, ray, 0, split, cloudLight, air);
  const float3 boundary = sampleIndirectEnvironmentRadiance(direction, CloudSkyProbe, CloudAirSampler);
  const float3 radiance = applySkyTransfer(near.radiance, near.transmittance,
    applySkyTransfer(tail.radiance, tail.transmittance, boundary));
  CloudSky[uint3(pixel, kCloudSkyIrradianceLayer)] = float4(radiance, tail.cloudMoments.z);
}

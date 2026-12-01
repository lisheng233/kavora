/* SPDX-License-Identifier: MIT */
#define RAY_TRACING_PRIMARY_RAY 1
#define GBUFFER_FEATURE_DEBUG_VIEW 0
import "rtx/algorithm/clouds.slang";
import "rtx/concept/surface_material/translucent_medium.slang";

#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/common_bindings.slangh"
#include "rtx/concept/ray/ray.slangh"
#include "rtx/algorithm/scene_air.slangh"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/utility/brdf.slangh"

layout(binding = GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
SamplerState LinearWrapSampler;
layout(push_constant)
ConstantBuffer<GbufferPushConstants> push;

#include "rtx/pass/gbuffer/primary_haze_cache.slangh"
#include "rtx/algorithm/material_medium.slangh"
#include "rtx/algorithm/environment_radiance.slangh"
#include "rtx/algorithm/scene_cloud_lighting.slangh"
#include "rtx/algorithm/cloud_camera_samples.slangh"
#include "rtx/utility/cloud_noise.slangh"

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 invocation : SV_DispatchThreadID)
{
  const uint2 pixel = invocation + uint2(0, push.dispatchOffsetY);
  if (any(pixel >= cb.camera.resolution))
  {
    return;
  }

  const float2 center = float2(pixel) + 0.5f;
  const float endpoint = loadAtmosphereEndpoint(pixel);
  const CachedAtmosphereHaze haze = CachedAtmosphereHaze(center);
  const uint medium = cb.startInMediumMaterialIndex;
  if (medium != SURFACE_INDEX_INVALID)
  {
    const float3 extinction = materialMediumExtinction(medium);
    AtmosphereSegment transfer = emptyAtmosphereSegment();
    if (isWaterMedium(medium, cb.waterMediumMaterialIndex) && any(cb.volumeArgs.waterScattering > 0))
    {
      transfer.radiance = haze.prefix<true>(endpoint).radiance;
    }
    transfer.transmittance = volumeTransmittance(extinction, endpoint);
    storePrimaryAtmosphere(pixel, transfer);
    return;
  }

  const Ray cameraRay = rayCreatePrimaryFromPixel(cb.camera, pixel);
  AtmosphereRay ray = createAtmosphereRay<ClearAtmosphereFog>(cb.volumeArgs,
    cameraRay.origin, cameraRay.direction, endpoint);
  const bool hasCloud = ray.firstCloud < endpoint;
  if (cb.enableDLSSRR && hasCloud && endpoint == floatMax && cb.domeLightArgs.active)
  {
    const float phaseWeight = min(cloudBackgroundPhaseWeight(cb.domeLightArgs.projectedBackgrounds[0],
      ray.direction, ray.cloudAngularFootprint), cloudBackgroundPhaseWeight(cb.domeLightArgs.projectedBackgrounds[1],
      ray.direction, ray.cloudAngularFootprint));
    // Finite camera segments and their continuations share the fixed prefix rule.
    // The sky phase is independent of the conditional scattering reservoir.
    ray.cloudDensityPhase = cloudCameraDensityPhase(cloudNoiseHash(uint3(pixel, 0), kCloudNoiseSeed),
      cb.frameIdx, phaseWeight);
  }
  const CloudRayLighting cloudLight = sceneCloudRayLighting(cb.volumeArgs.clouds, cameraRay.direction, hasCloud);
  const AirTables air = sceneAirTables(cb.volumeArgs.air, LinearWrapSampler);
  const CloudLightingCache light = sceneCloudLightingCache();
  const bool sampled = cb.enableDLSSRR && !cb.volumeArgs.clouds.referenceViewScattering;
  const float scatteringQuantile = sampled && hasCloud ? cloudScatteringQuantile(pixel, cb.frameIdx) : 0.0f;
  const AtmosphereSegment transfer = integrateAtmosphereWithHaze<CachedAtmosphereHaze, true>(cb.volumeArgs, haze,
    CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, light, ray, 0, endpoint, cloudLight, air,
    sampled, scatteringQuantile);
  storePrimaryAtmosphere(pixel, transfer);
}

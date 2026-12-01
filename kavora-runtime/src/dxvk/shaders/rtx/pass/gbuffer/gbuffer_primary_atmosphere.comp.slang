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
      transfer.radiance = haze.prefix(endpoint, extinction).radiance;
    }
    transfer.transmittance = volumeTransmittance(extinction, endpoint);
    storePrimaryAtmosphere(pixel, transfer);
    return;
  }

  const Ray cameraRay = rayCreatePrimaryFromPixel(cb.camera, pixel);
  const AtmosphereRay ray = createAtmosphereRay<ClearAtmosphereFog>(cb.volumeArgs, CloudPhaseSampler,
    cameraRay.origin, cameraRay.direction, endpoint);
  const float3 ambient = ray.hasCloud ? sampleCloudAmbientRadiance(cb.volumeArgs.clouds) : float3(0);
  const float sampleOffset = cloudPixelSampleOffset(pixel, cb.frameIdx);
  const AirTables air = sceneAirTables(cb.volumeArgs.air, LinearWrapSampler);
  const CloudLightingCache light = sceneCloudLightingCache();
  const bool sampled = cb.enableDLSSRR && !cb.volumeArgs.clouds.referenceViewScattering;
  const float scatteringQuantile = sampled && ray.hasCloud ? cloudScatteringQuantile(pixel, cb.frameIdx) : 0.0f;
  const AtmosphereSegment transfer = integrateAtmosphereWithHaze<CachedAtmosphereHaze, true>(cb.volumeArgs, haze, sampleOffset,
    CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, light, ray, 0, endpoint, ambient, air,
    sampled, scatteringQuantile);
  storePrimaryAtmosphere(pixel, transfer);
}

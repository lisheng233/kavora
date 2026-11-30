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
#include "rtx/algorithm/environment_radiance.slangh"
#include "rtx/algorithm/scene_cloud_lighting.slangh"
#include "rtx/utility/noise.slangh"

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
  const Ray cameraRay = rayCreatePrimaryFromPixel(cb.camera, pixel);
  const float3 medium = translucentMediumExtinction(cb.startInMediumMaterialIndex, surfaceMaterials);
  const AtmosphereRay ray = createAtmosphereRay<ClearAtmosphereFog>(cb.volumeArgs, CloudPhaseSampler,
    cameraRay.origin, cameraRay.direction, 0, medium);
  const float3 ambient = ray.hasCloud ? sampleCloudAmbientRadiance(cb.volumeArgs.clouds) : float3(0);
  const CachedAtmosphereHaze haze = CachedAtmosphereHaze(center);
  const float sampleOffset = cloudPixelSampleOffset(pixel, cb.frameIdx);
  const float endpoint = loadAtmosphereEndpoint(pixel);
  const AirTables air = sceneAirTables(cb.volumeArgs.air, LinearWrapSampler);
  const CloudLightingCache light = sceneCloudLightingCache();
  AtmosphereSegment transfer;
  if (cb.enableDLSSRR && cb.volumeArgs.clouds.enable)
  {
    RNG rng = createRNGStream(pixel, cb.frameIdx, RNGStream::CloudScattering);
    const float scramble = ray.hasCloud ? getNextSampleBlueNoise(rng) : 0.0f;
    const uint seed = uintHash(uint3(pixel, cb.frameIdx + 0x42e095dfu));
    transfer = integrateAtmosphereWithHaze<CachedAtmosphereHaze, true>(cb.volumeArgs, haze, sampleOffset,
      CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, light, ray, 0, endpoint, ambient, air, seed, scramble);
  }
  else
  {
    transfer = integrateAtmosphereWithHaze<CachedAtmosphereHaze, false>(cb.volumeArgs, haze, sampleOffset,
      CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, light, ray, 0, endpoint, ambient, air);
  }
  storePrimaryAtmosphere(pixel, transfer);
}

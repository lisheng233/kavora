/* SPDX-License-Identifier: MIT */
#define RAY_TRACING_PRIMARY_RAY 1
#define GBUFFER_FEATURE_DEBUG_VIEW 0
import "rtx/concept/surface_material/translucent_medium.slang";

#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/common_bindings.slangh"
#include "rtx/concept/ray/ray.slangh"
#include "rtx/algorithm/scene_air.slangh"
#include "rtx/algorithm/scene_air_shadow.slangh"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/utility/brdf.slangh"
#include "rtx/utility/noise.slangh"
#include "rtx/algorithm/volume_lighting.slangh"

layout(binding = GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
SamplerState LinearWrapSampler;

#include "rtx/pass/gbuffer/primary_haze_cache.slangh"
#include "rtx/algorithm/fog_sky.slangh"
#include "rtx/algorithm/material_medium.slangh"
import "rtx/algorithm/volume_optical_sampling.slang";

float2 hazeSceneDepths(uint2 begin, uint2 end, out bool sky)
{
  float nearest = floatMax;
  float farthest = 0.0f;
  sky = false;
  for (uint y = begin.y; y <= end.y; ++y)
  {
    for (uint x = begin.x; x <= end.x; ++x)
    {
      const float depth = loadAtmosphereEndpoint(uint2(x, y));
      nearest = min(nearest, depth);
      if (depth < floatMax)
      {
        farthest = max(farthest, depth);
      }
      else
      {
        sky = true;
      }
    }
  }
  return float2(nearest, farthest);
}

void sortHazeDepths(inout float depths[GBUFFER_HAZE_COLUMN_ENDPOINTS], float end)
{
  // The last slot owns the terminal transfer. Clipped interior anchors are
  // identical to it and can instead use the implicit identity at distance zero.
  [unroll]
  for (uint i = 0; i < GBUFFER_HAZE_COLUMN_ENDPOINTS - 1; ++i)
  {
    if (depths[i] >= end) depths[i] = 0.0f;
  }
  [unroll]
  for (uint i = 0; i < GBUFFER_HAZE_COLUMN_ENDPOINTS - 1; ++i)
  {
    [unroll]
    for (uint j = i + 1; j < GBUFFER_HAZE_COLUMN_ENDPOINTS - 1; ++j)
    {
      const float near = min(depths[i], depths[j]);
      depths[j] = max(depths[i], depths[j]);
      depths[i] = near;
    }
  }
}

void integrateHazeColumn(uint2 column, AtmosphereRay ray, float2 scene, bool sky, VolumeArgs volume)
{
  const float2 air = ray.airInterval;
  const float2 fog = ray.fogInterval;
  const float mediaEnd = max(air.y, fog.y);
  const float end = sky ? mediaEnd : min(mediaEnd, scene.y);
  const AirTables airTables = sceneAirTables(volume.air, LinearWrapSampler);
  const float finiteNear = scene.x == floatMax ? 0.0f : min(scene.x, end);
  const float finiteFar = scene.x == floatMax ? end : min(scene.y, end);
  // Keep scene depths, the fog boundaries and depth samples through the air.
  // The uppermost anchor covers the end of all radiance-producing media.
  float depths[GBUFFER_HAZE_COLUMN_ENDPOINTS] = { finiteNear, finiteFar, fog.x, fog.y,
    lerp(air.x, air.y, 0.03125f), lerp(air.x, air.y, 0.125f), lerp(air.x, air.y, 0.5f), end };
  sortHazeDepths(depths, end);
  const float4 phase = projectFogPhase(volume.volumetricFogAnisotropy, ray.direction);
  const float3 exteriorFog = fog.y > fog.x ? evaluateFogSky(phase) : float3(0);
  var haze = IntegratedAtmosphereHaze<SceneAtmosphereFog, ClearFogRadiance, SceneAirVisibility, true>(
    {}, volume, ray, end, airTables, exteriorFog);
  const uint base = hazeColumnOffset(column);
  FogScatterEstimate estimate = FogScatterEstimate(ray.lightingSampleOffset);
  AtmosphereSegment prefix = emptyAtmosphereSegment();
  float previous = 0;
  for (uint i = 0; i < GBUFFER_HAZE_COLUMN_ENDPOINTS; ++i)
  {
    const float next = depths[i];
    if (next > previous)
    {
      const AtmosphereSegment interval = haze.collect(volume, ray, previous, next, airTables, prefix.transmittance, estimate);
      prefix = composeAtmosphereSegments(prefix, interval);
    }
    const uint offset = base + GBUFFER_HAZE_QUERY_WORDS + i * GBUFFER_HAZE_COLUMN_ENDPOINT_WORDS;
    PathStorage[offset] = asuint(next);
    if (next > 0.0f || i == GBUFFER_HAZE_COLUMN_ENDPOINTS - 1)
    {
      storeHazePrefix(offset, prefix);
    }
    previous = next;
  }
  storeHazeScatterQuery(base, estimate.sample());
}

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 column : SV_DispatchThreadID)
{
  const uint stride = hazeColumnStride();
  if (any(column >= columnExtent(stride)))
  {
    return;
  }

  const uint2 begin = column * stride;
  const uint2 end = min(begin + stride - 1, cb.camera.resolution - 1);
  const Ray cameraRay = hazeColumnCameraRay(column, stride);
  // A column is used by bilinear reconstruction beyond its own tile. Include
  // every pixel with a nonzero weight before shortening the integral.
  const uint padding = stride / 2;
  const uint2 supportBegin = uint2(max(int2(begin) - int(padding), 0));
  const uint2 supportEnd = min(end + padding, cb.camera.resolution - 1);
  bool sky;
  const float2 scene = hazeSceneDepths(supportBegin, supportEnd, sky);
  const float u = volumeLightingSampleOffset(column, cb.frameIdx);
  const uint medium = cb.startInMediumMaterialIndex;
  if (medium != SURFACE_INDEX_INVALID)
  {
    if (isWaterMedium(medium, cb.waterMediumMaterialIndex) && any(cb.volumeArgs.waterScattering > 0))
    {
      const OpticalSample sample = sampleWaterScattering(materialMediumExtinction(medium),
        cb.volumeArgs.waterScattering, sky ? floatMax : scene.y, u);
      storeHazeScatterQuery(hazeColumnOffset(column, true), { sample.weight, sample.distance });
    }
    return;
  }

  VolumeArgs volume = cb.volumeArgs;
  volume.clouds.enable = 0;
  const AtmosphereRay ray = createAtmosphereRay<SceneAtmosphereFog>(volume, cameraRay.origin,
    cameraRay.direction, sky ? floatMax : scene.y, 0, 0, u);
  integrateHazeColumn(column, ray, scene, sky, volume);
}

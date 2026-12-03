/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/primary_haze_cache.slangh"
#include "rtx/pass/gbuffer/fog_lighting.slangh"

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 column : SV_DispatchThreadID)
{
  const uint stride = hazeColumnStride();
  if (any(column >= columnExtent(stride)))
  {
    return;
  }
  const bool water = cb.startInMediumMaterialIndex != SURFACE_INDEX_INVALID;
  const uint base = hazeColumnOffset(column, water);
  FogScatterSample sample = loadHazeScatterQuery(base);
  if (!any(sample.weight > 0))
  {
    return;
  }
  const Ray ray = hazeColumnCameraRay(column, stride);
  const uint lights = water ? 3u : (1u << (asuint(sample.distance) >> 31u));
  sample.distance = abs(sample.distance);
  const float3 position = ray.origin + ray.direction * sample.distance;
  const float3 radiance = sample.weight * resolveFogLighting<true>(position, ray.direction, water, lights);
  // This slot changes from a query weight to a resolved radiance at the same depth.
  storeHazeScatterQuery(base, { radiance, sample.distance });
}

/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/primary_haze_cache.slangh"
#include "rtx/pass/gbuffer/fog_lighting.slangh"

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint2 column : SV_DispatchThreadID)
{
  const uint stride = hazeColumnStride();
  if (any(column >= columnExtent(stride)) || cb.startInMediumMaterialIndex != SURFACE_INDEX_INVALID)
  {
    return;
  }
  const uint base = hazeColumnOffset(column);
  const FogScatterSample sample = loadHazeScatterQuery(base);
  if (!any(sample.weight > 0))
  {
    return;
  }
  const Ray ray = hazeColumnCameraRay(column, stride);
  const float3 position = ray.origin + ray.direction * sample.distance;
  const float3 radiance = sample.weight * resolveFogLighting(position, ray.direction);
  [unroll]
  for (uint i = 0; i < GBUFFER_HAZE_COLUMN_ENDPOINTS; ++i)
  {
    const uint offset = base + i * GBUFFER_HAZE_COLUMN_ENDPOINT_WORDS;
    if (sample.distance <= asfloat(PathStorage[offset]))
    {
      const float3 value = asfloat(uint3(PathStorage[offset + 1], PathStorage[offset + 2], PathStorage[offset + 3])) + radiance;
      PathStorage[offset + 1] = asuint(value.x);
      PathStorage[offset + 2] = asuint(value.y);
      PathStorage[offset + 3] = asuint(value.z);
    }
  }
}

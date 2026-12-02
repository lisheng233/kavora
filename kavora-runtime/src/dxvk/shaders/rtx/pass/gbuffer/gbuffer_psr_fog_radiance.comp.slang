/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/psr_fog_query.slangh"
#include "rtx/pass/gbuffer/fog_lighting.slangh"

layout(binding = GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT)
Sampler3D<float4> VolumeFilteredRadiance;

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
  // Each branch already contributed its published indirect radiance. The one
  // visibility/MLP query estimates direct light and the signed interpolation residual.
  const float3 residual = resolveFogLighting(query.position, direction, query.water)
    - psrFogIndirect(VolumeFilteredRadiance, query.position, query.direction, query.water);
  const float3 radiance = (query.total * query.weight) * residual;
  SharedRadianceRG[pixel] += radiance.rg;
  SharedRadianceB[pixel] += radiance.b;
}

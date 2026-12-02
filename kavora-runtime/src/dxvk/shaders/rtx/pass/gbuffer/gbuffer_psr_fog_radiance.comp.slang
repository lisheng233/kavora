/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/psr_fog_query.slangh"
#include "rtx/pass/gbuffer/fog_lighting.slangh"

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
  // Each segment contributed its proxy before the optical paths selected this residual.
  const float3 residual = resolveFogLighting(query.position, direction, query.water)
    - rgb9e5ToColor(query.packedIncident);
  const float3 radiance = (query.total * unpackOpticalWeight(query.packedWeight)) * residual;
  SharedRadianceRG[pixel] += radiance.rg;
  SharedRadianceB[pixel] += radiance.b;
}

/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/psr_fog_query.slangh"
#include "rtx/algorithm/volume_nrc_inference.slangh"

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
  const SphericalHarmonic incident = volumeNrcIncident(Weights, Encoding, cb.volumeArgs, query.position);
  const float3 radiance = (query.total * query.weight)
    * incident.evaluateHenyeyGreenstein(direction, cb.volumeArgs.volumetricFogAnisotropy);
  SharedRadianceRG[pixel] += radiance.rg;
  SharedRadianceB[pixel] += radiance.b;
}

// SPDX-License-Identifier: MIT
import "rtx/algorithm/volume_optical_sampling.slang";
#include "rtx/utility/shader_types.slangh"
#include "rtx/utility/volume_integral.h"
#include "rtx/utility/packing.slangh"

struct WaterCase
{
  float4 medium;
  float4 scattering;
  float4 incident;
  float4 throughput;
};

StructuredBuffer<WaterCase> Cases;
RWStructuredBuffer<float4> Results;

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint index : SV_DispatchThreadID)
{
  uint count, stride;
  Cases.GetDimensions(count, stride);
  if (index >= count) return;
  const WaterCase test = Cases[index];
  const float3 extinction = test.medium.xyz;
  const float length = test.medium.w;
  const float3 transmission = volumeTransmittance(extinction, length);
  const OpticalIntegral control = integrateWaterScattering(extinction, test.scattering.xyz, length, transmission);
  const OpticalSample sample = sampleWaterScattering(extinction, test.scattering.xyz, length, test.scattering.w);
  const float3 weight = test.throughput.xyz * sample.weight;
  const float key = max(weight.x, max(weight.y, weight.z));
  const float3 decoded = key > 0.0f ? unpackOpticalWeight(packOpticalWeight(weight, key)) : float3(0);
  const uint packed = colorToRGB9E5(test.incident.xyz);
  const float3 proxy = rgb9e5ToColor(packed);
  const float3 controlRadiance = test.throughput.xyz * control.weight * proxy;
  Results[6 * index] = float4(control.weight, sample.distance);
  Results[6 * index + 1] = float4(control.distance, 0);
  Results[6 * index + 2] = float4(controlRadiance + key * decoded * (test.incident.xyz - proxy), 0);
  Results[6 * index + 3] = float4(weight * test.incident.xyz, 0);
  Results[6 * index + 4] = float4(decoded, key);
  Results[6 * index + 5] = float4(proxy, asfloat(packed));
}

// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/atmosphere.slang";
import "rtx/algorithm/fog_medium.slang";
import "rtx/pass/volume_parameters.slang";
#include "rtx/utility/shader_types.slangh"
#include "rtx/utility/packing.slangh"

struct LayeredFog : IAtmosphereFog
{
  static bool interval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 range)
  {
    range = float2(0, 30);
    return true;
  }

  static FogMedium sampleMedium(VolumeArgs args, float3 from, float3 to, float distance)
  {
    const float t = 0.5f * (from.x + to.x);
    if (t < 6.0f) return { float3(0.19f, 0.04f, 0.012f), float3(0.13f, 0.035f, 0.008f) };
    if (t < 16.0f) return { float3(0.021f, 0.11f, 0.048f), float3(0.018f, 0.06f, 0.035f) };
    return { float3(0.065f, 0.018f, 0.12f), float3(0.04f, 0.013f, 0.096f) };
  }

  static float3 transmittance(VolumeArgs args, float3 origin, float3 direction, float distance) { return 1; }
};

struct SlabRadiance : IAtmosphereFogRadiance
{
  float2 bounds;
  __init(float2 bounds) { this.bounds = bounds; }
  float2 support(VolumeArgs args, float3 origin, float3 direction) { return bounds; }
  float3 ambient(VolumeArgs args) { return 0; }
  float3 incident(VolumeArgs args, float3 position, float3 direction, uint hint) { return 0; }
  float3 incident(VolumeArgs args, float3 position, float3 direction, uint hint, out float remaining)
  {
    remaining = 1;
    return 0;
  }
};

struct TestRay
{
  float4 interval; // cache entry, exit, receiver, quantile
  float4 clouds;   // two cloud transmissions at 6 and 16
};
StructuredBuffer<TestRay> Cases;
RWStructuredBuffer<float4> Results;
Texture2D<float4> AirTable;
SamplerState AirSampler;

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint index : SV_DispatchThreadID)
{
  uint count, stride;
  Cases.GetDimensions(count, stride);
  if (index >= count) return;
  const TestRay test = Cases[index];
  VolumeArgs volume = {};
  AtmosphereRay ray = {};
  ray.direction = float3(1, 0, 0);
  ray.fogInterval = float2(0, 30);
  const AirTables tables = { AirTable, AirTable, AirSampler, float3(0) };
  var haze = IntegratedAtmosphereHaze<LayeredFog, SlabRadiance, UnobstructedAir, true, false, true>(
    SlabRadiance(test.interval.xy), volume, ray, test.interval.z, tables, float3(0.2f, 0.4f, 0.7f));
  FogScatterEstimate estimate = FogScatterEstimate(test.interval.w);
  AtmosphereSegment transfer = emptyAtmosphereSegment();
  float2 guide = 0;
  float previous = 0;
  [unroll]
  for (uint i = 0; i < 3; ++i)
  {
    const float boundary = i == 0 ? 6.0f : (i == 1 ? 16.0f : test.interval.z);
    const float end = min(boundary, test.interval.z);
    if (end > previous)
    {
      const float cloud = i < 2 && end < test.interval.z ? test.clouds[i] : 1.0f;
      const AtmosphereSegment part = haze.range(volume, ray, previous, end, tables,
        transfer.transmittance, cloud, estimate, guide);
      transfer = composeAtmosphereSegments(transfer, part);
      transfer.transmittance *= cloud;
    }
    previous = end;
  }
  const FogScatterSample sample = estimate.sample();
  const float3 depths = estimate.localCentroid();
  const float3 incident = float3(0.8f, 0.46f, 1.25f) + depths * float3(0.013f, 0.025f, 0.009f);
  const uint packed = colorToRGB9E5(incident);
  const bool inSlab = haze.inLocalFog(sample.distance);
  const uint subtract = inSlab ? packed : 0;
  Results[5 * index] = float4(estimate.localMass, sample.distance);
  Results[5 * index + 1] = float4(depths, float(inSlab));
  Results[5 * index + 2] = float4(sample.weight, 0);
  Results[5 * index + 3] = float4(estimate.localMass * rgb9e5ToColor(packed) - sample.weight * rgb9e5ToColor(subtract), 0);
  Results[5 * index + 4] = float4(transfer.radiance, asfloat(packed));
}

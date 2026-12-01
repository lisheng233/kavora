// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module cloud_view_transport;

import "rtx/algorithm/clouds.slang";
import "rtx/algorithm/cloud_lighting_cache.slang";
import "rtx/pass/cloud_parameters.slang";

#include "rtx/utility/cloud_noise.slangh"

public float2 composeCloudMoments(float2 first, float2 second)
{
  return first + (1.0f - first.y) * second;
}

public float3 composeCloudMoments(float3 first, float3 second)
{
  return first + (1.0f - first.y) * second;
}

// The exact first extinction moment of a constant quadrature cell. Absolute ray
// distances let prefix checkpoints split cells without changing the guide.
public float2 cloudCellMoments(float extinction, float begin, float length, float maxDistance)
{
  const float opticalDepth = extinction * length;
  if (opticalDepth <= 0.0f)
  {
    return 0;
  }
  float opacity;
  float localMoment;
  if (opticalDepth < 0.1f)
  {
    opacity = opticalDepth * (1.0f - opticalDepth * (0.5f - opticalDepth * (1.0f / 6.0f - opticalDepth / 24.0f)));
    localMoment = length * opticalDepth
      * (0.5f - opticalDepth * (1.0f / 3.0f - opticalDepth * (1.0f / 8.0f - opticalDepth / 30.0f)));
  }
  else
  {
    const float transmittance = exp(-opticalDepth);
    opacity = 1.0f - transmittance;
    localMoment = opacity / extinction - length * transmittance;
  }
  return float2((begin * opacity + localMoment) / max(maxDistance, 1e-6f), opacity);
}

// The sign selects the source evaluation for the retained near or far sample.
float4 selectCloudSource(float4 reservoir, float3 position, float weight, float u, bool column)
{
  const float total = abs(reservoir.w) + weight;
  if (u * total < weight)
  {
    return float4(position, column ? -total : total);
  }
  return float4(reservoir.xyz, reservoir.w < 0.0f ? -total : total);
}

public struct CloudViewTransfer<let CanSampleScattering : bool> : ICloudViewIntegral
{
  public float transmission;
  public float2 moments;

  float3 radiance;
  uint layer;
  float3 ambient;
  CloudLightingCache lighting;
  CloudRayPhase phase;
  Sampler2DArray<float4> weather;
  Sampler3D<float4> base;
  Sampler3D<float4> detail;

  uint seed;
  uint sampleIndex;
  float scramble;
  bool sampleScattering;
  float4 source0;
  float4 source1;
  float4 source2;
  float4 source3;

  public __init(uint layer, float3 ambient, CloudLightingCache lighting,
    CloudRayPhase phase, Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail,
    uint seed, float scramble, bool sampleScattering)
  {
    this.layer = layer;
    this.ambient = ambient;
    this.lighting = lighting;
    this.phase = phase;
    this.weather = weather;
    this.base = base;
    this.detail = detail;
    this.radiance = 0;
    this.transmission = 1;
    this.moments = 0;
    this.seed = seed;
    this.sampleIndex = 0;
    this.scramble = scramble;
    this.sampleScattering = sampleScattering;
    this.source0 = 0;
    this.source1 = 0;
    this.source2 = 0;
    this.source3 = 0;
  }

  float3 incident(CloudArgs args, float3 position, bool column)
  {
    return cloudIncidentRadiance(args, position, layer, ambient, weather, base, detail, lighting, phase, column);
  }

  public float3 scatteredRadiance(CloudArgs args)
  {
    if (!CanSampleScattering || !sampleScattering)
    {
      return radiance;
    }
    float3 result = 0;
    [loop]
    for (uint i = 0; i < 4; ++i)
    {
      const float4 source = i == 0 ? source0 : i == 1 ? source1 : i == 2 ? source2 : source3;
      if (source.w != 0.0f)
      {
        result += abs(source.w) * incident(args, source.xyz, source.w < 0.0f);
      }
    }
    return args.albedo * result;
  }

  [mutating] public void add<let Column : bool>(CloudArgs args, float3 position, float sigma, float begin, float end)
  {
    const float span = end - begin;
    const float stepTransmission = exp(-sigma * span);
    const float2 cell = cloudCellMoments(sigma, begin, span, cloudMaxViewDistance(args));
    const float weight = transmission * cell.y;
    if (CanSampleScattering && sampleScattering)
    {
      // Near and far grids share the same four strata. Thin intervals retain
      // a sample at their full integrated weight even if they never fill a stratum.
      const float u = frac(scramble + cloudNoiseUnit(cloudNoiseHash(uint3(sampleIndex++, 0, 0), seed)));
      switch (min(uint(4.0f * moments.y), 3u))
      {
        case 0: source0 = selectCloudSource(source0, position, weight, u, Column); break;
        case 1: source1 = selectCloudSource(source1, position, weight, u, Column); break;
        case 2: source2 = selectCloudSource(source2, position, weight, u, Column); break;
        default: source3 = selectCloudSource(source3, position, weight, u, Column); break;
      }
    }
    else
    {
      radiance += transmission * (args.albedo * cell.y) * incident(args, position, Column);
    }
    transmission *= stepTransmission;
    moments = composeCloudMoments(moments, cell);
  }

  public bool opaque()
  {
    return transmission < kOpaqueCloudTransmittance;
  }
}

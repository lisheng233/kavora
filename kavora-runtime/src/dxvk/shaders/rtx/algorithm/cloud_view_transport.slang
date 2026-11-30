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

public struct CloudViewTransfer<let SampleScattering : bool> : ICloudViewIntegral
{
  public float3 radiance;
  public float transmission;
  public float2 moments;

  uint layer;
  float3 ambient;
  CloudLightingCache lighting;
  CloudRayPhase phase;
  Sampler2DArray<float4> weather;
  Sampler3D<float4> base;
  Sampler3D<float4> detail;

  uint seed;
  uint sampleIndex;
  uint stratum;
  float scramble;
  float scatteringWeight;
  float3 scatteringPosition;

  public __init(uint layer, float3 ambient, CloudLightingCache lighting,
    CloudRayPhase phase, Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail,
    uint seed, float scramble)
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
    this.stratum = 0;
    this.scramble = scramble;
    this.scatteringWeight = 0;
    this.scatteringPosition = 0;
  }

  float3 incident<let Column : bool>(CloudArgs args, float3 position)
  {
    return cloudIncidentRadiance<Column>(args, position, layer, ambient, weather, base, detail, lighting, phase);
  }

  [mutating] public void finishGrid<let Column : bool>(CloudArgs args)
  {
    if (SampleScattering && scatteringWeight > 0.0f)
    {
      radiance += (args.albedo * scatteringWeight) * incident<Column>(args, scatteringPosition);
      scatteringWeight = 0;
    }
  }

  [mutating] public void add<let Column : bool>(CloudArgs args, float3 position, float sigma, float begin, float end)
  {
    const float span = end - begin;
    const float stepTransmission = exp(-sigma * span);
    const float2 cell = cloudCellMoments(sigma, begin, span, cloudMaxViewDistance(args));
    const float weight = transmission * cell.y;
    if (SampleScattering)
    {
      const uint nextStratum = min(uint(4.0f * moments.y), 3u);
      if (nextStratum != stratum)
      {
        finishGrid<Column>(args);
        stratum = nextStratum;
      }
      // One weighted sample per occupied opacity stratum. Its full weight
      // preserves the expected radiance even when a thin cloud fills only part of a stratum.
      scatteringWeight += weight;
      const float u = frac(scramble + cloudNoiseUnit(cloudNoiseHash(uint3(sampleIndex++, 0, 0), seed)));
      if (u * scatteringWeight < weight)
      {
        scatteringPosition = position;
      }
    }
    else
    {
      radiance += transmission * (args.albedo * cell.y) * incident<Column>(args, position);
    }
    transmission *= stepTransmission;
    moments = composeCloudMoments(moments, cell);
  }

  public bool opaque()
  {
    return transmission < kOpaqueCloudTransmittance;
  }
}

// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module cloud_view_transport;

import "rtx/algorithm/clouds.slang";
import "rtx/algorithm/cloud_lighting_cache.slang";
import "rtx/pass/cloud_parameters.slang";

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

public struct CloudSourceSample
{
  public float distance;
  public float mass;
  // The sign selects the detailed or far-field incident-radiance evaluation.
  public float signedWeight;
};

public void selectCloudSource(inout CloudSourceSample sample, inout float u, float distance,
  float opticalWeight, float proposal, bool column)
{
  if (proposal <= 0.0f)
  {
    return;
  }
  const float previous = sample.mass;
  sample.mass += proposal;
  const float threshold = u * sample.mass;
  // Remap the part of [0,1) that led to this choice. The next step still
  // sees a uniform variate conditional on the retained sample.
  if (threshold < proposal || previous == 0.0f)
  {
    u = min(threshold / proposal, 0.99999994f);
    sample.distance = distance;
    sample.signedWeight = (column ? -opticalWeight : opticalWeight) / proposal;
  }
  else
  {
    u = min((threshold - proposal) / previous, 0.99999994f);
  }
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

  float4 quantile;
  bool sampleScattering;
  float2 interval;
  float beamFraction;
  CloudSourceSample source0, source1, source2, source3;

  public __init(CloudArgs args, uint layer, float2 range, float3 ambient, CloudLightingCache lighting,
    CloudRayPhase phase, Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail,
    float scatteringQuantile, bool sampleScattering)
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
    this.quantile = frac(scatteringQuantile + float4(0.0f, 0.6180339887f, 0.2360679775f, 0.8541019662f));
    this.sampleScattering = sampleScattering;
    this.interval = float2(range.x, rcp(range.y - range.x));
    this.beamFraction = 0;
    if (CanSampleScattering && sampleScattering)
    {
      // Relative to an isotropic source, only the forward excess benefits
      // from the collinear beam proposal. The mixing weight changes PDFs only.
      [unroll]
      for (uint light = 0; light < 2; ++light)
      {
        const float relative = 12.56637061f * phase.phase[light][layer];
        const float alignment = saturate(dot(phase.viewDirection, args.lights[light].directionToLight));
        this.beamFraction = max(this.beamFraction, alignment * (1.0f - rcp(max(1.0f, relative))));
      }
    }
    this.source0 = {};
    this.source1 = {};
    this.source2 = {};
    this.source3 = {};
  }

  float3 incident(CloudArgs args, float3 position, bool column)
  {
    return cloudIncidentRadiance(args, position, layer, ambient, weather, base, detail, lighting, phase, column);
  }

  public float3 scatteredRadiance(CloudArgs args, float3 origin, float3 direction)
  {
    if (!CanSampleScattering || !sampleScattering)
    {
      return radiance;
    }
    float3 result = 0;
    [loop]
    for (uint i = 0; i < 4; ++i)
    {
      const CloudSourceSample source = i == 0 ? source0 : i == 1 ? source1 : i == 2 ? source2 : source3;
      if (source.mass > 0.0f)
      {
        const float3 position = origin + direction * source.distance;
        result += (source.mass * abs(source.signedWeight)) * incident(args, position, source.signedWeight < 0.0f);
      }
    }
    return args.albedo * result;
  }

  [mutating] public void add<let Column : bool>(CloudArgs args, float3 origin, float3 direction, float distance,
    float sigma, float2 cellInterval)
  {
    const float span = cellInterval.y - cellInterval.x;
    const float stepTransmission = exp(-sigma * span);
    const float2 cell = cloudCellMoments(sigma, cellInterval.x, span, cloudMaxViewDistance(args));
    const float weight = transmission * cell.y;
    if (CanSampleScattering && sampleScattering)
    {
      // For collinear camera and sunlight T_camera(s)*T_sun(s) is constant:
      // each unit of optical depth then contributes equally to single scattering.
      // Retain the collision-weight proposal for diffuse light. Both proposals
      // use the original camera integral weight when evaluating the selected cell.
      const float proposal = lerp(weight, sigma * span, beamFraction);
      const float distanceFraction = saturate((cellInterval.x - interval.x) * interval.y);
      const float stratum = lerp(moments.y, distanceFraction, beamFraction);
      switch (min(uint(4.0f * stratum), 3u))
      {
        case 0: selectCloudSource(source0, quantile.x, distance, weight, proposal, Column); break;
        case 1: selectCloudSource(source1, quantile.y, distance, weight, proposal, Column); break;
        case 2: selectCloudSource(source2, quantile.z, distance, weight, proposal, Column); break;
        default: selectCloudSource(source3, quantile.w, distance, weight, proposal, Column); break;
      }
    }
    else
    {
      radiance += transmission * (args.albedo * cell.y) * incident(args, origin + direction * distance, Column);
    }
    transmission *= stepTransmission;
    moments = composeCloudMoments(moments, cell);
  }

  public bool opaque()
  {
    return transmission < kOpaqueCloudTransmittance;
  }
}

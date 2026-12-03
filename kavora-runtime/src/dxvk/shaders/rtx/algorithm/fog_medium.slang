/* SPDX-License-Identifier: MIT */
module fog_medium;

import "rtx/pass/volume_parameters.slang";
import "rtx/utility/value_noise_sampling.slang";
import "rtx/algorithm/air_medium.slang";

#include "rtx/utility/height_fog.h"
#include "rtx/utility/shader_types.slangh"

public struct FogMedium {
  public float3 extinction;
  public float3 scattering;
};

// Angular transport of an extended sky through homogeneous fog, projected
// onto the same two SH bands as the light cache. The HG scattering operator
// has eigenvalues 1 and g. Absorption damps both bands, while scattering
// redistributes directional radiance without removing its angular mean.
public void fogSkyBandTransmittance(FogMedium opticalDepth, float g, out float3 mean, out float3 directional)
{
  mean = exp(-max(0.0f, opticalDepth.extinction - opticalDepth.scattering));
  directional = exp(-max(0.0f, opticalDepth.extinction - g * opticalDepth.scattering));
}

public float heightFogBetween(VolumeArgs args, float3 fromWorld, float3 toWorld)
{
  return heightFogSegmentDensity(dot(fromWorld, args.sceneUpDirection), dot(toWorld, args.sceneUpDirection),
    args.heightFogBaseHeight, args.heightFogFalloff, uint16BitsToF32(args.heightFogLowerFalloff));
}

// Expand the sphere equation about its top to retain small altitude differences.
[ForceInline]
public void weatherSphereEquation(VolumeArgs args, float3 fromTop, float3 direction, out float b, out float c)
{
  b = dot(fromTop, direction) + args.weatherSphereRadius * dot(args.sceneUpDirection, direction);
  c = fma(2.0f * args.weatherSphereRadius, dot(args.sceneUpDirection, fromTop), dot(fromTop, fromTop));
}

// The direction is unit length. A tangent has no optical length.
public float2 weatherSphereRoots(float b, float c)
{
  const float discriminant = fma(b, b, -c);
  if (discriminant <= 0.0f)
  {
    return 0;
  }
  const float root = sqrt(discriminant);
  const float q = -b - (b >= 0.0f ? root : -root);
  const float other = c / q;
  return float2(min(q, other), max(q, other));
}

public bool fogInterval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 interval)
{
  interval = float2(0, min(distance, args.maxAttenuationDistanceForNoAtmosphere));
  if (!args.enable) return false;
  if (args.enableAtmosphere)
  {
    if (args.weatherSphereRadius <= 0.0f) return false;
    float b;
    float c;
    weatherSphereEquation(args, origin - args.weatherSphereTop, direction, b, c);
    const float2 roots = weatherSphereRoots(b, c);
    interval = float2(max(0.0f, roots.x), min(distance, roots.y));
    if (interval.y <= interval.x) return false;
    if (args.air.enable)
    {
      const float2 air = airInterval(args.air, origin, direction);
      interval = float2(max(interval.x, air.x), min(interval.y, air.y));
    }
  }
  return interval.y > interval.x;
}

// Deterministic sun/moon beam for the camera's direct-light control variate.
// The exact connection resolves geometry and uses the full density budget.
public float3 fogLightControlTransmission(VolumeArgs args, Sampler3D<float4> noise,
  float3 origin, float3 direction)
{
  float2 range;
  if (!fogInterval(args, origin, direction, 3.402823466e+38f, range))
  {
    return 1;
  }
  const float span = range.y - range.x;
  const float3 start = origin + range.x * direction;
  const float3 end = start + span * direction;
  const float density = heightFogBetween(args, start, end);
  const float mist = groundMistSegmentDensity(args, noise, start, end, span, 2u);
  return exp(-(args.attenuationCoefficient * density + args.groundMistExtinction * mist) * span);
}

// The budget changes only quadrature accuracy, not the sampled medium.
public float groundMistSegmentDensity(VolumeArgs args, Sampler3D<float4> noise,
  float3 fromWorld, float3 toWorld, float distance, uint sampleBudget)
{
  if (args.groundMistExtinction <= 0)
  {
    return 0;
  }
  const float fromHeight = dot(fromWorld, args.sceneUpDirection);
  const float toHeight = dot(toWorld, args.sceneUpDirection);
  const float density = heightFogSegmentDensity(fromHeight, toHeight,
    args.groundMistBaseHeight, args.groundMistFalloff);
  if (density <= 0.0f)
  {
    return 0;
  }
  const float3 displacement = toWorld - fromWorld;
  const float3 horizontal = displacement - args.sceneUpDirection * dot(displacement, args.sceneUpDirection);
  const uint steps = all(horizontal == 0) ? 1u
    : uint(clamp(ceil(distance / (args.groundMistRegionSize * 0.125f)), 1.0f, float(clamp(sampleBudget, 1u, 16u))));
  float sum = 0;
  for (uint i = 0; i < steps; i++)
  {
    const float t = heightFogSegmentSample(fromHeight, toHeight,
      args.groundMistBaseHeight, args.groundMistFalloff, (float(i) + 0.5f) / float(steps));
    float3 p = lerp(fromWorld, toWorld, t) / args.groundMistRegionSize;
    p -= args.sceneUpDirection * dot(p, args.sceneUpDirection);
    const float4 phase = args.groundMistNoisePhase;
    float broad = sampleLinearValueNoise(noise, p + float3(phase.x, 0, phase.y) + float3(11.3f, 7.1f, 23.9f)).x * 0.5f + 0.5f;
    float detail = sampleLinearValueNoise(noise, p * kGroundMistDetailFrequency + float3(phase.z, 0, phase.w) + 31.7f).y * 0.5f + 0.5f;
    float patch = smoothstep(0.3f, 0.65f, broad * 0.7f + detail * 0.3f);
    sum += patch;
  }
  return density * (sum / float(steps));
}

public float groundMistSegmentDensity(VolumeArgs args, Sampler3D<float4> noise,
  float3 fromWorld, float3 toWorld, float distance)
{
  return groundMistSegmentDensity(args, noise, fromWorld, toWorld, distance, 16u);
}

public FogMedium fogSegmentMedium(VolumeArgs args, Sampler3D<float4> noise, float3 fromWorld, float3 toWorld, float distance, float baseDensity)
{
  float mistExtinction = args.groundMistExtinction * groundMistSegmentDensity(args, noise, fromWorld, toWorld, distance);
  FogMedium medium;
  medium.extinction = args.attenuationCoefficient * baseDensity + mistExtinction;
  medium.scattering = args.scatteringCoefficient * baseDensity + mistExtinction * 0.98f;
  return medium;
}

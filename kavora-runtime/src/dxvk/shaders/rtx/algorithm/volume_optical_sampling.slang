// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module volume_optical_sampling;

#include "rtx/utility/volume_integral.h"

public struct OpticalSample
{
  public float distance;
  public float3 weight;
};

// Sample a truncated exponential in the least extinguished channel. Its PDF
// has support over the full segment and bounds the RGB importance weights.
public OpticalSample sampleOpticalInterval(float3 extinction, float length, float u)
{
  OpticalSample result;
  const float rate = min(extinction.x, min(extinction.y, extinction.z));
  const float depth = rate * length;
  if (depth < 0.01f)
  {
    result.distance = u * length;
    result.weight = length * exp(-extinction * result.distance);
    return result;
  }
  const float mass = 1.0f - exp(-depth);
  const float remaining = max(1.0f - u * mass, 1e-7f);
  result.distance = min(-log(remaining) / rate, length);
  result.weight = (mass / rate) * exp(-(extinction - rate) * result.distance);
  return result;
}

public float nextOpticalRandom(inout uint state)
{
  state = state * 747796405u + 2891336453u;
  const uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
  return float(((word >> 22u) ^ word) >> 9u) * 0x1.0p-23f;
}

// Independent replacement streams for the optical branches feeding one fog
// reservoir. The PCG permutation above scrambles each successive candidate.
public uint opticalPathSelectionSeed(uint pixelIndex, uint frame, uint bounce, bool transmission)
{
  const uint step = 2u * bounce + uint(transmission);
  return pixelIndex ^ (frame * 0x85ebca6bu) ^ (step * 0x9e3779b9u) ^ 0xa82d34a0u;
}

// Channels with zero scattering do not constrain the proposal. The weight
// already includes sigma_s, so callers can resolve its incident light later.
public OpticalSample sampleWaterScattering(float3 extinction, float3 scattering, float length, float u)
{
  if (length <= 0 || !any(scattering > 0)) return {};
  OpticalSample sample = sampleOpticalInterval(select(scattering > 0, extinction, 0x1.fffffep127f), length, u);
  sample.weight *= scattering;
  return sample;
}

public struct OpticalIntegral
{
  public float3 weight;
  public float3 distance;
};

// One constant incident radiance per channel integrates against the whole Beer segment.
public OpticalIntegral integrateWaterScattering(float3 extinction, float3 scattering, float length, float3 transmission)
{
  OpticalIntegral integral;
  [unroll]
  for (uint c = 0; c < 3; ++c)
  {
    if (transmission[c] == 0.0f)
    {
      // A ray miss has infinite optical depth even when its length times extinction overflows.
      integral.weight[c] = scattering[c] / extinction[c];
      integral.distance[c] = 1.0f / extinction[c];
    }
    else
    {
      integral.weight[c] = scattering[c] * volumeSourceIntegral(extinction[c], length, transmission[c]);
      integral.distance[c] = length * volumeSourceCentroid(extinction[c] * length, transmission[c]);
    }
  }
  return integral;
}

// The maximum channel is exactly one after normalization. Its index fits in the
// unused sign bits of the other two channels, preserving both float mantissas.
public uint2 packOpticalWeight(float3 weight, float maximum)
{
  const bool red = weight.x == maximum;
  const bool green = !red && weight.y == maximum;
  const float2 others = red ? weight.yz : green ? weight.xz : weight.xy;
  const uint2 axis = uint2(green, !red && !green) << 31;
  return (asuint(others / maximum) & 0x7fffffffu) | axis;
}

public float3 unpackOpticalWeight(uint2 packed)
{
  const float2 others = asfloat(packed & 0x7fffffffu);
  if ((packed.x & 0x80000000u) != 0) return float3(others.x, 1.0f, others.y);
  if ((packed.y & 0x80000000u) != 0) return float3(others, 1.0f);
  return float3(1.0f, others);
}

/* SPDX-License-Identifier: MIT */
module fog_shadow;

#include "rtx/utility/volume_integral.h"

// Prefixes are measured from the same end of the viewing segment, including
// when a cloud shadow cuts through a geometric shadow in the same segment.
public interface IBeamKernel { float3 prefix(float distance); }

public struct BeerBeam : IBeamKernel
{
  public float length;
  public float3 extinction;
  public float3 integral;

  public __init(float length, float3 extinction, float3 integral)
  {
    this.length = length;
    this.extinction = extinction;
    this.integral = integral;
  }

  public float3 prefix(float distance)
  {
    if (distance <= 0.0f) return 0;
    if (distance >= length) return integral;
    return volumeSourceIntegral(extinction, distance, exp(-extinction * distance));
  }
};

// z increases toward the light. Below the first material boundary, or in the
// common shadow of all four taps, use the actual scene. Even an opening
// narrower than a shadow texel can then illuminate otherwise dark fog.
public struct FogShadowFootprint
{
  public float4 crossings;
  public float4 weights;
  public float2 queryRange;
  public bool rising;

  public static FogShadowFootprint fromDepths(float4 opaque, float4 material, float4 weights,
    float z, float dz, float length)
  {
    const float far = 0x1.fffffep127f;
    const float4 blockers = select(weights > 0, opaque, far);
    const float4 boundaries = select(weights > 0, material, -far);
    const float unknown = max(min(min(blockers.x, blockers.y), min(blockers.z, blockers.w)),
      max(max(boundaries.x, boundaries.y), max(boundaries.z, boundaries.w)));
    FogShadowFootprint result;
    result.weights = weights;
    result.rising = dz >= 0.0f;
    // t is in world units. Clip depth to the segment before division so an
    // empty column or an almost perpendicular light cannot overflow.
    float threshold;
    const float zEnd = z + dz;
    if (zEnd == z)
    {
      result.crossings = select(z >= max(opaque, unknown), 0.0f, length);
      result.rising = true;
      threshold = z >= unknown ? 0.0f : length;
    }
    else
    {
      const float low = min(z, zEnd);
      const float high = max(z, zEnd);
      result.crossings = saturate((clamp(max(opaque, unknown), low, high) - z) / (zEnd - z)) * length;
      threshold = saturate((clamp(unknown, low, high) - z) / (zEnd - z)) * length;
    }
    result.queryRange = result.rising ? float2(0, threshold) : float2(threshold, length);
    return result;
  }

  public static FogShadowFootprint clear()
  {
    FogShadowFootprint result = {};
    result.rising = true;
    result.weights.x = 1;
    return result;
  }

  public static FogShadowFootprint unresolved(float length)
  {
    FogShadowFootprint result = {};
    result.queryRange = float2(0, length);
    return result;
  }
};

public struct ProjectedFogBeam : IBeamKernel
{
  public BeerBeam beer;
  public FogShadowFootprint shadow;

  public __init(BeerBeam beer, FogShadowFootprint shadow)
  {
    this.beer = beer;
    this.shadow = shadow;
  }

  public float3 prefix(float distance)
  {
    if (distance <= 0.0f) return 0;
    const float d = min(distance, beer.length);
    const float3 full = beer.prefix(d);
    float clear = 0.0f;
    float3 partial = 0;
    [unroll]
    for (uint i = 0; i < 4; ++i)
    {
      const float split = shadow.crossings[i];
      if (split <= 0.0f || split >= d)
      {
        if (shadow.rising == (split <= 0.0f)) clear += shadow.weights[i];
      }
      else
      {
        const float3 before = beer.prefix(split);
        partial += shadow.weights[i] * (shadow.rising ? full - before : before);
      }
    }
    return partial + clear * full;
  }
};

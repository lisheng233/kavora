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

public static const uint kFogShadowRefinements = 8;

// The light-space depth is affine along the viewing ray and increases toward
// the light. Above the maximum of the entire footprint all its taps are lit.
// Below it the actual visibility may include cutouts or colored transmission.
public float2 fogShadowQueryRange(float maximumDepth, float zBegin, float zEnd, float begin, float end)
{
  if (maximumDepth <= min(zBegin, zEnd)) return float2(begin, begin);
  if (maximumDepth >= max(zBegin, zEnd)) return float2(begin, end);
  const float crossing = lerp(begin, end, (maximumDepth - zBegin) / (zEnd - zBegin));
  return zEnd > zBegin ? float2(begin, crossing) : float2(crossing, end);
}

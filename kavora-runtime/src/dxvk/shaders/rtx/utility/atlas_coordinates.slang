/* SPDX-License-Identifier: MIT */
module atlas_coordinates;

#include "rtx/utility/atlas_mip_bounds.h"

public struct AtlasSampleRegion
{
  float2 origin;
  float2 extent;
  float2 minimum;
  float2 maximum;
  bool enabled;

  public float2 wrap(float2 coordinates)
  {
    if (!enabled)
    {
      return coordinates;
    }
    const float2 wrapped = origin + frac((coordinates - origin) / extent) * extent;
    return clamp(wrapped, minimum, maximum);
  }
};

// Bounds have zero extent when a surface does not opt into atlas wrapping.
[ForceInline]
public AtlasSampleRegion atlasSampleRegionCreate(float4 bounds, float2 textureSize, float mip = 0.f, bool nearest = false)
{
  AtlasSampleRegion region;
  region.origin = bounds.xy;
  region.extent = bounds.zw - bounds.xy;
  region.enabled = all(region.extent > 0.f) && all(isfinite(bounds));
  if (region.enabled)
  {
    region.minimum = float2(AtlasSampling::firstCenter(bounds.x, textureSize.x, mip, nearest),
      AtlasSampling::firstCenter(bounds.y, textureSize.y, mip, nearest));
    region.maximum = float2(AtlasSampling::lastCenter(bounds.z, textureSize.x, mip, nearest),
      AtlasSampling::lastCenter(bounds.w, textureSize.y, mip, nearest));
  }
  else
  {
    region.minimum = 0.f;
    region.maximum = 0.f;
  }
  return region;
}

[ForceInline]
public float2 wrapAtlasCoordinates(float2 coordinates, float4 bounds, float2 textureSize, float mip = 0.f,
  bool nearest = false)
{
  return atlasSampleRegionCreate(bounds, textureSize, mip, nearest).wrap(coordinates);
}

public struct AtlasOpticalFilter
{
  public uint count;
  public float width;
  float2 axis;
  float pairCenter;
  float pairOffset;

  public float2 offset(uint index)
  {
    const float center = (index & 1u) == 0 ? -pairCenter : pairCenter;
    const float subOffset = (index & 2u) == 0 ? -pairOffset : pairOffset;
    return axis * (center + subOffset);
  }
};

// UV gradients and the returned offsets are in base-level texels.
[ForceInline]
public AtlasOpticalFilter createAtlasOpticalFilter(float2 dxTexels, float2 dyTexels, float minimumWidth)
{
  AtlasOpticalFilter filter;
  filter.count = 1;
  filter.axis = 0.f;
  filter.pairCenter = 0.f;
  filter.pairOffset = 0.f;
  const bool validWidth = isfinite(minimumWidth) && minimumWidth >= 0.f;
  filter.width = validWidth ? minimumWidth : 1.f;
  if (!validWidth || !all(isfinite(dxTexels)) || !all(isfinite(dyTexels)))
  {
    return filter;
  }

  const float2 gradientMax = max(abs(dxTexels), abs(dyTexels));
  const float scale = max(gradientMax.x, gradientMax.y);
  if (scale <= 0.5f * minimumWidth)
  {
    return filter;
  }

  // Scale before forming J*transpose(J) to keep the eigensystem in range.
  const float inputScale = max(scale, 1.17549435e-38f);
  const float2 dx = dxTexels / inputScale;
  const float2 dy = dyTexels / inputScale;
  const float a = dx.x * dx.x + dy.x * dy.x;
  const float b = dx.x * dx.y + dy.x * dy.y;
  const float c = dx.y * dx.y + dy.y * dy.y;
  const float2 delta = float2(a - c, 2.f * b);
  const float separation = length(delta);
  const float majorNormalized = sqrt(0.5f * (a + c + separation));
  const float major = majorNormalized * inputScale;
  if (!(major > minimumWidth) || !isfinite(major))
  {
    return filter;
  }

  // The product of the singular values is abs(det(J)). This keeps the
  // short axis accurate when the Jacobian is nearly rank one.
  const float minor = (abs(dx.x * dy.y - dx.y * dy.x) / majorNormalized) * inputScale;
  filter.width = max(max(minor, 0.25f * major), minimumWidth);
  if (major <= filter.width)
  {
    return filter;
  }

  const float2 axis = a >= c ? float2(separation + delta.x, delta.y) : float2(delta.y, separation - delta.x);
  const float axisLengthSquared = dot(axis, axis);
  if (axisLengthSquared <= 1.e-20f)
  {
    return filter;
  }
  filter.axis = axis * rsqrt(axisLengthSquared);

  if (0.5f * major <= filter.width)
  {
    filter.count = 2;
    filter.pairCenter = 0.5f * (major - filter.width);
  }
  else
  {
    // At 2:1 each pair starts at the old sample's center. At 4:1 all
    // four sub-footprints are equally spaced and fill the major axis.
    filter.count = 4;
    filter.pairCenter = 0.25f * major;
    filter.pairOffset = 0.5f * (0.5f * major - filter.width);
  }
  return filter;
}

[ForceInline]
public float2 packAtlasBounds(float4 bounds)
{
  const uint lo = f32tof16(bounds.x) | (f32tof16(bounds.y) << 16);
  const uint hi = f32tof16(bounds.z) | (f32tof16(bounds.w) << 16);
  return asfloat(uint2(lo, hi));
}

[ForceInline]
public float4 unpackAtlasBounds(float2 packed)
{
  const uint2 bits = asuint(packed);
  return float4(f16tof32(bits.x & 0xffff), f16tof32(bits.x >> 16),
    f16tof32(bits.y & 0xffff), f16tof32(bits.y >> 16));
}

// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module gbuffer_water_optical_cell;

public struct WaterNormalPatch
{
  public float3 n00, n10, n01, n11;

  [ForceInline]
  public float3 sample(float2 f)
  {
    return lerp(lerp(n00, n10, f.x), lerp(n01, n11, f.x), f.y);
  }
};

[ForceInline]
public float4 waterCellWeights(float2 f)
{
  return float4((1.0f - f.x) * (1.0f - f.y), f.x * (1.0f - f.y), (1.0f - f.x) * f.y, f.x * f.y);
}

// The same visible receiver may occupy only a fraction of the reconstruction filter
// at a foliage edge. Compare optical ownership on that receiver's covered portion.
[ForceInline]
public bool waterReceiverOwnsFootprint(float2 f, bool4 visible, bool4 dominant)
{
  const float4 covered = waterCellWeights(f) * float4(visible);
  return dot(covered, float4(dominant)) > 0.5f * dot(covered, float4(1.0f));
}

[ForceInline]
public bool waterCloudDepthInFootprint(bool4 covered, float4 depths, float target, float tolerance)
{
  return any(covered & (depths <= target + tolerance)) && any(covered & (depths >= target - tolerance));
}

public struct WaterCellRoots
{
  public float2 first, second;
  public uint count;

  [mutating]
  public void orderFrom(float2 projected)
  {
    if (count == 2)
    {
      const float2 a = first - projected, b = second - projected;
      if (dot(b, b) < dot(a, a))
      {
        const float2 swap = first;
        first = second;
        second = swap;
      }
    }
  }
};

[ForceInline]
float cross2(float2 a, float2 b)
{
  return a.x * b.y - a.y * b.x;
}

[ForceInline]
void addRoot(inout WaterCellRoots roots, float u, float2 a, float2 b, float2 c, float2 d)
{
  if (u >= 0.0f && u < 1.0f)
  {
    const float2 slope = c + d * u;
    const float divisor = dot(slope, slope);
    if (divisor > 0.0f)
    {
      const float v = -dot(a + b * u, slope) / divisor;
      if (v >= 0.0f && v < 1.0f)
      {
        roots.second = roots.first;
        roots.first = float2(u, v);
        ++roots.count;
      }
    }
  }
}

// Solve a + b*u + c*v + d*u*v = 0 on the half-open interpolation cell.
// Singular continua carry no isolated correspondence and fall through to the caller.
[ForceInline]
public WaterCellRoots inverseWaterBilinear(float2 f00, float2 f10, float2 f01, float2 f11)
{
  WaterCellRoots roots = {};
  if (any(min(min(f00, f10), min(f01, f11)) > 0.0f) || any(max(max(f00, f10), max(f01, f11)) < 0.0f))
    return roots;

  const float2 b = f10 - f00, c = f01 - f00, d = f11 - f10 - c;
  const float a2 = cross2(b, d), a1 = cross2(f00, d) + cross2(b, c), a0 = cross2(f00, c);
  const float discriminant = a1 * a1 - 4.0f * a2 * a0;
  if (discriminant >= 0.0f)
  {
    // This form keeps the small root when the linear and square-root terms nearly cancel.
    const float s = -0.5f * (a1 + (a1 < 0.0f ? -1.0f : 1.0f) * sqrt(discriminant));
    if (a2 != 0.0f)
      addRoot(roots, s / a2, f00, b, c, d);
    if (s != 0.0f && (a2 == 0.0f || discriminant > 0.0f))
      addRoot(roots, a0 / s, f00, b, c, d);
  }
  return roots;
}

[ForceInline]
float2 opticalNormalResidual(float3 normal, float3 required, bool zUp)
{
  return zUp ? normal.z * required.xy - required.z * normal.xy
             : normal.y * required.xz - required.y * normal.xz;
}

// Snell and mirror reflection both require eta*incident - towardTarget to be
// parallel to the interface normal (eta = 1 for reflection). Its derivatives
// include the water-plane intersection and the finite receiver's direction.
[ForceInline]
public WaterCellRoots waterOpticalCellRoots(WaterNormalPatch patch, float2 f,
  float3 required, float3 dx, float3 dy, bool zUp)
{
  const float3 at00 = required - dx * f.x - dy * f.y;
  return inverseWaterBilinear(opticalNormalResidual(patch.n00, at00, zUp),
    opticalNormalResidual(patch.n10, at00 + dx, zUp),
    opticalNormalResidual(patch.n01, at00 + dy, zUp),
    opticalNormalResidual(patch.n11, at00 + dx + dy, zUp));
}

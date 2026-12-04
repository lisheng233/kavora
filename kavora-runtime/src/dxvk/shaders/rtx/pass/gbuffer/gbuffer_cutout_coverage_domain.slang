// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module gbuffer_cutout_coverage_domain;

// Camera jitter translates homogeneous clip XY. Reproject the jittered center ray
// into the unjittered pixel grid, where screen Y increases downward.
public bool opticalCutoutRayJitter(float4x4 projection, float4x4 jitteredProjection,
  float4x4 jitteredProjectionInverse, uint2 resolution, out float2 jitter)
{
  jitter = 0.0f;
  const float4 view = mul(jitteredProjectionInverse, float4(0.0f, 0.0f, 1.0f, 1.0f));
  const float w = dot(projection[3], view);
  if (any(resolution == 0) || !all(isfinite(view)) || !isfinite(w) || abs(w) < 1e-6f)
  {
    return false;
  }

  // Subtract the projection rows before multiplying to keep zero jitter exact
  // for off-center projections.
  const float2 clipOffset = float2(dot(projection[0] - jitteredProjection[0], view),
    dot(projection[1] - jitteredProjection[1], view));
  const float2 pixels = clipOffset * (float2(resolution) * float2(0.5f, -0.5f) / w);
  if (!all(isfinite(pixels)) || any(abs(pixels) > 0.5f + 1.0f / 1024.0f))
  {
    return false;
  }
  jitter = clamp(pixels, -0.5f, 0.5f);
  return true;
}

public float2 opticalCutoutPixelCenter(float2 hitUv, float2 dx, float2 dy, float2 jitter)
{
  return hitUv - jitter.x * dx - jitter.y * dy;
}

public float2 opticalCutoutTapOffset(uint tap, float2 jitter)
{
  const float2 stratum = (tap & 4u) != 0 ? float2(3.0f, 7.0f) : float2(1.0f, 5.0f);
  const float2 rotated = (tap & 1u) != 0 ? float2(-stratum.y, stratum.x) : stratum;
  const float2 offset = rotated * ((tap & 2u) != 0 ? -0.0625f : 0.0625f);
  // Rotate the strata within the same pixel so the phase average integrates one box.
  return frac(offset + jitter + 0.5f) - 0.5f;
}

// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module cloud_shadow;

import "rtx/pass/cloud_parameters.slang";
import "rtx/algorithm/clouds.slang";
import "rtx/utility/cloud_density.slang";
import "rtx/utility/orthonormal_basis.slang";
#include "rtx/pass/clouds/cloud_shadow.h"

// A zero slot identifies lights that require the actual ray integral.
public uint cloudShadowLight(CloudArgs args, float3 directionToLight)
{
  [unroll]
  for (uint index = 0; index < 2; ++index)
  {
    const float4 beam = args.shadowBeams[index];
    const float3 difference = directionToLight - beam.xyz;
    if (dot(difference, difference) <= 1e-12f && beam.w >= 0 && beam.w <= 0.02f)
    {
      return index + 1;
    }
  }
  return 0;
}

struct CloudShadowProjection
{
  float3 tangent;
  float3 bitangent;
  float width;

  __init(CloudArgs args, float3 lightDirection)
  {
    orthonormalBasis(lightDirection, tangent, bitangent);
    width = 8192.0f * args.meterToWorld;
  }

  float2 plane(float3 offset)
  {
    return float2(dot(offset, tangent), dot(offset, bitangent)) / width;
  }

  // The central half retains the linear texel pitch. The outer quarters
  // compact the remaining light plane continuously, including its derivative.
  float2 uv(float2 p)
  {
    const float2 outer = max(abs(p) - 0.25f, 0.0f);
    return 0.5f + sign(p) * (min(abs(p), 0.25f) + outer / (1.0f + 4.0f * outer));
  }

  float2 inversePitch(float2 p)
  {
    const float2 scale = rcp(1.0f + 4.0f * max(abs(p) - 0.25f, 0.0f));
    return scale * scale / width;
  }

  float3 offset(float2 texcoord, out float footprint)
  {
    const float2 q = texcoord - 0.5f;
    const float2 outer = max(abs(q) - 0.25f, 0.0f);
    const float2 stretch = rcp(1.0f - 4.0f * outer);
    const float2 p = sign(q) * (min(abs(q), 0.25f) + outer * stretch) * width;
    footprint = max(stretch.x * stretch.x, stretch.y * stretch.y) * (width / CLOUD_SHADOW_RESOLUTION);
    return tangent * p.x + bitangent * p.y;
  }
};

// A parallel beam cannot hit the cloud shell once its origin is outside
// the outer sphere and the beam points radially outwards. On the night side
// retain the entire inward-facing half-line for the actual light integral.
public float2 atmosphericCloudShadowRange(CloudArgs args, float3 origin, float3 direction, float3 toLight, float end)
{
  const bool high = cloudLayerEnabled(args, 1);
  if (!high && !cloudLayerEnabled(args, 0)) return 0;
  const float2 roots = cloudSphereRoots(args, origin, direction, cloudLayerTop(args, high ? 1 : 0));
  float2 range = float2(max(0.0f, roots.x), min(end, roots.y));
  const float b = dot(origin - args.groundReference, toLight) + args.planetRadius * dot(args.up, toLight);
  const float slope = dot(direction, toLight);
  const float bEnd = b + end * slope;
  if (min(b, bEnd) < 0)
  {
    float2 inward = float2(0, end);
    if (b >= 0) inward.x = -b / slope;
    else if (bEnd >= 0) inward.y = -b / slope;
    range = range.y > range.x ? float2(min(inward.x, range.x), max(inward.y, range.y)) : inward;
  }
  return range.y > range.x ? range : float2(0);
}

// Positive outside the sphere. Subtract the vertical radii before squaring.
float cloudShellMargin(CloudArgs args, float3 offset, float altitude)
{
  const float height = dot(offset, args.up);
  const float3 horizontal = offset - height * args.up;
  return height - altitude + dot(horizontal, horizontal) / (2.0f * args.planetRadius + height + altitude);
}

// Returns the share of the estimate that can use a complete parallel column.
public float cloudShadowCoordinates(CloudArgs args, float3 origin, float3 direction, float distance,
  uint slot, out float3 uvw)
{
  uvw = 0;
  if (slot == 0)
  {
    return 0;
  }

  const bool low = cloudLayerEnabled(args, 0);
  const bool high = cloudLayerEnabled(args, 1);
  if (!low && !high)
  {
    return 0;
  }
  const float3 offset = origin - args.groundReference;
  const float base = cloudLayerBase(args, low ? 0 : 1);
  const float top = cloudLayerTop(args, high ? 1 : 0);
  const float below = -cloudShellMargin(args, offset, base);
  if (below <= 0)
  {
    return 0;
  }
  const float3 axis = args.shadowBeams[slot - 1].xyz;
  const CloudShadowProjection projection = CloudShadowProjection(args, axis);
  const float2 p = projection.plane(offset);
  const float2 border = 0.5f - abs(p);
  const float texelsToEdge = min(border.x, border.y) * CLOUD_SHADOW_RESOLUTION;
  if (texelsToEdge <= 0.5f)
  {
    return 0;
  }
  const float end = min(distance, cloudHemisphereEnd(args, origin, direction));
  const float beyond = cloudShellMargin(args, offset + direction * end, top);
  if (beyond <= 0)
  {
    return 0;
  }
  uvw = float3(projection.uv(p), slot - 1);
  const float texelWidth = projection.width / CLOUD_SHADOW_RESOLUTION;
  return smoothstep(0.5f, 4.5f, texelsToEdge) * smoothstep(0, texelWidth, min(below, beyond));
}

// Each shell has a sunward and an observer-side arm at the limb. Distances
// are signed along the light ray relative to the receiver or baking plane.
float4 beamShell(CloudArgs args, float3 origin, float3 axis, float tangent, uint layer)
{
  if (!cloudLayerEnabled(args, layer)) return 0;
  const float2 outer = cloudSphereRoots(args, origin, axis, cloudLayerTop(args, layer));
  if (outer.x >= outer.y) return 0;
  float2 inner = cloudSphereRoots(args, origin, axis, cloudLayerBase(args, layer));
  if (inner.x >= inner.y) inner = tangent;
  return float4(inner.y, outer.y, outer.x, inner.x);
}

float beamTransmission(CloudArgs args, uint layer, float3 origin, float3 axis, float2 range, float footprint,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail)
{
  const float span = range.y - range.x;
  if (span <= 0.0f) return 1.0f;
  // Keep the nodes continuous as the solar elevation changes. Only the last
  // cell grows from zero when the chord needs another sample.
  const float budget = 16.0f + 16.0f * saturate(span / (100000.0f * args.meterToWorld));
  const uint steps = uint(ceil(budget));
  const float stepLength = span / budget;
  const float axialScale = layer == 0 ? 1.0f : length(cross(axis, args.up));
  const float sigma = layer == 0 ? args.extinction : args.highExtinction;
  const CloudDensityArgs density = cloudDensityParameters(args);
  float tau = 0;
  for (uint tap = 0; tap < steps; ++tap)
  {
    const float begin = float(tap) * stepLength;
    const float length = min(stepLength, max(0.0f, span - begin));
    const float t = range.x + (begin + 0.5f * length);
    const float sampleFootprint = max(footprint, 0.5f * length * axialScale);
    tau += sigma * length * cloudDensity(density, origin + axis * t, weather, base, detail, layer, false, sampleFootprint);
    if (tau >= 12.0f) break;
  }
  return exp(-tau);
}

float beamTangent(CloudArgs args, float3 offset, float3 axis)
{
  return -(dot(offset, axis) + args.planetRadius * dot(args.up, axis));
}

public float4 bakeCloudShadow(CloudArgs args, uint2 texel, uint lightIndex,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail)
{
  const float4 beam = args.shadowBeams[lightIndex];
  if (beam.w < 0) return 1;
  const float3 axis = beam.xyz;
  const CloudShadowProjection projection = CloudShadowProjection(args, axis);
  float footprint;
  const float3 offset = projection.offset((float2(texel) + 0.5f) / CLOUD_SHADOW_RESOLUTION, footprint);
  const float3 plane = args.groundReference + offset;
  const float tangent = beamTangent(args, offset, axis);
  const float4 low = beamShell(args, plane, axis, tangent, 0);
  const float4 high = beamShell(args, plane, axis, tangent, 1);
  float4 column;
  column.x = beamTransmission(args, 1, plane, axis, high.xy, footprint, weather, base, detail);
  column.y = column.x * beamTransmission(args, 0, plane, axis, low.xy, footprint, weather, base, detail);
  column.zw = column.yy;
  const float2 ground = cloudSphereRoots(args, plane, axis, 0.0f);
  if (ground.x >= ground.y)
  {
    column.z *= beamTransmission(args, 0, plane, axis, low.zw, footprint, weather, base, detail);
    column.w = column.z * beamTransmission(args, 1, plane, axis, high.zw, footprint, weather, base, detail);
  }
  return column;
}

float forwardFraction(float2 arm)
{
  return arm.y > arm.x ? saturate(arm.y / (arm.y - arm.x)) : 0.0f;
}

// Piecewise-linear fractional visibility between physical shell boundaries.
// Mips average cumulative transmissions, preserving correlations between decks.
public float cloudBeamVisibility(CloudArgs args, uint lightIndex, float3 position, float3 span,
  Sampler2DArray<float4> shadow)
{
  const float4 beam = args.shadowBeams[lightIndex];
  if (!args.enable || beam.w < 0) return 1.0f;
  const float3 axis = beam.xyz;
  const float3 offset = position - args.groundReference;
  const float tangent = beamTangent(args, offset, axis);
  const float4 low = beamShell(args, position, axis, tangent, 0);
  const float4 high = beamShell(args, position, axis, tangent, 1);
  const float4 fractions = float4(forwardFraction(high.xy), forwardFraction(low.xy),
    forwardFraction(low.zw), forwardFraction(high.zw));
  if (!any(fractions > 0.0f)) return 1.0f;
  const CloudShadowProjection projection = CloudShadowProjection(args, axis);
  const float2 p = projection.plane(offset);
  const float2 halfSpan = 0.5f * projection.plane(span);
  const float2 lengthUV = projection.uv(p + halfSpan) - projection.uv(p - halfSpan);
  const float diameter = 2.0f * beam.w * max(0.0f, max(high.y, low.y));
  const float2 disk = max(diameter * projection.inversePitch(p), 1.0f / CLOUD_SHADOW_RESOLUTION);
  // Factor the projected segment and finite disk into two texture gradients.
  const float xx = lengthUV.x * lengthUV.x + disk.x * disk.x;
  const float invX = rsqrt(xx);
  const float2 dx = float2(xx, lengthUV.x * lengthUV.y) * invX;
  const float2 dy = float2(0, length(float3(disk.x * lengthUV.y, disk.y * lengthUV.x, disk.x * disk.y)) * invX);
  const float4 column = shadow.SampleGrad(float3(projection.uv(p), lightIndex), dx, dy);
  return saturate(1.0f + dot(fractions, column - float4(1.0f, column.xyz)));
}

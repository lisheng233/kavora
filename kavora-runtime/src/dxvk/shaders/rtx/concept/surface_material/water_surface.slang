// SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
// SPDX-License-Identifier: MIT
module water_surface;

#include "rtx/pass/water_sim/water_sim_args.h"
#include "rtx/utility/shared_constants.h"
import "rtx/pass/water_sim/water_surface_args.slang";

public struct WaterSurfaceSettings
{
  public bool isZUp;
  public WaterSurfaceArgs water;
};

public interface IWaterSurfaceResources
{
  static WaterSurfaceSettings settings();
  static Texture2D<float4> simulation();
  static Texture2DArray<float2> wind();
  static Texture2D<float2> rings();
  static Texture2D<float2> impacts();
  static SamplerState clipSampler();
  static SamplerState tileSampler();
};

float2 waterPlanarPosition(float3 position, bool isZUp) {
  return isZUp ? position.xy : position.xz;
}

float waterClipFade(float2 uv) {
  const float2 edge = min(uv, 1.0f - uv);
  return smoothstep(0.025f, 0.12f, min(edge.x, edge.y));
}

float2 sampleWaterImpacts(float2 planar, float3 clip, Texture2D<float2> impacts, SamplerState clipSampler) {
  const float2 uv = (planar - clip.xy) * clip.z;
  const float fade = waterClipFade(uv);
  return fade > 0.0f ? impacts.SampleLevel(clipSampler, uv, 0.0f) * fade : float2(0.0f);
}

// Project the internal-render pixel cone onto the local triangle and then into
// the plane shared by the simulation textures.
public struct WaterFootprint
{
  public float2 major;
  public float2 minor;

  public __init(float3 direction, float3 triangleNormal, float coneRadius, bool isZUp)
  {
    const float cosine = dot(direction, triangleNormal);
    const float3 tangent = direction - cosine * triangleNormal;
    const float tangentLength = length(tangent);
    const float diameter = 2.0f * coneRadius;
    if (tangentLength > 1e-5f)
    {
      const float3 axis = tangent / tangentLength;
      major = waterPlanarPosition(axis, isZUp) * (diameter / max(abs(cosine), 1e-4f));
      minor = waterPlanarPosition(cross(triangleNormal, axis), isZUp) * diameter;
    }
    else
    {
      major = float2(diameter, 0);
      minor = float2(0, diameter);
    }
  }
};

[ForceInline]
public float2 sampleWaterSlope<Resources : IWaterSurfaceResources, let Detail : bool>(float3 position, WaterFootprint footprint)
{
  const WaterSurfaceSettings settings = Resources.settings();
  const float2 planar = waterPlanarPosition(position, settings.isZUp);
  const float2 tilePosition = planar + settings.water.tileOrigin;
  const SamplerState clipSampler = Resources.clipSampler();
  const SamplerState tileSampler = Resources.tileSampler();
  float2 slope = 0.0f;
  if (settings.water.effects & WATER_EFFECT_RIPPLES)
  {
    const float4 clip = settings.water.simulationClip;
    const float2 uv = (planar - clip.xy) * clip.z;
    const float fade = waterClipFade(uv);
    if (fade > 0.0f)
    {
      slope = Resources.simulation().SampleGrad(clipSampler, uv,
        footprint.major * clip.z, footprint.minor * clip.z).zw * (fade * clip.w);
    }
  }
  if (settings.water.effects & WATER_EFFECT_WIND)
  {
    const float gust = 0.75f + 0.25f * sin(dot(planar, float2(0.058f, 0.041f)) + settings.water.gustPhase);
    float2 wind = Resources.wind().SampleGrad(tileSampler, float3(tilePosition / kWaterWindTileLong, 0.0f),
      footprint.major / kWaterWindTileLong, footprint.minor / kWaterWindTileLong);
    if (Detail)
    {
      wind += Resources.wind().SampleGrad(tileSampler, float3(tilePosition / kWaterWindTileShort, 1.0f),
        footprint.major / kWaterWindTileShort, footprint.minor / kWaterWindTileShort);
    }
    slope += gust * wind;
  }
  if (Detail && (settings.water.effects & WATER_EFFECT_RINGS))
  {
    float intensity = settings.water.rain;
    if ((settings.water.effects & WATER_EFFECT_IMPACTS) && intensity < 1.0f)
    {
      const float3 clip = settings.water.impactClip;
      const float2 uv = (planar - clip.xy) * clip.z;
      const float fade = waterClipFade(uv);
      if (fade > 0.0f)
      {
        const float spray = Resources.impacts().SampleGrad(clipSampler, uv,
          footprint.major * clip.z, footprint.minor * clip.z).y * fade;
        intensity = max(intensity, spray);
      }
    }
    if (intensity > 0.0f)
    {
      slope += Resources.rings().SampleGrad(tileSampler, tilePosition / kWaterRingTile,
        footprint.major / kWaterRingTile, footprint.minor / kWaterRingTile) * (intensity * settings.water.ringStrength);
    }
  }
  return slope;
}

[ForceInline]
public void applyWaterSurfaceNormal<Resources : IWaterSurfaceResources>(uint effects, uint materialFlags, bool isZUp,
  float3 position, float3 triangleNormal, float3 rayDirection, float coneRadius, inout float3 normal)
{
  const float normalUp = isZUp ? triangleNormal.z : triangleNormal.y;
  if ((effects & (WATER_EFFECT_RIPPLES | WATER_EFFECT_WIND | WATER_EFFECT_RINGS)) &&
      (materialFlags & TRANSLUCENT_SURFACE_MATERIAL_FLAG_SIMULATED_WATER) && abs(normalUp) > 0.55f)
  {
    const WaterFootprint footprint = WaterFootprint(rayDirection, triangleNormal, coneRadius, isZUp);
    normal = applyWaterSlope(normal, sampleWaterSlope<Resources, true>(position, footprint), normalUp, isZUp);
  }
}

[ForceInline]
public float3 applyWaterSlope(float3 normal, float2 slope, float normalUp, bool isZUp) {
  const float3 gradient = isZUp ? float3(slope, 0.0f) : float3(slope.x, 0.0f, slope.y);
  return normalize(normal - gradient * normalUp);
}

float sludgeLatticeValue(int2 p) {
  uint bits = uint(p.x) * 0x9e3779b1u ^ uint(p.y) * 0x85ebca77u;
  bits ^= bits >> 16;
  bits *= 0x7feb352du;
  return float((bits ^ (bits >> 15)) & 65535u) / 65535.0f;
}

[ForceInline]
public bool waterSludgeIsOpen(float3 position, bool isZUp, uint effects, float3 impactClip,
  Texture2D<float2> impacts, SamplerState clipSampler) {
  if (!(effects & WATER_EFFECT_SLUDGE)) {
    return false;
  }
  const float2 planar = waterPlanarPosition(position, isZUp);
  const float cleared = sampleWaterImpacts(planar, impactClip, impacts, clipSampler).x;
  if (cleared <= 0.25f || cleared >= 0.52f) {
    return cleared >= 0.52f;
  }
  const float2 noisePosition = planar * 5.0f;
  const int2 cell = int2(floor(noisePosition));
  const float2 f = smoothstep(0.0f, 1.0f, frac(noisePosition));
  const float noise = lerp(lerp(sludgeLatticeValue(cell), sludgeLatticeValue(cell + int2(1, 0)), f.x),
    lerp(sludgeLatticeValue(cell + int2(0, 1)), sludgeLatticeValue(cell + 1), f.x), f.y);
  return cleared > lerp(0.25f, 0.52f, noise);
}

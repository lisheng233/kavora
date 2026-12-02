/* SPDX-License-Identifier: MIT */
module fog_radiance_cache;

import "rtx/pass/volume_parameters.slang";
import "rtx/concept/volume/volume_nrc_grid.slang";

#include "rtx/utility/volume_radiance.h"
#include "rtx/pass/volumetrics/volume_nrc.h"

public float4 projectFogPhase(float anisotropy, float3 direction)
{
  return volumePhaseBasis(direction, anisotropy);
}

public struct VolumeRadiance
{
  public float4 moments[3];

  [mutating] public void addRadiance(float3 value, float3 direction)
  {
    const float4 basis = volumePhaseBasis(direction, 1.0f);
    [unroll]
    for (uint c = 0; c < 3; c++)
    {
      moments[c] += value[c] * basis;
    }
  }

  public float3 evaluate(float4 projectedPhase)
  {
    return evaluateVolumeMoments(moments[0], moments[1], moments[2], projectedPhase);
  }

  public float3 meanRadiance()
  {
    return evaluate(volumePhaseBasis(float3(0), 0.0f));
  }
};

float4 sampleVolumeChannel(Sampler3D<float4> atlas, float3 uvw, uint channel)
{
  // Grid coordinates stop at texel centres before mapping into the RGB slabs.
  return atlas.SampleLevel(float3(uvw.xy, (uvw.z + float(channel)) / 3.0f), 0);
}

float probeCoverage(float3 probes)
{
  const float3 edge = min(probes, float3(volumeNrcProbeCount) - probes);
  return saturate(0.5f * min(edge.x, min(edge.y, edge.z)));
}

public VolumeRadiance sampleVolumeMoments(Sampler3D<float4> atlas, float3 uvw)
{
  VolumeRadiance sample;
  [unroll]
  for (uint c = 0; c < 3; c++)
  {
    sample.moments[c] = sampleVolumeChannel(atlas, uvw, c);
  }
  return sample;
}

public VolumeRadiance fogIncidentRadiance(VolumeArgs args, Sampler3D<float4> atlas, float3 position, out float remaining)
{
  VolumeRadiance sample = {};
  remaining = 1.0f;
  [loop]
  for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
  {
    const VolumeNrcGrid grid = VolumeNrcGrid(level, args.fogSceneOrigin, args.fogCacheCamera);
    const float3 probes = grid.probeCoordinates(position);
    // Blend the last brick into the next cascade before reaching its edge.
    const float weight = remaining * probeCoverage(probes);
    if (weight > 0.0f)
    {
      const VolumeRadiance contribution = sampleVolumeMoments(atlas, grid.textureCoordinates(probes));
      [unroll]
      for (uint c = 0; c < 3; c++)
      {
        sample.moments[c] += weight * contribution.moments[c];
      }
      remaining -= weight;
      if (remaining <= 0.0f)
      {
        break;
      }
    }
  }
  return sample;
}

public VolumeRadiance fogIncidentRadiance(VolumeArgs args, Sampler3D<float4> atlas, float3 position)
{
  float remaining;
  return fogIncidentRadiance(args, atlas, position, remaining);
}

// Chromatic extinction places each colour's representative source at a different depth.
public VolumeRadiance fogIncidentRadianceAlongRay(VolumeArgs args, Sampler3D<float4> atlas,
  float3 origin, float3 direction, float3 distances)
{
  VolumeRadiance sample = {};
  float3 remaining = 1.0f;
  [loop]
  for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
  {
    const VolumeNrcGrid grid = VolumeNrcGrid(level, args.fogSceneOrigin, args.fogCacheCamera);
    [unroll]
    for (uint c = 0; c < 3; c++)
    {
      const float3 probes = grid.probeCoordinates(origin + direction * distances[c]);
      const float weight = remaining[c] * probeCoverage(probes);
      if (weight > 0.0f)
      {
        sample.moments[c] += weight * sampleVolumeChannel(atlas, grid.textureCoordinates(probes), c);
        remaining[c] -= weight;
      }
    }
    if (!any(remaining > 0.0f)) break;
  }
  return sample;
}

public float fogRadianceCoverage(VolumeArgs args, float3 position)
{
  const VolumeNrcGrid grid = VolumeNrcGrid(VOLUME_NRC_LEVELS - 1, args.fogSceneOrigin, args.fogCacheCamera);
  return probeCoverage(grid.probeCoordinates(position));
}

public bool fogRadianceContains(VolumeArgs args, float3 position)
{
  return fogRadianceCoverage(args, position) > 0.0f;
}

public float2 fogRadianceInterval(VolumeArgs args, float3 origin, float3 direction)
{
  const VolumeNrcGrid grid = VolumeNrcGrid(VOLUME_NRC_LEVELS - 1, args.fogSceneOrigin, args.fogCacheCamera);
  const float3 low = grid.sceneBase - origin;
  const float3 high = low + float3(volumeNrcBrickCount) * grid.brickSize;
  float2 interval = float2(0.0f, 3.402823466e+38f);
  [unroll]
  for (uint axis = 0; axis < 3; axis++)
  {
    if (direction[axis] == 0.0f)
    {
      if (low[axis] > 0.0f || high[axis] < 0.0f)
      {
        return 0;
      }
    }
    else
    {
      const float inverse = rcp(direction[axis]);
      const float a = low[axis] * inverse;
      const float b = high[axis] * inverse;
      interval.x = max(interval.x, min(a, b));
      interval.y = min(interval.y, max(a, b));
    }
  }
  return interval;
}

/* SPDX-License-Identifier: MIT */
module fog_radiance_cache;

import "rtx/pass/volume_parameters.slang";
import "rtx/concept/volume/volume_nrc_grid.slang";

#include "rtx/concept/light/spherical_harmonics.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"

public struct FogRadianceSample
{
  SphericalHarmonic radiance;

  __init()
  {
    radiance = SphericalHarmonic::create();
  }

  public float3 evaluate(float4 projectedPhase)
  {
    return max(0.0f, radiance.evaluateHenyeyGreenstein(projectedPhase));
  }

  public float3 irradiance()
  {
    return max(0.0f, radiance.getIrradiance());
  }
};

public FogRadianceSample fogIncidentRadiance(VolumeArgs args, Sampler3D<float4> radianceY,
  Sampler3D<float2> radianceCoCg, float3 position)
{
  FogRadianceSample sample;
  float remaining = 1.0f;
  [loop]
  for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
  {
    const VolumeNrcGrid grid = VolumeNrcGrid(level, args.fogSceneOrigin, args.fogCacheCamera);
    const float3 probes = grid.probeCoordinates(position);
    const float3 edge = min(probes, float3(volumeNrcProbeCount) - probes);
    // Blend the last brick into the next cascade before reaching its edge.
    const float weight = remaining * saturate(min(edge.x, min(edge.y, edge.z)) * 0.5f);
    if (weight > 0.0f)
    {
      const SphericalHarmonic contribution = HarmonicsHelpers::loadFiltered3D<SphericalHarmonic>(
        radianceY, radianceCoCg, grid.textureCoordinates(probes));
      sample.radiance.setY(sample.radiance.getY() + weight * contribution.getY());
      sample.radiance.setCoCg(sample.radiance.getCoCg() + weight * contribution.getCoCg());
      remaining -= weight;
      if (remaining <= 0.0f)
      {
        break;
      }
    }
  }
  return sample;
}

public float4 projectFogPhase(float anisotropy, float3 direction)
{
  SphericalHarmonic phase;
  return float4(anisotropy.xxx, 1.0f) * phase.evalShBasis(direction);
}

public float fogRadianceCoverage(VolumeArgs args, float3 position)
{
  const VolumeNrcGrid grid = VolumeNrcGrid(VOLUME_NRC_LEVELS - 1, args.fogSceneOrigin, args.fogCacheCamera);
  const float3 probes = grid.probeCoordinates(position);
  const float3 edge = min(probes, float3(volumeNrcProbeCount) - probes);
  return saturate(0.5f * min(edge.x, min(edge.y, edge.z)));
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

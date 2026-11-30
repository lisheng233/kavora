/* SPDX-License-Identifier: MIT */
module fog_radiance_cache;

import "rtx/pass/volume_parameters.slang";
import "rtx/concept/camera/volume_camera.slang";
import "rtx/utility/depth_slice.slang";

#include "rtx/concept/light/spherical_harmonics.slangh"

float3 fogRadianceCoordinates(VolumeArgs args, float3 position, uint volume)
{
  const VolumeDefinitionCamera camera = args.cameras[volume];
  return translatedWorldPositionToFroxelUVW(camera.translatedWorldToView,
    camera.translatedWorldToProjectionJittered, (camera.flags & rightHandedFlag) != 0,
    args.froxelDepthSlices, args.froxelDepthSliceDistributionExponent, args.froxelMaxDistance, camera.nearPlane,
    worldToTranslatedWorld(camera, position));
}

bool fogFroxelContains(float3 uvw)
{
  return all(uvw > 0.0f) && all(uvw < 1.0f);
}

// Depth projection saturates to one past the far face. Continue its measured
// incident field along that direction while the physical fog still has support.
bool fogFroxelBeyondFarFace(float3 uvw)
{
  return uvw.z == 1.0f && all(uvw.xy > 0.0f) && all(uvw.xy < 1.0f);
}

public struct FogRadianceSample
{
  SphericalHarmonic radiance;
  bool found;

  __init()
  {
    radiance = SphericalHarmonic::create();
    found = false;
  }

  public float3 evaluate(float4 projectedPhase, float3 multiScattering)
  {
    return found
      ? max(0.0f, radiance.evaluateHenyeyGreenstein(projectedPhase)) + multiScattering
      : multiScattering;
  }
};

FogRadianceSample fogSampleIncidentRadiance(VolumeArgs args, Sampler3D<float4> radianceY,
  Sampler3D<float2> radianceCoCg, float3 uvw, uint volume)
{
  uvw.z = min(uvw.z, 1.0f - 0.5f / args.froxelDepthSlices);
  uvw = virtualFroxelUVWToPhysicalFroxelUVW(uvw, volume,
    args.minFilteredRadianceU, args.maxFilteredRadianceU, args.inverseNumFroxelVolumes);
  FogRadianceSample sample;
  sample.radiance = HarmonicsHelpers::loadFiltered3D<SphericalHarmonic>(radianceY, radianceCoCg, uvw);
  sample.found = true;
  return sample;
}

public FogRadianceSample fogIncidentRadiance(VolumeArgs args, Sampler3D<float4> radianceY, Sampler3D<float2> radianceCoCg,
  float3 position, uint volumeHint)
{
  if (args.numActiveFroxelVolumes == 0)
  {
    return FogRadianceSample();
  }
  const uint firstVolume = volumeHint % args.numActiveFroxelVolumes;
  const float3 firstUVW = fogRadianceCoordinates(args, position, firstVolume);
  if (fogFroxelContains(firstUVW))
  {
    return fogSampleIncidentRadiance(args, radianceY, radianceCoCg, firstUVW, firstVolume);
  }
  float3 boundary = firstUVW;
  uint boundaryVolume = firstVolume;
  for (uint i = 1; i < args.numActiveFroxelVolumes; i++)
  {
    const uint volume = (i + firstVolume) % args.numActiveFroxelVolumes;
    const float3 uvw = fogRadianceCoordinates(args, position, volume);
    if (fogFroxelContains(uvw))
    {
      return fogSampleIncidentRadiance(args, radianceY, radianceCoCg, uvw, volume);
    }
    if (!fogFroxelBeyondFarFace(boundary) && fogFroxelBeyondFarFace(uvw))
    {
      boundary = uvw;
      boundaryVolume = volume;
    }
  }
  if (fogFroxelBeyondFarFace(boundary))
  {
    return fogSampleIncidentRadiance(args, radianceY, radianceCoCg, boundary, boundaryVolume);
  }
  return FogRadianceSample();
}

public float4 projectFogPhase(float anisotropy, float3 direction)
{
  SphericalHarmonic phase;
  return float4(anisotropy.xxx, 1.0f) * phase.evalShBasis(direction);
}

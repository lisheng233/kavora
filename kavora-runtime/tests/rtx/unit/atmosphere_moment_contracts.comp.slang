// SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
// SPDX-License-Identifier: MIT
import "rtx/algorithm/atmosphere.slang";
import "rtx/algorithm/cloud_view_transport.slang";
import "rtx/algorithm/clouds.slang";
import "rtx/algorithm/cloud_sky.slang";
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/fog_medium.slang";
import "rtx/pass/volume_parameters.slang";
import "rtx/concept/ray/ray_differentials.slang";

StructuredBuffer<float4> Inputs;
StructuredBuffer<float4> Directions;
RWStructuredBuffer<float4> Results;
uint Count;
float MaxDistance;
float CameraHeight;

[shader("compute")]
[numthreads(64, 1, 1)]
void finiteHazeReceiver(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  AtmosphereSegment from = emptyAtmosphereSegment();
  from.transmittance = Inputs[index].xyz;
  AtmosphereSegment to = from;
  to.transmittance *= exp(-Directions[index].xyz);
  to.radiance = from.transmittance - to.transmittance;
  float guideFraction;
  const AtmosphereSegment receiver = interpolateHazePrefix(from, to, Inputs[index].w, true, guideFraction);
  Results[index] = float4(receiver.radiance, guideFraction);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cameraFogGuide(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  FogGuideIntegral guide = FogGuideIntegral();
  float2 visible = 0;
  // Report every stopping depth of a four-interval camera ray.
  for (uint step = index & ~3u; step <= index; ++step)
  {
    const float4 point = Inputs[step];
    visible += guide.advance(point.xy, point.z);
  }
  Results[index] = float4(visible, 0, 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cameraCloudPhase(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const float4 input = Inputs[index], other = Directions[index];
  const float weight = cloudBackgroundPhaseWeight(float4(0, 0, 1, other.x), input.xyz, other.y);
  const CloudDensityPhase phase = cloudCameraDensityPhase(uint(other.z), uint(input.w), weight);
  const CloudRayGrid grid = createCloudRayGrid(float2(0, 8), 1, 0, 8);
  float2 full = 0, prefix = 0, tail = 0;
  for (uint i = 0; i < grid.cells; i++)
  {
    const float begin = grid.boundary(i), end = grid.boundary(i + 1);
    // A continuous density at the stride frequency has unit total optical depth for every row.
    const float sigma = 0.125f * (1.0f + 0.3f * cos(6.283185307f * (grid.sampleAt(i, phase.node(i)) + other.w)));
    const float cut = clamp(3.37f, begin, end);
    full = composeCloudMoments(full, cloudCellMoments(sigma, begin, end - begin, 8));
    prefix = composeCloudMoments(prefix, cloudCellMoments(sigma, begin, cut - begin, 8));
    tail = composeCloudMoments(tail, cloudCellMoments(sigma, cut, end - cut, 8));
  }
  const float2 joined = composeCloudMoments(prefix, tail);
  Results[index] = float4(CameraHeight > 0 ? phase.node(0) : weight, -log(1.0f - full.y), joined - full);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void opticalSkyPixel(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 input = Inputs[index];
  const float4 other = Directions[index];
  const float3 center = float3(0, 0, 1);
  RayDifferentials rays = {};
  rays.x = { float3(5, 0, 0) * other.w, input.xyz * other.w, other.w };
  rays.y = { float3(0, 3, 0), other.xyz, 1.0f };
  const SkyPixelFootprint sky = rays.sky(center);
  const uint code = uint(input.w);
  SkyPixelFootprint child;
  const float3 d = sky.quadrant(center, code & 3, child);
  switch (code / 4)
  {
    case 0: Results[index] = float4(d, sky.radius()); break;
    case 1: Results[index] = float4(child.dx, sky.originRadius); break;
    case 2: Results[index] = float4(child.dy, child.radius()); break;
    default:
    {
      float joint = 0;
      float meanT = 0;
      float meanB = 0;
      [unroll]
      for (uint tap = 0; tap < 4; tap++)
      {
        const float3 incoming = sky.quadrant(center, tap, child);
        const float transmission = float(incoming.x < 0.0f);
        const float boundary = incoming.x > 0.0f && incoming.y > 0.0f ? 1000.0f : 0.0f;
        joint += 0.25f * applySkyTransfer(0.1f.xxx, transmission.xxx, boundary.xxx).x;
        meanT += 0.25f * transmission;
        meanB += 0.25f * boundary;
      }
      VolumeArgs volume = {};
      volume.clouds.shapeScale = 1000.0f;
      float begin;
      float3 cached;
      const bool shared = projectCloudSkyTail(volume, 0.0f.xxx, 0.0f.xxx, center, 3.402823466e+38f, 0,
        0, float2(0), sky.radius(), begin, cached, sky.originRadius * float(code - 11));
      Results[index] = float4(joint, 0.1f + meanT * meanB, float(shared), sky.inscribedAngularDiameter(1000.0f));
      break;
    }
  }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void skyTailGeometry(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 input = Inputs[index];
  const float4 ray = Directions[index];
  const uint flags = uint(input.w);
  const float maximum = 3.402823466e+38f;
  VolumeArgs volume = {};
  volume.enable = (flags & 3) != 0;
  volume.enableAtmosphere = (flags & 1) != 0;
  volume.maxAttenuationDistanceForNoAtmosphere = 500.0f;
  volume.sceneUpDirection = float3(0, 1, 0);
  volume.weatherSphereTop = float3(0, 2000, 0);
  volume.weatherSphereRadius = 6362000.0f;
  volume.air.enable = (flags & 4) != 0;
  volume.air.up = float3(0, 1, 0);
  volume.air.innerRadius = 6348.0f;
  volume.air.lowerDepth = 12.0f;
  volume.air.atmosphereHeight = 112.0f;
  volume.air.worldToKilometers = 0.001f;
  volume.clouds.shapeScale = 1000.0f;
  const float3 camera = float3(0, CameraHeight, 0);
  float2 fog;
  const bool hasFog = fogInterval(volume, input.xyz, ray.xyz, maximum, fog);
  const float fogEnd = hasFog ? fog.y : 0.0f;
  float begin;
  float3 direction;
  const bool shared = projectCloudSkyTail(volume, camera, input.xyz, ray.xyz,
    (flags & 8) ? 60000.0f : maximum, flags & 16, fogEnd, airInterval(volume.air, input.xyz, ray.xyz), ray.w,
    begin, direction);
  Results[index] = float4(begin, cloudSkyTailStart(volume, camera, direction), fogEnd, float(shared));
}

[shader("compute")]
[numthreads(64, 1, 1)]
void skyTailMoments(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 input = Inputs[index];
  const float4 support = Directions[index];
  const float2 intervals[4] = {
    support.x * float2(1400, 3400), float2(0),
    support.y * float2(5100, 5500), support.y * float2(7000, 9000)
  };
  const float3 moments = cloudSkyRayMoments(input.x, input.y, input.z, support.w, input.w);
  Results[index] = float4(moments, float(cloudSkyMomentsFit(moments, MaxDistance, support.z, intervals)));
}

[shader("compute")]
[numthreads(64, 1, 1)]
void moments(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 cell = Inputs[index];
  const float2 value = cloudCellMoments(cell.x, cell.y, cell.z, MaxDistance);
  Results[index] = float4(value, unpackCloudMoments(packCloudMoments(float3(value, 0))).xy);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void composition(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 cell = Inputs[index];
  const uint count = uint(cell.w);
  const float length = cell.z / float(count);
  AtmosphereSegment result = emptyAtmosphereSegment();
  for (uint step = 0; step < count; step++)
  {
    AtmosphereSegment segment = emptyAtmosphereSegment();
    // Chromatic fog attenuation must not change the cloud-only motion guide.
    segment.transmittance = float3(0.2f, 0.6f, 0.9f);
    segment.cloudMoments = float3(cloudCellMoments(cell.x, cell.y + float(step) * length, length, MaxDistance), 0);
    result = composeAtmosphereSegments(result, segment);
  }
  Results[index] = float4(result.cloudMoments.xy, result.radiance.x, result.transmittance.x);
}

float integrateGridProbe(CloudRayGrid grid, float begin, float end)
{
  float depth = 0;
  uint cell = grid.cellAt(begin);
  for (float previous = begin; previous < end; cell++)
  {
    const float next = min(end, grid.boundary(cell + 1));
    // A smooth medium with an independent closed-form integral. Checkpoints
    // retain the full cell's sample, even when they split that cell.
    const float extinction = 1e-6f * (1.0f + grid.sampleAt(cell) / 10000.0f);
    depth += extinction * (next - previous);
    previous = next;
  }
  return depth;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void rayGrid(uint index : SV_DispatchThreadID)
{
  if (index >= Count)
  {
    return;
  }
  const float4 input = Inputs[index];
  const CloudRayGrid grid = createCloudRayGrid(float2(input.x, MaxDistance), input.y, input.z, 160u);
  const float split = lerp(input.x, MaxDistance, input.w);
  const float full = integrateGridProbe(grid, input.x, MaxDistance);
  const float partitioned = integrateGridProbe(grid, input.x, split) + integrateGridProbe(grid, split, MaxDistance);
  uint cells = 0;
  float failure = 0;
  for (float previous = input.x; previous < MaxDistance; cells++)
  {
    const float next = grid.boundary(cells + 1);
    const float sample = grid.sampleAt(cells);
    failure = max(failure, float(next <= previous || grid.cellAt(sample) != cells));
    failure = max(failure, float(sample < previous || sample > next || grid.spanAt(cells) <= 0));
    previous = next;
  }
  Results[index] = float4(full, partitioned, failure, float(cells));
}

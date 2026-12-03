// SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
// SPDX-License-Identifier: MIT
// Independent readback probe for production air mathematics; not a visual test.
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/atmosphere.slang";
import "rtx/algorithm/fog_medium.slang";
import "rtx/algorithm/fog_radiance_cache.slang";
import "rtx/algorithm/cloud_lighting_cache.slang";
import "rtx/algorithm/volume_optical_sampling.slang";
import "rtx/algorithm/cloud_shadow.slang";
import "rtx/pass/cloud_parameters.slang";
import "rtx/pass/air_parameters.slang";
import "rtx/pass/volume_parameters.slang";
#include "rtx/utility/volume_integral.h"
#include "rtx/utility/height_fog.h"

StructuredBuffer<float4> Origins;
RWStructuredBuffer<float4> Results;
uint Count;
#ifndef FOG_CONTROL_CONTRACT
ConstantBuffer<AirArgs> Air;
StructuredBuffer<float4> Directions;
Texture2D<float4>.Handle Transmission;
Texture2D<float4>.Handle Scattering;
SamplerState.Handle TableSampler;
Sampler2DArray<float4>.Handle Weather;
Sampler3D<float4>.Handle Volume;
Sampler3D<float2>.Handle Chroma;
float3 MediumExtinction;
float3 DiffuseBoundary;
#endif

// Five vectors per joint cell: bounds/proposal, extinction, scattering, proxy and true incident light.
StructuredBuffer<float4> ControlCells;
StructuredBuffer<float4> ControlAnchors;
StructuredBuffer<float4> ControlQueries;
uint ControlCellCount;
uint ControlQueryCount;

[shader("compute")]
[numthreads(64, 1, 1)]
void heightFogSamples(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const float4 heights = Origins[index];
  const float2 sample = ControlQueries[index].xy;
  const float t = heightFogSegmentSample(heights.x, heights.y, heights.z, heights.w, sample.y, sample.x);
  const float density = heightFogSegmentDensity(heights.x, heights.y, heights.z, heights.w, sample.x);
  Results[index] = float4(t, density, 0, 0);
}

float3 controlPrefixAt(float distance, float3 radiance[8], float3 transmission[8])
{
  float previous = 0;
  float3 fromRadiance = 0;
  float3 fromTransmission = 1;
  for (uint i = 0; i < 8; ++i)
  {
    const float end = ControlAnchors[i].x;
    if (distance <= end)
    {
      const float fraction = saturate((distance - previous) / (end - previous));
      const float3 ratio = saturate(transmission[i] / max(fromTransmission, 1e-30f));
      const float3 partial = pow(max(ratio, 1e-30f), fraction);
      const float3 weight = select(ratio < 0.9999f,
        (1.0f - partial) / max(1.0f - ratio, 1e-30f), fraction.xxx);
      return lerp(fromRadiance, radiance[i], weight);
    }
    previous = end;
    fromRadiance = radiance[i];
    fromTransmission = transmission[i];
  }
  return fromRadiance;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void fogControlPrefix(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  FogScatterEstimate estimate = FogScatterEstimate(Origins[index].x);
  float3 baseline[8];
  float3 transmission[8];
  for (uint i = 0; i < 8; ++i)
  {
    baseline[i] = 0;
    transmission[i] = 1;
  }
  float3 prefix = 1;
  for (uint cell = 0; cell < ControlCellCount; ++cell)
  {
    const float4 bounds = ControlCells[5 * cell];
    const float3 extinction = ControlCells[5 * cell + 1].xyz;
    const float3 scattering = ControlCells[5 * cell + 2].xyz;
    const float3 proxy = ControlCells[5 * cell + 3].xyz;
    const float length = bounds.y - bounds.x;
    const float3 t = exp(-extinction * length);
    const float3 integral = volumeSourceIntegral(extinction, length, t);
    if (estimate.add(bounds.xy, extinction, prefix * scattering, integral, bounds.z))
    {
      estimate.controlRadiance = proxy;
    }
    for (uint i = 0; i < 8; ++i)
    {
      const float span = clamp(ControlAnchors[i].x - bounds.x, 0.0f, length);
      const float3 partT = exp(-extinction * span);
      baseline[i] += prefix * scattering * volumeSourceIntegral(extinction, span, partT) * proxy;
      transmission[i] *= partT;
    }
    prefix *= t;
  }
  const FogScatterSample sample = estimate.sample();
  float3 incident = 0;
  for (uint cell = 0; cell < ControlCellCount; ++cell)
  {
    const float2 bounds = ControlCells[5 * cell].xy;
    if (sample.distance >= bounds.x && sample.distance < bounds.y)
    {
      incident = ControlCells[5 * cell + 4].xyz;
    }
  }
  float3 corrected[8];
  float minimum = 0;
  for (uint i = 0; i < 8; ++i)
  {
    corrected[i] = estimate.compensatedPrefix(baseline[i], ControlAnchors[i].x, sample);
    minimum = min(minimum, min(corrected[i].x, min(corrected[i].y, corrected[i].z)));
  }
  for (uint query = 0; query < ControlQueryCount; ++query)
  {
    const float4 request = ControlQueries[query];
    const float3 exact = sample.distance <= request.x ? sample.weight * incident : float3(0);
    const float3 atEnd = controlPrefixAt(request.x, corrected, transmission) + exact;
    const float3 atCloud = controlPrefixAt(request.y, corrected, transmission)
      + (sample.distance <= request.y ? sample.weight * incident : float3(0));
    const uint offset = 3 * (index * ControlQueryCount + query);
    Results[offset] = float4(atEnd, sample.distance);
    Results[offset + 1] = float4(exact, minimum);
    // Prefix subtraction is signed. The cloud attenuates only the contribution behind it.
    Results[offset + 2] = float4(atCloud + request.z * (atEnd - atCloud), 0);
  }
}

#ifndef FOG_CONTROL_CONTRACT
[shader("compute")]
[numthreads(64, 1, 1)]
void fogSky(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const FogMedium depth = { Origins[index].xxx, Origins[index].yyy };
  float3 mean, directional;
  fogSkyBandTransmittance(depth, Origins[index].z, mean, directional);
  VolumeArgs volume = {};
  const VolumeRadiance field = fogIncidentRadiance(volume, Sampler3D<float4>(Volume), Directions[index].xyz);
  Results[index] = float4(mean.x, directional.x, field.evaluate(float4(0, 0, 0, 1)).x, 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void waterOpticalSample(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const float4 input = Origins[index];
  const float4 scatter = Directions[index];
  const OpticalSample sample = sampleWaterScattering(input.xyz, scatter.xyz, input.w, scatter.w);
  Results[index] = float4(sample.weight, sample.distance);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void opticalPathReservoir(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const uint2 pixelFrame = uint2(Origins[index].xy);
  const float4 weights = Directions[index];
  uint equalWinner = 0, weightedWinner = 0;
  float total = 0.0f;
  for (uint i = 0; i < 4; ++i)
  {
    // Reflection visits both bounce cells before transmission visits its two cells.
    uint rng = opticalPathSelectionSeed(pixelFrame.x, pixelFrame.y, 1u + (i & 1u), i >= 2u);
    const float u = nextOpticalRandom(rng);
    if (u * float(i + 1u) < 1.0f) equalWinner = i;
    total += weights[i];
    if (u * total < weights[i]) weightedWinner = i;
  }
  // Only the second reflection cell is lit, with unit incident radiance.
  Results[index] = float4(equalWinner, weightedWinner,
    equalWinner == 1u ? 4.0f : 0.0f, weightedWinner == 1u ? total : 0.0f);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cloudShadowSupport(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  CloudArgs clouds = {};
  clouds.enable = 1;
  clouds.planetRadius = 6360000;
  clouds.up = float3(0, 1, 0);
  clouds.baseHeight = 1000;
  clouds.thickness = 1000;
  clouds.extinction = 0.01f;
  const float4 origin = Origins[index], ray = Directions[index];
  Results[index] = float4(atmosphericCloudShadowRange(clouds, origin.xyz, ray.xyz, clouds.up * ray.w, origin.w), 0, 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void weatherIntervals(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  VolumeArgs volume = {};
  volume.air = Air;
  const uint mode = uint(Directions[index].w);
  volume.enable = mode != 3;
  volume.enableAtmosphere = mode != 2;
  volume.sceneUpDirection = Air.up;
  const float3 ground = Air.groundReference - dot(Air.groundReference, Air.up) * Air.up;
  volume.weatherSphereTop = ground + 2000.0f * Air.up;
  volume.weatherSphereRadius = mode == 1 ? 0.0f : 6362000.0f;
  volume.maxAttenuationDistanceForNoAtmosphere = 50;
  float2 interval;
  const bool inside = fogInterval(volume, Origins[index].xyz, Directions[index].xyz, Origins[index].w, interval);
  Results[index] = float4(inside ? interval : float2(0), float(inside), 0);
}

struct NoFog : IAtmosphereFog
{
  static bool interval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 range)
  { range = 0; return false; }
  static FogMedium sampleMedium(VolumeArgs args, float3 from, float3 to, float distance)
  { return {}; }
  static float3 transmittance(VolumeArgs args, float3 origin, float3 direction, float distance)
  { return 1; }
};

struct ColumnFog : IAtmosphereFog
{
  static bool interval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 range)
  { return fogInterval(args, origin, direction, distance, range); }
  static FogMedium sampleMedium(VolumeArgs args, float3 from, float3 to, float distance)
  {
    const float x = 0.5f * (from.x + to.x);
    const bool lit = args.heightFogFalloff == 0.0f || (x >= args.heightFogBaseHeight && x <= args.heightFogFalloff);
    return { args.attenuationCoefficient, lit ? args.scatteringCoefficient : float3(0) };
  }
  static float3 transmittance(VolumeArgs args, float3 origin, float3 direction, float distance)
  { return volumeTransmittance(args.attenuationCoefficient, distance); }
};

[shader("compute")]
[numthreads(64, 1, 1)]
void cameraFogColumn(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const float4 depths = Origins[index];
  const float4 proposal = Directions[index];
  VolumeArgs volume = {};
  volume.air = Air;
  volume.enable = 1;
  volume.maxAttenuationDistanceForNoAtmosphere = 20.0f;
  volume.attenuationCoefficient = float3(0.10f, 0.07f, 0.04f);
  volume.scatteringCoefficient = float3(0.028f, 0.046f, 0.013f);
  volume.volumetricFogAnisotropy = 0.5f;
  if (depths.w > 0.0f)
  {
    // In this fixture the height parameters delimit a lit slab along the ray.
    volume.heightFogBaseHeight = depths.x;
    volume.heightFogFalloff = depths.y;
  }
  const AirTables tables = { Texture2D<float4>(Transmission), Texture2D<float4>(Scattering), SamplerState(TableSampler), 0 };
  const AtmosphereRay ray = createAtmosphereRay<ColumnFog>(volume, float3(0), float3(1, 0, 0), depths.z);
  var haze = IntegratedAtmosphereHaze<ColumnFog, NeuralFogRadiance, UnobstructedAir, true, true>(
    NeuralFogRadiance(Sampler3D<float4>(Volume)), volume, ray, depths.z, tables);
  FogScatterEstimate estimate = FogScatterEstimate(proposal.w);
  AtmosphereSegment prefix = emptyAtmosphereSegment();
  float2 guide = 0;
  float previous = 0;
  for (uint i = 0; i < 3; ++i)
  {
    const AtmosphereSegment part = haze.collect<true>(volume, ray, previous, depths[i], tables,
      prefix.transmittance, estimate, guide, proposal[i]);
    prefix = composeAtmosphereSegments(prefix, part);
    if (i == 0)
    {
      Results[3 * index] = float4(prefix.radiance, guide.x);
      Results[3 * index + 1] = float4(prefix.transmittance, guide.y);
    }
    previous = depths[i];
  }
  const FogScatterSample sample = estimate.sample();
  Results[3 * index + 2] = float4(sample.weight, sample.distance);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void intervals(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const float2 interval = airInterval(Air, Origins[index].xyz, Directions[index].xyz);
  Results[index] = float4(interval, airAltitude(Air, airCoordinates(Air, Origins[index].xyz)), 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void airGridEndpoints(uint index : SV_DispatchThreadID)
{
  if (index >= Count) return;
  const AirRayGrid grid = { Origins[index].xy };
  const uint last = kAirViewSteps + uint(Origins[index].z);
  Results[index] = float4(grid.boundary(0), grid.boundary(last - 1), grid.boundary(last), grid.boundary(last + 1));
}

void probeTransport<Visibility : IAirLightVisibility>(uint index)
{
  if (index >= Count) return;
  VolumeArgs volume = {};
  volume.air = Air;
  const AirTables tables = { Texture2D<float4>(Transmission), Texture2D<float4>(Scattering), SamplerState(TableSampler), DiffuseBoundary };
  const float end = Origins[index].w;
  const AtmosphereRay ray = createAtmosphereRay<NoFog>(volume, Origins[index].xyz, Directions[index].xyz, end);
  const float split = end * Directions[index].w;
  const CloudLightingCache noCloudLighting = { Sampler3D<float2>(Chroma), Sampler3D<float4>(Volume) };
  const AtmosphereSegment full = integrateAtmosphereRange<NoFog, Visibility>(volume, Sampler3D<float4>(Volume),
    Sampler2DArray<float4>(Weather), Sampler3D<float4>(Volume), Sampler3D<float4>(Volume),
    noCloudLighting, ray, 0, end, {}, tables);
  const AtmosphereSegment first = integrateAtmosphereRange<NoFog, Visibility>(volume, Sampler3D<float4>(Volume),
    Sampler2DArray<float4>(Weather), Sampler3D<float4>(Volume), Sampler3D<float4>(Volume),
    noCloudLighting, ray, 0, split, {}, tables);
  const AtmosphereSegment second = integrateAtmosphereRange<NoFog, Visibility>(volume, Sampler3D<float4>(Volume),
    Sampler2DArray<float4>(Weather), Sampler3D<float4>(Volume), Sampler3D<float4>(Volume),
    noCloudLighting, ray, split, end, {}, tables);
  const AtmosphereSegment composed = composeAtmosphereSegments(first, second);
  Results[index * 5 + 0] = float4(full.radiance, 0);
  Results[index * 5 + 1] = float4(full.transmittance, 0);
  Results[index * 5 + 2] = float4(composed.radiance, 0);
  Results[index * 5 + 3] = float4(composed.transmittance, 0);
  Results[index * 5 + 4] = float4(atmosphereTransmittance<NoFog>(volume, Sampler2DArray<float4>(Weather),
    Sampler3D<float4>(Volume), Sampler3D<float4>(Volume), ray.origin, ray.direction, end, MediumExtinction,
    any(MediumExtinction > 0), tables), 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void integrate(uint index : SV_DispatchThreadID) { probeTransport<UnobstructedAir>(index); }

struct Roof : IAirLightVisibility
{
  static float projectedVisibility(AirArgs args, uint light, float3 position) { return float(position.x >= 32); }
  static float2 cloudShadowRange(float3 origin, float3 direction, float3 toLight, float end) { return 0; }
  static float3 directFogTransmission(AirArgs args, uint light, float3 position, float3 transmission, bool water)
  { return transmission * projectedVisibility(args, light, position); }
  static float cloudTransmission(uint light, float3 position, float3 direction) { return 1; }
  static float cloudBeam(uint light, float3 position, float3 span) { return 1; }
  static float3 diffuseIncident(float3 exterior, float3 position) { return exterior; }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void underRoof(uint index : SV_DispatchThreadID) { probeTransport<Roof>(index); }

// A slab with two distinct shadow strata in the first air cell.
struct ShadowBand : IAirLightVisibility
{
  static float projectedVisibility(AirArgs args, uint light, float3 position) { return 1; }
  static float2 cloudShadowRange(float3 origin, float3 direction, float3 toLight, float end) { return float2(2, 10); }
  static float cloudTransmission(uint light, float3 position, float3 direction) { return position.x < 6 ? 0.25f : 0.75f; }
  static float cloudBeam(uint light, float3 position, float3 span)
  {
    const float lo = position.x - 0.5f * abs(span.x);
    return lerp(0.75f, 0.25f, saturate((6.0f - lo) / max(abs(span.x), 1e-6f)));
  }
  static float3 directFogTransmission(AirArgs args, uint light, float3 position, float3 transmission, bool water)
  { return transmission; }
  static float3 diffuseIncident(float3 exterior, float3 position) { return exterior; }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void crossedShadow(uint index : SV_DispatchThreadID) { probeTransport<ShadowBand>(index); }
#endif

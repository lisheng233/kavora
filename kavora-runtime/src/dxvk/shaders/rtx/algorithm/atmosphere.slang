/* SPDX-License-Identifier: MIT */
module atmosphere;

import "rtx/algorithm/fog_radiance_cache.slang";
import "rtx/algorithm/fog_medium.slang";
import "rtx/algorithm/clouds.slang";
import "rtx/algorithm/cloud_view_transport.slang";
import "rtx/algorithm/cloud_lighting_cache.slang";
import "rtx/algorithm/cloud_sky.slang";
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/volume_optical_sampling.slang";
import "rtx/pass/air_parameters.slang";
import "rtx/pass/volume_parameters.slang";

#include "rtx/utility/volume_integral.h"

static const float floatMax = 3.402823466e+38f;

public struct AtmosphereSegment {
  public float3 radiance;
  public float3 transmittance;
  // Cloud-only extinction moments for motion guides: depth moment, opacity, high-cloud opacity.
  public float3 cloudMoments;
};



// Store the conditional mean rather than the small raw first moment, retaining
// distance precision at thin edges. This compression affects motion guides only.
public uint packCloudMoments(float3 moments)
{
  // Continuations shift their moment to the camera origin, so the compression
  // scale is not a distance cutoff. Longer paths may have a mean above one.
  const float mean = moments.y > 0.0f ? max(0.0f, moments.x / moments.y) : 0.0f;
  const float highFraction = moments.y > 0.0f ? saturate(moments.z / moments.y) : 0.0f;
  const uint opacity = uint(round(sqrt(saturate(moments.y)) * 1023.0f));
  const uint high = uint(round(highFraction * 63.0f));
  return f32tof16(mean) | (opacity << 16) | (high << 26);
}

public float3 unpackCloudMoments(uint packed)
{
  const float rootOpacity = float((packed >> 16) & 1023u) / 1023.0f;
  const float opacity = rootOpacity * rootOpacity;
  return float3(f16tof32(packed & 0xffff) * opacity, opacity, opacity * (float(packed >> 26) / 63.0f));
}

public interface IAtmosphereFog
{
  static bool interval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 range);
  static FogMedium sampleMedium(VolumeArgs args, float3 from, float3 to, float distance);
  static float3 transmittance(VolumeArgs args, float3 origin, float3 direction, float distance);
};

public struct ClearAtmosphereFog : IAtmosphereFog
{
  public static bool interval(VolumeArgs args, float3 origin, float3 direction, float distance, out float2 range)
  {
    range = 0;
    return false;
  }

  public static FogMedium sampleMedium(VolumeArgs args, float3 from, float3 to, float distance)
  {
    return {};
  }

  public static float3 transmittance(VolumeArgs args, float3 origin, float3 direction, float distance)
  {
    return 1;
  }
}

public interface IAtmosphereFogRadiance
{
  float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint);
};

public struct NeuralFogRadiance : IAtmosphereFogRadiance
{
  public Sampler3D<float4> radianceY;
  public Sampler3D<float2> radianceCoCg;

  public __init(Sampler3D<float4> radianceY, Sampler3D<float2> radianceCoCg)
  {
    this.radianceY = radianceY;
    this.radianceCoCg = radianceCoCg;
  }

  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint)
  {
    return fogIncidentRadiance(args, radianceY, radianceCoCg, position)
      .evaluate(projectFogPhase(args.volumetricFogAnisotropy, direction)) + args.ambientRadiance;
  }
}

public struct ClearFogRadiance : IAtmosphereFogRadiance
{
  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint)
  {
    return 0;
  }
}

public float3 atmosphereTransmittance<Fog : IAtmosphereFog>(VolumeArgs args,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail,
  float3 origin, float3 direction, float distance,
  float3 mediumExtinction, AirTables airTables)
{
  const float2 interval = airInterval(args.air, origin, direction);
  return Fog.transmittance(args, origin, direction, distance)
    * airTransmittance(args.air, airTables, origin, direction, interval, distance)
    * cloudTransmittance(args.clouds, origin, direction, distance, weather, base, detail,
        args.air.enable != 0 ? interval.y : floatMax)
    * volumeTransmittance(mediumExtinction, distance);
}

// Distances stay anchored to the original ray across checkpoints and cached tails.
public struct AtmosphereRay
{
  public float3 origin;
  public float3 direction;
  public uint volumeHint;
  public float2 fogInterval;
  public float2 airInterval;
  public float2 cloudIntervals[4];
  public float3 mediumExtinction;
  public float cloudAngularFootprint;
  public float lightingSampleOffset;
  public AirRayPhase airPhase;
  public CloudRayPhase cloudPhase;
  public bool hasCloud;
  bool sampleDirectLighting;
  // Two stratified positions for air and two for fog on the complete ray.
  // Each stores distance and its inverse sampling density divided by two.
  float2 directLighting[4];
};

public AtmosphereSegment emptyAtmosphereSegment()
{
  AtmosphereSegment result;
  result.radiance = 0;
  result.transmittance = 1;
  result.cloudMoments = 0;
  return result;
}

public AtmosphereSegment composeAtmosphereSegments(AtmosphereSegment first, AtmosphereSegment second)
{
  AtmosphereSegment result;
  result.radiance = first.radiance + first.transmittance * second.radiance;
  result.transmittance = first.transmittance * second.transmittance;
  result.cloudMoments = composeCloudMoments(first.cloudMoments, second.cloudMoments);
  return result;
}

public AtmosphereRay createAtmosphereRay<Fog : IAtmosphereFog>(VolumeArgs args,
  Sampler2D<float> cloudPhaseTable, float3 origin, float3 direction, uint volumeHint = 0, float3 mediumExtinction = float3(0),
  float cloudAngularFootprint = 0, float lightingSampleOffset = 0.5f)
{
  AtmosphereRay ray = {};
  ray.origin = origin;
  ray.direction = direction;
  ray.volumeHint = volumeHint;
  ray.mediumExtinction = mediumExtinction;
  ray.cloudAngularFootprint = max(args.clouds.viewAngularFootprint, cloudAngularFootprint);
  ray.lightingSampleOffset = lightingSampleOffset;
  float2 fog;
  const bool hasFog = Fog.interval(args, origin, direction, floatMax, fog);
  ray.airInterval = airInterval(args.air, origin, direction);
  const float cloudEnd = min(cloudHemisphereEnd(args.clouds, origin, direction),
    args.air.enable != 0 ? ray.airInterval.y : floatMax);
  ray.hasCloud = false;
  [unroll]
  for (uint i = 0; i < 4; i++)
  {
    const uint layer = i / 2;
    const float2 cloud = cloudLayerInterval(args.clouds, origin, direction, cloudEnd, layer, i % 2);
    ray.cloudIntervals[i] = cloud;
    ray.hasCloud = ray.hasCloud || cloud.y > cloud.x;
  }
  if (!hasFog)
  {
    fog = 0;
  }

  ray.fogInterval = fog;
  ray.airPhase = {};
  ray.cloudPhase = {};
  if (ray.airInterval.y > ray.airInterval.x)
  {
    ray.airPhase = createAirRayPhase(args.air, direction);
  }
  if (ray.hasCloud)
  {
    ray.cloudPhase = createCloudRayPhase(args.clouds, direction, cloudPhaseTable);
  }
  return ray;
}

float fogPhase(float g, float cosine)
{
  const float denominator = max(1.0f + g * g - 2.0f * g * cosine, 1e-6f);
  const float inverseRoot = rsqrt(denominator);
  return 0.0795774715f * (1.0f - g * g) * inverseRoot / denominator;
}

float2 atmosphereDirectSample(float2 range, float scale, float u)
{
  const float length = range.y - range.x;
  if (length <= 0)
  {
    return 0;
  }
  const float logSpan = log(1.0f + length / scale);
  const float slope = scale * exp(logSpan * u);
  return float2(range.x + slope - scale, 0.5f * slope * logSpan);
}

// Prepare once, before dividing the ray into medium cells, clouds or column
// checkpoints. Partitioning a path cannot increase its visibility budget.
public void prepareAtmosphereDirectLighting(VolumeArgs args, inout AtmosphereRay ray, float endpoint)
{
  ray.sampleDirectLighting = true;
  const float2 air = float2(ray.airInterval.x, min(endpoint, ray.airInterval.y));
  const float2 fog = float2(ray.fogInterval.x, min(endpoint, ray.fogInterval.y));
  const float airScale = max(2.0f, 0.025f * args.air.mieHeight / max(args.air.worldToKilometers, 1e-8f));
  const float fogScale = max(0.25f, 0.125f / max(max(args.attenuationCoefficient.x,
    max(args.attenuationCoefficient.y, args.attenuationCoefficient.z)) + args.groundMistExtinction, 1e-6f));
  [unroll]
  for (uint i = 0; i < 2; i++)
  {
    const float airU = 0.5f * (float(i) + ray.lightingSampleOffset);
    const float fogU = 0.5f * (float(i) + frac(ray.lightingSampleOffset + 0.61803399f));
    ray.directLighting[i] = atmosphereDirectSample(air, airScale, airU);
    ray.directLighting[i + 2] = atmosphereDirectSample(fog, fogScale, fogU);
  }
}

float3 evaluateAtmosphereDirectSample<Fog : IAtmosphereFog, Visibility : IAirLightVisibility>(
  VolumeArgs args, AirTables airTables, AtmosphereRay ray, float distance, float3 fogScattering, bool airSample)
{
  const float3 position = ray.origin + ray.direction * distance;
  float3 result = 0;
  [unroll]
  for (uint light = 0; light < 2; light++)
  {
    const AirLight celestial = args.air.lights[light];
    if (!any(celestial.irradiance > 0))
    {
      continue;
    }
    const float3 direct = airSample
      ? airSingleScattering(args.air, position, ray.airPhase, light)
      : fogScattering * fogPhase(args.volumetricFogAnisotropy, ray.airPhase.cosine[light]);
    if (!any(direct > 0))
    {
      continue;
    }
    const float3 visible = Visibility.directSample(args.air, light, position, !airSample);
    if (!any(visible > 0))
    {
      continue;
    }
    const float3 irradiance = celestialIrradiance(args.air, airTables, celestial, position);
    if (any(irradiance > 0))
    {
      const float cloud = Visibility.cloudTransmission(light, position, celestial.directionToLight);
      if (cloud > 0)
      {
        result += direct * visible * irradiance * cloud
          * Fog.transmittance(args, position, celestial.directionToLight, floatMax);
      }
    }
  }
  return result;
}

// The density range owns the quadrature. Checkpoints and cloud composition
// reuse the same boundaries regardless of the cache's spatial resolution.
struct FogTransportGrid
{
  static const uint sampleCount = 12;
  float2 range;
  float baseSpacing;
  float logStep;

  __init(float2 interval, float worldToKilometers)
  {
    range = interval;
    baseSpacing = worldToKilometers > 0.0f ? 0.0005f / worldToKilometers : 0.5f;
    logStep = log2(1.0f + (range.y - range.x) / baseSpacing) / float(sampleCount);
  }

  float boundary(uint cell)
  {
    return cell >= sampleCount ? range.y : range.x + baseSpacing * (exp2(float(cell) * logStep) - 1.0f);
  }

  uint cellAt(float t)
  {
    uint cell = min(uint(log2(1.0f + max(0.0f, t - range.x) / baseSpacing) / max(logStep, 1e-8f)), sampleCount - 1);
    if (cell > 0 && boundary(cell) > t)
    {
      cell--;
    }
    if (cell + 1 < sampleCount && boundary(cell + 1) <= t)
    {
      cell++;
    }
    return cell;
  }
};

struct FogScatterEstimate
{
  float sumWeight;
  float2 segment;
  float3 extinction;
  float3 normalizedScattering;

  [mutating] void add(float2 range, float3 stepExtinction, float3 scattering, float3 integral, inout uint rng)
  {
    const float3 contribution = scattering * integral;
    const float weight = max(contribution.x, max(contribution.y, contribution.z));
    if (weight <= 0.0f)
    {
      return;
    }
    sumWeight += weight;
    if (nextOpticalRandom(rng) * sumWeight < weight)
    {
      segment = range;
      extinction = stepExtinction;
      normalizedScattering = scattering / weight;
    }
  }

  float3 evaluate<FogRadiance : IAtmosphereFogRadiance>(FogRadiance fogRadiance, VolumeArgs args, AtmosphereRay ray, float u)
  {
    if (sumWeight <= 0.0f)
    {
      return 0;
    }
    const OpticalSample sample = sampleOpticalInterval(extinction, segment.y - segment.x, u);
    const float distance = segment.x + sample.distance;
    const float3 position = ray.origin + ray.direction * distance;
    return sumWeight * normalizedScattering * sample.weight
      * fogRadiance.incident(args, position, ray.direction, ray.volumeHint);
  }
};

// Air and fog share the view transmittance. The celestial geometry integral
// resolves shadow boundaries independently from the smooth lighting samples.
AtmosphereSegment integrateHazeRange<Fog : IAtmosphereFog, FogRadiance : IAtmosphereFogRadiance, Visibility : IAirLightVisibility>(VolumeArgs args,
  FogRadiance fogRadiance, AtmosphereRay ray, float rangeBegin, float rangeEnd, AirTables airTables)
{
  AtmosphereSegment result = emptyAtmosphereSegment();
  const float3 origin = ray.origin;
  const float3 direction = ray.direction;
  FogScatterEstimate fogEstimate = {};
  uint fogRng = asuint(ray.lightingSampleOffset) ^ asuint(rangeBegin);
  const float2 fog = ray.fogInterval;
  const FogTransportGrid fogGrid = FogTransportGrid(fog, args.air.worldToKilometers);
  const AirRayGrid airGrid = { ray.airInterval };
  const float limit = min(rangeEnd, max(fog.y, airGrid.interval.y));
  AirOpticalDepthRay airOptics = {};
  float3 previousAirDepth = 0;
  const float airEnd = min(limit, airGrid.interval.y);
  if (airEnd > max(rangeBegin, airGrid.interval.x))
  {
    airOptics = createAirOpticalDepthRay(args.air, airTables, origin, direction, float2(ray.airInterval.x, airEnd));
    if (rangeBegin > airGrid.interval.x)
    {
      previousAirDepth = airOptics.prefix(args.air, airTables, direction, rangeBegin);
    }
  }
  float previousEnd = rangeBegin;

  const float boundaries[4] = { fog.x, fog.y, airGrid.interval.x, airGrid.interval.y };
  for (float intervalBegin = min(fog.x, airGrid.interval.x); intervalBegin < limit;)
  {
    float intervalEnd = floatMax;
    [unroll]
    for (uint boundary = 0; boundary < 4; boundary++)
    {
      if (boundaries[boundary] > intervalBegin)
      {
        intervalEnd = min(intervalEnd, boundaries[boundary]);
      }
    }
    const float begin = max(rangeBegin, intervalBegin);
    const float end = min(limit, intervalEnd);
    if (begin >= end)
    {
      intervalBegin = intervalEnd;
      continue;
    }
    const float middle = (intervalBegin + intervalEnd) * 0.5f;
    const bool fogActive = middle > fog.x && middle < fog.y;
    const bool airActive = middle > airGrid.interval.x && middle < airGrid.interval.y;
    if (!fogActive && !airActive)
    {
      intervalBegin = intervalEnd;
      continue;
    }
    result.transmittance *= volumeTransmittance(ray.mediumExtinction, max(0.0f, begin - previousEnd));
    uint fogCell = fogActive ? fogGrid.cellAt(begin) : 0;
    float nextFog = fogActive ? fogGrid.boundary(fogCell + 1) : floatMax;
    uint airCell = airActive ? airGrid.cellAt(begin) : 0;
    float nextAir = airActive ? airGrid.boundary(airCell + 1) : floatMax;
    float previous = begin;
    AirMedium airMedium = {};
    float3 lightPosition = 0;
    float2 cloudTransmission = -1;
    float3 fogDirect[2] = { float3(0), float3(0) };
    bool airSampleValid = false;
    uint fogLightsEvaluated = 0;
    while (previous < end)
    {
      const float next = max(previous, min(end, min(nextAir, nextFog)));
      const float length = next - previous;
      const float3 from = origin + direction * previous;
      const float3 to = origin + direction * next;
      FogMedium fogMedium;
      fogMedium.extinction = 0;
      fogMedium.scattering = 0;
      if (fogActive)
      {
        fogMedium = Fog.sampleMedium(args, from, to, length);
      }
      const bool scatteringFog = any(fogMedium.scattering > 0);
      if (airActive && !airSampleValid)
      {
        const float3 airPosition = origin + direction * airGrid.sampleAt(airCell);
        // The terrain endpoint can truncate a cell well before its optical quadrature node.
        lightPosition = origin + direction * (0.5f * (previous + min(nextAir, end)));
        airMedium = sampleAirMedium<Visibility>(args.air, airTables, airPosition, lightPosition,
          ray.airPhase, !ray.sampleDirectLighting);
        airSampleValid = true;
      }
      float3 airExtinction = 0;
      if (airActive && length > 0)
      {
        const float3 opticalDepth = airOptics.prefix(args.air, airTables, direction, next);
        airExtinction = max(0.0f, opticalDepth - previousAirDepth) / length;
        previousAirDepth = opticalDepth;
      }
      const float3 extinction = fogMedium.extinction + airExtinction + ray.mediumExtinction;
      const float3 stepTransmittance = exp(-extinction * length);
      const float3 integral = float3(volumeSourceIntegral(extinction.x, length, stepTransmittance.x),
        volumeSourceIntegral(extinction.y, length, stepTransmittance.y),
        volumeSourceIntegral(extinction.z, length, stepTransmittance.z));
      const float3 airDensityCorrection = airExtinction / max(airMedium.extinction, 1e-20f);
      float3 incoming = airMedium.diffuseSource * airDensityCorrection * integral;
      if (scatteringFog)
      {
        fogEstimate.add(float2(previous, next), extinction, result.transmittance * fogMedium.scattering, integral, fogRng);
      }
      if (ray.sampleDirectLighting)
      {
        [unroll]
        for (uint i = 0; i < 4; i++)
        {
          const float2 tap = ray.directLighting[i];
          if (tap.y > 0 && tap.x >= previous && tap.x < next)
          {
            incoming += tap.y * volumeTransmittance(extinction, tap.x - previous)
              * evaluateAtmosphereDirectSample<Fog, Visibility>(args, airTables, ray, tap.x, fogMedium.scattering, i < 2);
          }
        }
      }
      else if (airActive && length > 0)
      {
        [unroll]
        for (uint light = 0; light < 2; light++)
        {
          const AirLight celestial = args.air.lights[light];
          const float3 directAir = airMedium.directSource[light] * airDensityCorrection;
          if (!any(directAir > 0.0f) && !(scatteringFog && any(celestial.irradiance > 0.0f)))
          {
            continue;
          }
          const float3 visible = Visibility.directIntegral(args.air, light, origin, direction, float2(previous, next),
            extinction, integral, ray.lightingSampleOffset);
          if (!any(visible > 0.0f))
          {
            continue;
          }
          if (cloudTransmission[light] < 0.0f)
          {
            cloudTransmission[light] = Visibility.cloudTransmission(light, lightPosition, celestial.directionToLight);
          }
          const float cloudLight = cloudTransmission[light];
          if (cloudLight <= 0.0f)
          {
            continue;
          }
          const uint lightMask = 1u << light;
          if (scatteringFog && (fogLightsEvaluated & lightMask) == 0)
          {
            const float3 irradiance = celestialIrradiance(args.air, airTables, celestial, lightPosition);
            if (any(irradiance > 0.0f))
            {
              fogDirect[light] = irradiance * fogPhase(args.volumetricFogAnisotropy, ray.airPhase.cosine[light])
                * Fog.transmittance(args, lightPosition, celestial.directionToLight, floatMax);
            }
            fogLightsEvaluated |= lightMask;
          }
          incoming += (directAir + fogMedium.scattering * fogDirect[light]) * visible * cloudLight;
        }
      }
      result.radiance += result.transmittance * incoming;
      result.transmittance *= stepTransmittance;
      if (all(result.transmittance < kOpaqueCloudTransmittance))
      {
        result.radiance += fogEstimate.evaluate(fogRadiance, args, ray, nextOpticalRandom(fogRng));
        return result;
      }
      previous = next;
      if (next >= nextAir)
      {
        nextAir = airGrid.boundary(++airCell + 1);
        airSampleValid = false;
        fogLightsEvaluated = 0;
        cloudTransmission = -1;
        fogDirect[0] = 0;
        fogDirect[1] = 0;
      }
      if (next >= nextFog)
      {
        nextFog = fogGrid.boundary(++fogCell + 1);
      }
    }
    previousEnd = end;
    intervalBegin = intervalEnd;
  }
  result.radiance += fogEstimate.evaluate(fogRadiance, args, ray, nextOpticalRandom(fogRng));
  result.transmittance *= volumeTransmittance(ray.mediumExtinction, max(0.0f, rangeEnd - previousEnd));
  return result;
}

public interface IAtmosphereHaze
{
  AtmosphereSegment range(VolumeArgs args, AtmosphereRay ray, float begin, float end, AirTables airTables);
};

public struct IntegratedAtmosphereHaze<Fog : IAtmosphereFog, FogRadiance : IAtmosphereFogRadiance, Visibility : IAirLightVisibility> : IAtmosphereHaze
{
  FogRadiance fogRadiance;

  public __init(FogRadiance fogRadiance)
  {
    this.fogRadiance = fogRadiance;
  }

  public AtmosphereSegment range(VolumeArgs args, AtmosphereRay ray, float begin, float end, AirTables airTables)
  {
    return integrateHazeRange<Fog, FogRadiance, Visibility>(args, fogRadiance, ray, begin, end, airTables);
  }
};

public AtmosphereSegment integrateAtmosphereWithHaze<Haze : IAtmosphereHaze>(
  VolumeArgs args, Haze haze, float cloudSampleOffset,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail, CloudLightingCache cloudLighting,
  AtmosphereRay ray, float rangeBegin, float rangeEnd, float3 cloudAmbient, AirTables airTables)
{
  AtmosphereSegment result = emptyAtmosphereSegment();
  float previous = rangeBegin;
  float nextCloudStart = rangeBegin;
  const float distanceScale = cloudMaxViewDistance(args.clouds);
  // The cloud shells do not overlap. Compose the aerial perspective through
  // each cloud at its extinction centroid and preserve the cloud motion moments.
  while (previous < rangeEnd)
  {
    uint nearest = 4;
    float nearestStart = rangeEnd;
    if (ray.hasCloud)
    {
      [unroll]
      for (uint i = 0; i < 4; i++)
      {
        const float2 interval = ray.cloudIntervals[i];
        const float begin = max(rangeBegin, interval.x);
        if (begin >= nextCloudStart && begin < nearestStart && interval.y > begin)
        {
          nearest = i;
          nearestStart = begin;
        }
      }
    }
    AtmosphereSegment clouds = emptyAtmosphereSegment();
    float depth = rangeEnd;
    if (nearest < 4)
    {
      const float2 interval = ray.cloudIntervals[nearest];
      const float end = min(rangeEnd, interval.y);
      nextCloudStart = end;
      const uint layer = nearest / 2;
      CloudViewTransfer cloud = CloudViewTransfer(layer, cloudAmbient,
        cloudLighting, ray.cloudPhase, weather, base, detail);
      marchCloudView(args.clouds, ray.origin, ray.direction, layer, interval, float2(nearestStart, end),
        ray.cloudAngularFootprint, weather, base, detail, cloud, cloudSampleOffset);
      depth = cloud.moments.y > 0.0f ? clamp(distanceScale * cloud.moments.x / cloud.moments.y, nearestStart, end)
        : 0.5f * (nearestStart + end);
      clouds = { cloud.radiance, cloud.transmission.xxx, float3(cloud.moments, float(layer) * cloud.moments.y) };
      if (clouds.cloudMoments.y == 0.0f)
      {
        continue;
      }
    }
    result = composeAtmosphereSegments(result, haze.range(args, ray, previous, depth, airTables));
    result = composeAtmosphereSegments(result, clouds);
    if (all(result.transmittance < kOpaqueCloudTransmittance))
    {
      break;
    }
    previous = depth;
  }
  return result;
}

public AtmosphereSegment integrateAtmosphereRange<Fog : IAtmosphereFog, FogRadiance : IAtmosphereFogRadiance, Visibility : IAirLightVisibility>(VolumeArgs args,
  FogRadiance fogRadiance,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail, CloudLightingCache cloudLighting,
  AtmosphereRay ray, float rangeBegin, float rangeEnd, float3 cloudAmbient, AirTables airTables)
{
  return integrateAtmosphereWithHaze(args, IntegratedAtmosphereHaze<Fog, FogRadiance, Visibility>(fogRadiance), cloudViewSampleOffset(ray.direction),
    weather, base, detail, cloudLighting, ray, rangeBegin, rangeEnd, cloudAmbient, airTables);
}

public AtmosphereSegment integrateAtmosphereRange<Fog : IAtmosphereFog, Visibility : IAirLightVisibility>(VolumeArgs args,
  Sampler3D<float4> radianceY, Sampler3D<float2> radianceCoCg,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail, CloudLightingCache cloudLighting,
  AtmosphereRay ray, float rangeBegin, float rangeEnd, float3 cloudAmbient, AirTables airTables)
{
  return integrateAtmosphereRange<Fog, NeuralFogRadiance, Visibility>(args, NeuralFogRadiance(radianceY, radianceCoCg),
    weather, base, detail, cloudLighting, ray, rangeBegin, rangeEnd, cloudAmbient, airTables);
}

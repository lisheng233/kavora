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
import "rtx/utility/color_transfer.slang";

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
  static float3 lightControlTransmission(VolumeArgs args, float3 origin, float3 direction)
  {
    return This.transmittance(args, origin, direction, floatMax);
  }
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
  float2 support(VolumeArgs args, float3 origin, float3 direction);
  float3 ambient(VolumeArgs args);
  float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint);
  float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint, out float remaining);
};

public struct NeuralFogRadiance : IAtmosphereFogRadiance
{
  public Sampler3D<float4> radiance;

  public __init(Sampler3D<float4> radiance)
  {
    this.radiance = radiance;
  }

  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint)
  {
    float remaining;
    return incident(args, position, direction, volumeHint, remaining);
  }

  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint, out float remaining)
  {
    return fogIncidentRadiance(args, radiance, position, remaining)
      .evaluate(projectFogPhase(args.volumetricFogAnisotropy, direction));
  }

  public float2 support(VolumeArgs args, float3 origin, float3 direction)
  {
    return fogRadianceInterval(args, origin, direction);
  }

  public float3 ambient(VolumeArgs args) { return args.ambientRadiance; }
}

public struct ClearFogRadiance : IAtmosphereFogRadiance
{
  public float2 support(VolumeArgs args, float3 origin, float3 direction) { return 0; }
  public float3 ambient(VolumeArgs args) { return 0; }
  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint) { return 0; }

  public float3 incident(VolumeArgs args, float3 position, float3 direction, uint volumeHint, out float remaining)
  {
    remaining = 1.0f;
    return 0;
  }
}

public float3 atmosphereTransmittance<Fog : IAtmosphereFog>(VolumeArgs args,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail,
  float3 origin, float3 direction, float distance,
  float3 mediumExtinction, bool insideMaterial, AirTables airTables)
{
  if (insideMaterial)
  {
    return volumeTransmittance(mediumExtinction, distance);
  }
  const float2 interval = airInterval(args.air, origin, direction);
  return Fog.transmittance(args, origin, direction, distance)
    * airTransmittance(args.air, airTables, origin, direction, interval, distance)
    * cloudTransmittance(args.clouds, origin, direction, distance, weather, base, detail,
        args.air.enable != 0 ? interval.y : floatMax);
}

// Distances stay anchored to the original ray across checkpoints and cached tails.
public struct AtmosphereRay
{
  public float3 origin;
  public float3 direction;
  public float endpoint;
  public uint volumeHint;
  public float2 fogInterval;
  public float2 airInterval;
  public float2 cloudIntervals[4];
  public float cloudAngularFootprint;
  public CloudDensityPhase cloudDensityPhase;
  public float lightingSampleOffset;
  public AirRayPhase airPhase;
  public float firstCloud;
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

// A column represents each interval by a homogeneous optical transfer. A finite
// receiver and its foreground guide must use the same fraction of that transfer.
public AtmosphereSegment interpolateHazePrefix(AtmosphereSegment from, AtmosphereSegment to,
  float fraction, bool readGuide, out float guideFraction)
{
  const float3 endT = saturate(to.transmittance / max(from.transmittance, 1e-30f));
  const float3 partialT = pow(max(endT, 1e-30f), fraction);
  const float3 weight = select(endT < 0.9999f, (1.0f - partialT) / max(1.0f - endT, 1e-30f), fraction.xxx);
  guideFraction = fraction;
  if (readGuide)
  {
    // The stored fog response is a visible luminance moment. Weight the RGB
    // fractions by the energy removed after the preceding column prefix.
    const float3 removed = max(from.transmittance - to.transmittance, 0.0f);
    const float mass = calcBt709Luminance(removed);
    if (mass > 0.0f) guideFraction = saturate(calcBt709Luminance(removed * weight) / mass);
  }
  AtmosphereSegment transfer;
  transfer.radiance = lerp(from.radiance, to.radiance, weight);
  transfer.transmittance = from.transmittance * partialT;
  transfer.cloudMoments = 0;
  return transfer;
}

public AtmosphereRay createAtmosphereRay<Fog : IAtmosphereFog>(VolumeArgs args,
  float3 origin, float3 direction, float endpoint = floatMax,
  uint volumeHint = 0, float cloudAngularFootprint = 0, float lightingSampleOffset = 0.5f)
{
  AtmosphereRay ray = {};
  ray.origin = origin;
  ray.direction = direction;
  ray.endpoint = endpoint;
  ray.firstCloud = floatMax;
  ray.volumeHint = volumeHint;
  ray.cloudAngularFootprint = max(args.clouds.viewAngularFootprint, cloudAngularFootprint);
  ray.lightingSampleOffset = lightingSampleOffset;
  float2 fog;
  const bool hasFog = Fog.interval(args, origin, direction, floatMax, fog);
  ray.airInterval = airInterval(args.air, origin, direction);
  if (segmentCanReachClouds(args.clouds, origin, direction, endpoint))
  {
    const float cloudEnd = min(cloudHemisphereEnd(args.clouds, origin, direction),
      args.air.enable != 0 ? ray.airInterval.y : floatMax);
    [unroll]
    for (uint layer = 0; layer < 2; layer++)
    {
      // Retain the full shell span for the sampling grid when only a prefix is visible.
      const float4 clouds = cloudLayerIntervals(args.clouds, origin, direction, cloudEnd, layer);
      ray.cloudIntervals[layer * 2] = clouds.xy;
      ray.cloudIntervals[layer * 2 + 1] = clouds.zw;
      if (clouds.y > clouds.x) ray.firstCloud = min(ray.firstCloud, clouds.x);
      if (clouds.w > clouds.z) ray.firstCloud = min(ray.firstCloud, clouds.z);
    }
  }
  if (!hasFog)
  {
    fog = 0;
  }

  ray.fogInterval = fog;
  ray.airPhase = {};
  if (ray.airInterval.y > ray.airInterval.x)
  {
    ray.airPhase = createAirRayPhase(args.air, direction);
  }
  return ray;
}

float fogPhase(float g, float cosine)
{
  const float denominator = max(1.0f + g * g - 2.0f * g * cosine, 1e-6f);
  const float inverseRoot = rsqrt(denominator);
  return 0.0795774715f * (1.0f - g * g) * inverseRoot / denominator;
}

public float3 sampleFogDirectLight<Fog : IAtmosphereFog, Visibility : IAirLightVisibility>(
  VolumeArgs args, AirTables airTables, float3 direction, float3 position, bool water = false)
{
  float3 result = 0;
  [unroll]
  for (uint light = 0; light < 2; light++)
  {
    const AirLight celestial = args.air.lights[light];
    if (!any(celestial.irradiance > 0))
    {
      continue;
    }
    const float3 irradiance = celestialIrradiance(args.air, airTables, celestial, position);
    if (!any(irradiance > 0))
    {
      continue;
    }
    const float3 visible = Visibility.directFogTransmission(args.air, light, position,
      Fog.transmittance(args, position, celestial.directionToLight, floatMax), water);
    if (any(visible > 0))
    {
      const float cloud = Visibility.cloudTransmission(light, position, celestial.directionToLight);
      if (cloud > 0)
      {
        const float phase = fogPhase(water ? args.waterAnisotropy : args.volumetricFogAnisotropy,
          dot(direction, celestial.directionToLight));
        result += (phase * cloud) * visible * irradiance;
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

public struct FogScatterSample
{
  public float3 weight;
  public float distance;
};

public struct FogScatterEstimate
{
  float quantile;
  float sumWeight;
  float2 segment;
  float3 extinction;
  float3 normalizedScattering;
  public float3 controlRadiance;
  // Integrals of visible scattering and distance times visible scattering in the cache slab.
  public float3 localMass;
  float3 localFirstMoment;

  public __init(float quantile)
  {
    this.quantile = quantile;
    sumWeight = 0.0f;
    segment = 0;
    extinction = 0;
    normalizedScattering = 0;
    controlRadiance = 0;
    localMass = 0;
    localFirstMoment = 0;
  }

  [mutating] public void addLocalMass(float3 mass, float3 distance)
  {
    localMass += mass;
    localFirstMoment += mass * distance;
  }

  public float3 localCentroid()
  {
    return localFirstMoment / select(localMass > 0.0f, localMass, float3(1));
  }

  [mutating] public bool add(float2 range, float3 stepExtinction, float3 scattering, float3 integral, float proposalScale)
  {
    const float3 contribution = scattering * integral;
    const float weight = proposalScale * max(contribution.x, max(contribution.y, contribution.z));
    if (weight <= 0.0f)
    {
      return false;
    }
    const float total = sumWeight + weight;
    const float threshold = quantile * total;
    const bool replace = threshold < weight || sumWeight == 0.0f;
    // The residual is uniform conditional on the retained interval. Reuse it
    // to sample inside that interval after the ray has established its mass.
    if (replace)
    {
      quantile = min(threshold / weight, 0.99999994f);
      segment = range;
      extinction = stepExtinction;
      normalizedScattering = scattering / weight;
    }
    else
    {
      quantile = min((threshold - weight) / sumWeight, 0.99999994f);
    }
    sumWeight = total;
    return replace;
  }

  public FogScatterSample sample()
  {
    if (sumWeight <= 0.0f)
    {
      return {};
    }
    const OpticalSample sample = sampleOpticalInterval(extinction, segment.y - segment.x, quantile);
    return { sumWeight * normalizedScattering * sample.weight, segment.x + sample.distance };
  }

  // Apply the sampled subtraction at the same anchors as the deterministic
  // integral. Interpolating signed anchor radiance also cancels the control
  // in expectation for an interior receiver, including a gap in the density.
  public float3 compensatedPrefix(float3 radiance, float endpoint, FogScatterSample sample)
  {
    return sample.distance <= endpoint ? radiance - sample.weight * controlRadiance : radiance;
  }
};

struct HazeRayGrid
{
  FogTransportGrid fog;
  AirRayGrid air;
  AirOpticalDepthRay airOpticalDepth;
  float airEnd;
  float3 fogAmbient;
  float2 localFogBounds;
  float3 exteriorFog;
  float2 cloudShadowRange[2];
};

float3 sourcePrefix(float distance, float length, float3 extinction, float3 integral)
{
  if (distance <= 0.0f) return 0;
  if (distance >= length) return integral;
  const float3 t = exp(-extinction * distance);
  return volumeSourceIntegral(extinction, distance, t);
}

// One ray owns these four quadrature values (two strata per celestial light).
// A fog, cloud or transparent-surface boundary can split a cell repeatedly.
// Only overlapping strata need illumination, and their nodes never move.
struct AirCloudShadowQuadrature
{
  uint cell;
  uint valid;
  float4 transmission;

  [mutating] float3 integrate<Visibility : IAirLightVisibility>(uint airCell, uint light, float2 support,
    AtmosphereRay ray, float rayEnd, float begin, float end, float3 extinction, float3 full)
  {
    if (cell != airCell)
    {
      cell = airCell;
      valid = 0;
    }
    const float middle = 0.5f * (support.x + support.y);
    const float length = end - begin;
    float3 illuminated = full;
    [unroll]
    for (uint stratumIndex = 0; stratumIndex < 2; stratumIndex++)
    {
      float2 stratum = stratumIndex == 0 ? float2(support.x, middle) : float2(middle, support.y);
      stratum.y = min(stratum.y, rayEnd);
      if (begin >= stratum.y || end <= stratum.x) continue;
      const uint index = 2 * light + stratumIndex;
      const uint bit = 1u << index;
      if ((valid & bit) == 0)
      {
        const float node = 0.5f * (stratum.x + stratum.y);
        transmission[index] = Visibility.cloudBeam(light, ray.origin + ray.direction * node,
          ray.direction * (stratum.y - stratum.x));
        valid |= bit;
      }
      if (begin >= stratum.x && end <= stratum.y) return transmission[index] * full;
      const float3 before = sourcePrefix(stratum.x - begin, length, extinction, full);
      const float3 after = sourcePrefix(stratum.y - begin, length, extinction, full);
      illuminated -= (1.0f - transmission[index]) * (after - before);
    }
    return max(illuminated, 0.0f);
  }
};

// Air and fog share the view transmittance. Cloud shadow queries are anchored
// to air cells; scene depth visibility is evaluated within the visible range.
AtmosphereSegment integrateHazeRange<Fog : IAtmosphereFog, FogRadiance : IAtmosphereFogRadiance, Visibility : IAirLightVisibility,
  let CollectFogLighting : bool, let CollectFogGuide : bool, let IntegrateFogSources : bool,
  let CollectIndirectMoments : bool>(VolumeArgs args, FogRadiance fogRadiance,
  HazeRayGrid grid, AtmosphereRay ray, float rangeBegin, float rangeEnd, AirTables airTables,
  float3 prefixTransmission, inout FogScatterEstimate fogEstimate, inout AirCloudShadowQuadrature cloudShadow,
  inout float2 fogGuide, float proposalScale)
{
  AtmosphereSegment result = emptyAtmosphereSegment();
  const float3 origin = ray.origin;
  const float3 direction = ray.direction;
  const FogTransportGrid fogGrid = grid.fog;
  const AirRayGrid airGrid = grid.air;
  const float2 fog = fogGrid.range;
  const bool controlDirect = CollectFogLighting && IntegrateFogSources;
  const float limit = min(rangeEnd, max(fog.y, airGrid.interval.y));
  const AirOpticalDepthRay airOptics = grid.airOpticalDepth;
  float3 previousAirDepth = 0;
  if (rangeBegin > airGrid.interval.x && rangeBegin < min(limit, airGrid.interval.y))
  {
    previousAirDepth = airOptics.prefix(args.air, airTables, direction, rangeBegin);
  }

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
    uint fogCell = fogActive ? fogGrid.cellAt(begin) : 0;
    float nextFog = fogActive ? fogGrid.boundary(fogCell + 1) : floatMax;
    uint airCell = airActive ? airGrid.cellAt(begin) : 0;
    float nextAir = airActive ? airGrid.boundary(airCell + 1) : floatMax;
    float previous = begin;
    AirMedium airMedium = {};
    float3 lightPosition = 0;
    float2 projectedVisibility = -1.0f;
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
        const float sourceDistance = 0.5f * (airGrid.boundary(airCell) + min(nextAir, grid.airEnd));
        const float3 airPosition = origin + direction * sourceDistance;
        lightPosition = origin + direction * (0.5f * (previous + min(nextAir, end)));
        airMedium = sampleAirMedium<Visibility>(args.air, airTables, airPosition, lightPosition,
          ray.airPhase);
        airSampleValid = true;
      }
      float3 airExtinction = 0;
      if (airActive && length > 0)
      {
        const float3 opticalDepth = airOptics.prefix(args.air, airTables, direction, next);
        airExtinction = max(0.0f, opticalDepth - previousAirDepth) / length;
        previousAirDepth = opticalDepth;
      }
      const float3 extinction = fogMedium.extinction + airExtinction;
      const float3 stepTransmittance = exp(-extinction * length);
      const float3 integral = volumeSourceIntegral(extinction, length, stepTransmittance);
      if (CollectFogGuide && fogActive)
      {
        const float3 visibleIntegral = prefixTransmission * result.transmittance * integral;
        fogGuide += max(0.0f, float2(calcBt709Luminance(visibleIntegral * fogMedium.extinction),
          calcBt709Luminance(visibleIntegral * fogMedium.scattering)));
      }
      const float3 airDensityCorrection = airExtinction / max(airMedium.extinction, 1e-20f);
      float3 incoming = airMedium.diffuseSource * airDensityCorrection * integral;
      bool selectedFogCell = false;
      if (scatteringFog)
      {
        incoming += fogMedium.scattering * integral * grid.fogAmbient;
        if (!CollectFogLighting || IntegrateFogSources || CollectIndirectMoments || any(grid.exteriorFog > 0.0f))
        {
          const float near = max(previous, grid.localFogBounds.x);
          const float far = min(next, grid.localFogBounds.y);
          float3 incidentIntegral = integral * grid.exteriorFog;
          if (far > near)
          {
            const float span = far - near;
            const float3 transmission = span == length ? stepTransmittance : volumeTransmittance(extinction, span);
            const float3 inside = span == length ? integral : volumeSourceIntegral(extinction, span, transmission);
            const float3 entry = near == previous ? float3(1) : volumeTransmittance(extinction, near - previous);
            const float3 kernel = entry * inside;
            if (!CollectFogLighting)
            {
              // This path samples only the published indirect source.
              selectedFogCell = fogEstimate.add(float2(near, far), extinction,
                prefixTransmission * (result.transmittance * entry) * fogMedium.scattering, inside, proposalScale);
            }
            const float3 visibleWeight = prefixTransmission * result.transmittance * fogMedium.scattering * kernel;
            const float3 centroid = volumeSourceCentroid(extinction * span, transmission);
            if (CollectIndirectMoments)
            {
              fogEstimate.addLocalMass(visibleWeight, near + span * saturate(centroid));
            }
            if (IntegrateFogSources)
            {
              const float mass = calcBt709Luminance(visibleWeight);
              if (mass > 0.0f)
              {
                const float fraction = saturate(calcBt709Luminance(visibleWeight * centroid) / mass);
                const float3 position = origin + direction * clamp(near + fraction * span, near, far);
                float remaining;
                const float3 incident = fogRadiance.incident(args, position, direction, ray.volumeHint, remaining);
                // The atlas already includes the cascade weights. Fill its uncovered share with sky.
                const float3 skyKernel = max(0.0f, integral - (1.0f - remaining) * kernel);
                incidentIntegral = kernel * incident + skyKernel * grid.exteriorFog;
              }
            }
            else if (CollectFogLighting)
            {
              // The sampled source supplies the cascade fade inside the slab.
              incidentIntegral = max(0.0f, integral - kernel) * grid.exteriorFog;
            }
          }
          if (CollectFogLighting || IntegrateFogSources) incoming += fogMedium.scattering * incidentIntegral;
        }
        if (CollectFogLighting)
        {
          // Direct light can illuminate the entire fog cell, including outside the learned cascade.
          selectedFogCell = fogEstimate.add(float2(previous, next), extinction,
            prefixTransmission * result.transmittance * fogMedium.scattering, integral, proposalScale);
        }
      }
      float3 projectedFogIntegral = 0;
      if (airActive && length > 0)
      {
        // The projected fog control represents this cell's visible scattering mass.
        // Its shadow and incident beam must refer to the same position as each other.
        float3 fogPosition = lightPosition;
        if (controlDirect && scatteringFog && proposalScale > 0.0f)
        {
          const float rate = min(extinction.x, min(extinction.y, extinction.z));
          const float t = volumeSourceCentroid(rate * length, max(stepTransmittance.x, max(stepTransmittance.y, stepTransmittance.z)));
          fogPosition = from + direction * (t * length);
        }
        [unroll]
        for (uint light = 0; light < 2; light++)
        {
          const AirLight celestial = args.air.lights[light];
          const float3 directAir = airMedium.directSource[light] * airDensityCorrection;
          const bool deterministicFog = (!CollectFogLighting || (controlDirect && proposalScale > 0.0f)) && scatteringFog;
          if (!any(directAir > 0.0f) && !(deterministicFog && any(celestial.irradiance > 0.0f)))
          {
            continue;
          }
          if (projectedVisibility[light] < 0.0f && (any(directAir > 0.0f) || !controlDirect))
          {
            projectedVisibility[light] = Visibility.projectedVisibility(args.air, light, lightPosition);
          }
          const float visible = max(0.0f, projectedVisibility[light]);
          const float fogVisible = controlDirect && deterministicFog
            ? Visibility.projectedVisibility(args.air, light, fogPosition) : visible;
          if (visible <= 0.0f && fogVisible <= 0.0f)
          {
            continue;
          }
          const uint lightMask = 1u << light;
          float3 illuminated = integral;
          const float2 support = grid.cloudShadowRange[light];
          if (next > support.x && previous < support.y)
          {
            const float2 span = float2(max(airGrid.boundary(airCell), support.x), min(nextAir, support.y));
            illuminated = cloudShadow.integrate<Visibility>(airCell, light, span, ray,
              grid.airEnd, previous, next, extinction, integral);
          }
          if (deterministicFog && fogVisible > 0.0f && (controlDirect || (fogLightsEvaluated & lightMask) == 0))
          {
            const float3 irradiance = celestialIrradiance(args.air, airTables, celestial, fogPosition);
            fogDirect[light] = 0;
            if (any(irradiance > 0.0f))
            {
              const float3 beam = controlDirect ? Fog.lightControlTransmission(args, fogPosition, celestial.directionToLight)
                : Fog.transmittance(args, fogPosition, celestial.directionToLight, floatMax);
              fogDirect[light] = irradiance * fogPhase(args.volumetricFogAnisotropy, ray.airPhase.cosine[light]) * beam;
            }
            fogLightsEvaluated |= lightMask;
          }
          if (controlDirect)
          {
            incoming += directAir * illuminated * visible;
            if (deterministicFog && fogVisible > 0.0f)
            {
              projectedFogIntegral += fogDirect[light] * illuminated * fogVisible;
            }
          }
          else
          {
            incoming += (directAir + fogMedium.scattering * fogDirect[light]) * illuminated * visible;
          }
        }
      }
      if (controlDirect)
      {
        incoming += fogMedium.scattering * projectedFogIntegral;
        if (selectedFogCell)
        {
          // A constant chosen by its RGB integral includes the same filtered
          // cloud shadow and Beer attenuation as the deterministic baseline.
          fogEstimate.controlRadiance = projectedFogIntegral / max(integral, 1e-30f);
        }
      }
      result.radiance += result.transmittance * incoming;
      result.transmittance *= stepTransmittance;
      if (all(result.transmittance < kOpaqueCloudTransmittance))
      {
        return result;
      }
      previous = next;
      if (next >= nextAir)
      {
        nextAir = airGrid.boundary(++airCell + 1);
        airSampleValid = false;
        projectedVisibility = -1.0f;
        fogLightsEvaluated = 0;
        fogDirect[0] = 0;
        fogDirect[1] = 0;
      }
      if (next >= nextFog)
      {
        nextFog = fogGrid.boundary(++fogCell + 1);
      }
    }
    intervalBegin = intervalEnd;
  }
  return result;
}

public struct FogGuideIntegral
{
  float2 previous;
  float cloudTransmission;

  public __init()
  {
    previous = 0;
    cloudTransmission = 1;
  }

  [mutating] public float2 advance(float2 prefix, float followingCloudTransmission)
  {
    // The absolute fog response already includes air and fog attenuation.
    const float2 increment = cloudTransmission * (prefix - previous);
    previous = prefix;
    cloudTransmission *= followingCloudTransmission;
    return increment;
  }
};

public interface IAtmosphereHaze
{
  [mutating] AtmosphereSegment range(VolumeArgs args, AtmosphereRay ray, float begin, float end, AirTables airTables,
    float3 prefixTransmission, float followingCloudTransmission, inout FogScatterEstimate estimate, inout float2 fogGuide);
};

public struct IntegratedAtmosphereHaze<Fog : IAtmosphereFog, FogRadiance : IAtmosphereFogRadiance,
  Visibility : IAirLightVisibility, let CollectFogLighting : bool = false, let IntegrateFogSources : bool = false,
  let CollectIndirectMoments : bool = false> : IAtmosphereHaze
{
  FogRadiance fogRadiance;
  HazeRayGrid grid;
  AirCloudShadowQuadrature cloudShadow;

  public __init(FogRadiance fogRadiance, VolumeArgs args, AtmosphereRay ray, float endpoint, AirTables airTables,
    float3 exteriorFog = float3(0))
  {
    this.fogRadiance = fogRadiance;
    cloudShadow = {};
    grid.fog = FogTransportGrid(ray.fogInterval, args.air.worldToKilometers);
    grid.air = { ray.airInterval };
    grid.airEnd = min(endpoint, ray.airInterval.y);
    [unroll]
    for (uint light = 0; light < 2; light++)
    {
      const AirLight source = args.air.lights[light];
      grid.cloudShadowRange[light] = grid.airEnd > ray.airInterval.x && any(source.irradiance > 0)
        ? Visibility.cloudShadowRange(ray.origin, ray.direction, source.directionToLight, ray.airInterval.y) : float2(0);
    }
    grid.localFogBounds = ray.fogInterval.y > ray.fogInterval.x
      && (!CollectFogLighting || IntegrateFogSources || CollectIndirectMoments || any(exteriorFog > 0.0f))
      ? fogRadiance.support(args, ray.origin, ray.direction) : float2(0);
    grid.fogAmbient = CollectFogLighting ? args.ambientRadiance : fogRadiance.ambient(args);
    grid.exteriorFog = exteriorFog;
    grid.airOpticalDepth = {};
    if (grid.airEnd > ray.airInterval.x)
    {
      grid.airOpticalDepth = createAirOpticalDepthRay(args.air, airTables, ray.origin, ray.direction,
        float2(ray.airInterval.x, grid.airEnd));
    }
  }

  public bool inLocalFog(float distance)
  {
    return distance >= grid.localFogBounds.x && distance < grid.localFogBounds.y;
  }

  [mutating] public AtmosphereSegment collect<let CollectFogGuide : bool>(
    VolumeArgs args, AtmosphereRay ray, float begin, float end, AirTables airTables,
    float3 prefixTransmission, inout FogScatterEstimate estimate, inout float2 fogGuide, float proposalScale = 1.0f)
  {
    return integrateHazeRange<Fog, FogRadiance, Visibility, CollectFogLighting, CollectFogGuide, IntegrateFogSources, CollectIndirectMoments>(
      args, fogRadiance, grid, ray, begin, end, airTables, prefixTransmission, estimate, cloudShadow, fogGuide, proposalScale);
  }

  [mutating] public AtmosphereSegment range(VolumeArgs args, AtmosphereRay ray, float begin, float end, AirTables airTables,
    float3 prefixTransmission, float followingCloudTransmission, inout FogScatterEstimate estimate, inout float2 fogGuide)
  {
    return collect<false>(args, ray, begin, end, airTables, prefixTransmission, estimate, fogGuide);
  }
};

public AtmosphereSegment integrateAtmosphereWithHaze<Haze : IAtmosphereHaze, let CanSampleCloudScattering : bool>(
  VolumeArgs args, Haze haze,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail, CloudLightingCache cloudLighting,
  AtmosphereRay ray, float rangeBegin, float rangeEnd, CloudRayLighting lighting, AirTables airTables,
  out FogScatterEstimate estimate, out float2 fogGuide,
  bool sampleCloudScattering = false, float scatteringQuantile = 0)
{
  AtmosphereSegment result = emptyAtmosphereSegment();
  fogGuide = 0;
  estimate = FogScatterEstimate(ray.lightingSampleOffset);
  float previous = rangeBegin;
  float nextCloudStart = rangeBegin;
  const float distanceScale = cloudMaxViewDistance(args.clouds);
  // The cloud shells do not overlap. Compose the aerial perspective through
  // each cloud at its extinction centroid and preserve the cloud motion moments.
  while (previous < rangeEnd)
  {
    uint nearest = 4;
    float nearestStart = rangeEnd;
    if (ray.firstCloud < rangeEnd)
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
      CloudViewTransfer<CanSampleCloudScattering> cloud = CloudViewTransfer<CanSampleCloudScattering>(args.clouds, layer,
        float2(nearestStart, end), lighting.ambient,
        cloudLighting, lighting.phase, weather, base, detail, scatteringQuantile + float(nearest) * 0.472135955f,
        sampleCloudScattering);
      marchCloudView(args.clouds, ray.origin, ray.direction, layer, interval, float2(nearestStart, end),
        ray.cloudAngularFootprint, weather, base, detail, cloud, ray.cloudDensityPhase);
      if (cloud.moments.y == 0.0f)
      {
        continue;
      }
      depth = clamp(distanceScale * cloud.moments.x / cloud.moments.y, nearestStart, end);
      clouds = { cloud.scatteredRadiance(args.clouds, ray.origin, ray.direction), cloud.transmission.xxx,
        float3(cloud.moments, float(layer) * cloud.moments.y) };
    }
    const AtmosphereSegment interval = haze.range(args, ray, previous, depth, airTables,
      result.transmittance, clouds.transmittance.x, estimate, fogGuide);
    result = composeAtmosphereSegments(result, interval);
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
  AtmosphereRay ray, float rangeBegin, float rangeEnd, CloudRayLighting lighting, AirTables airTables)
{
  FogScatterEstimate estimate;
  float2 unusedGuide;
  AtmosphereSegment transfer = integrateAtmosphereWithHaze<IntegratedAtmosphereHaze<Fog, FogRadiance, Visibility>, false>(
    args, IntegratedAtmosphereHaze<Fog, FogRadiance, Visibility>(fogRadiance, args, ray, ray.endpoint, airTables),
    weather, base, detail, cloudLighting, ray, rangeBegin, rangeEnd, lighting, airTables, estimate, unusedGuide);
  const FogScatterSample sample = estimate.sample();
  if (any(sample.weight > 0))
  {
    const float3 position = ray.origin + ray.direction * sample.distance;
    transfer.radiance += sample.weight * fogRadiance.incident(args, position, ray.direction, ray.volumeHint);
  }
  return transfer;
}

public AtmosphereSegment integrateAtmosphereRange<Fog : IAtmosphereFog, Visibility : IAirLightVisibility>(VolumeArgs args,
  Sampler3D<float4> radiance,
  Sampler2DArray<float4> weather, Sampler3D<float4> base, Sampler3D<float4> detail, CloudLightingCache cloudLighting,
  AtmosphereRay ray, float rangeBegin, float rangeEnd, CloudRayLighting lighting, AirTables airTables)
{
  return integrateAtmosphereRange<Fog, NeuralFogRadiance, Visibility>(args, NeuralFogRadiance(radiance),
    weather, base, detail, cloudLighting, ray, rangeBegin, rangeEnd, lighting, airTables);
}

/* SPDX-License-Identifier: MIT */
module cloud_sky;

import "rtx/pass/air_parameters.slang";
import "rtx/pass/cloud_parameters.slang";
import "rtx/pass/volume_parameters.slang";
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/fog_medium.slang";
#include "rtx/pass/clouds/cloud_sky_binding_indices.h"

public static const uint kCloudSkyIrradianceLayer = 0;
public static const uint kCloudSkyTailRadianceLayer = 1;
public static const uint kCloudSkyTailTransmittanceLayer = 2;

static const float kCloudSkyPi = 3.141592653589793f;
static const float kCloudSkyInfinity = 3.402823466e+38f;
public static const float kCloudSkyTexelAngle = kCloudSkyPi / float(CLOUD_SKY_RESOLUTION);
public static const uint kCloudAmbientSampleCount = 8192;
public static const uint kExteriorAmbientTexel = 1;

// Equal-area Hammersley nodes integrate upper-hemisphere radiance divided by 4 pi.
// The world-frame pattern stays fixed as the light directions change.
public struct CloudAmbientQuadrature
{
  public float3 up;
  public float3 tangent;
  public float3 bitangent;

  public float3 direction(uint index, float cosine)
  {
    const float sine = sqrt(1.0f - cosine * cosine);
    const float longitude = float(reversebits(index)) * (2.0f * kCloudSkyPi / 4294967296.0f);
    const float2 azimuth = float2(cos(longitude), sin(longitude));
    return cosine * up + sine * (azimuth.x * tangent + azimuth.y * bitangent);
  }

  public float4 sample(uint index)
  {
    const float cosine = (float(index) + 0.5f) / float(kCloudAmbientSampleCount);
    return float4(direction(index, cosine), 0.5f / float(kCloudAmbientSampleCount));
  }
};

public CloudAmbientQuadrature createCloudAmbientQuadrature(CloudArgs clouds)
{
  CloudAmbientQuadrature result;
  result.up = clouds.up;
  const float3 reference = abs(result.up.x) < 0.9f ? float3(1, 0, 0) : float3(0, 1, 0);
  result.tangent = normalize(reference - dot(reference, result.up) * result.up);
  result.bitangent = cross(result.tangent, result.up);
  return result;
}

public float3 cloudSkyDirection(float2 uv, float3 up)
{
  const float longitude = (uv.x - 0.5f) * (2.0f * kCloudSkyPi);
  const float latitude = uv.y * kCloudSkyPi;
  const float3 direction = float3(sin(latitude) * cos(longitude), cos(latitude), sin(latitude) * sin(longitude));
  return up.z > 0.5f ? direction.xzy : direction;
}

public float2 cloudSkyUv(CloudArgs args, float3 direction)
{
  const float3 local = args.up.z > 0.5f ? direction.xzy : direction;
  const float halfTexel = 0.5f / float(CLOUD_SKY_RESOLUTION);
  return float2(atan2(local.z, local.x) / (2.0f * kCloudSkyPi) + 0.5f,
    clamp(acos(clamp(local.y, -1.0f, 1.0f)) / kCloudSkyPi, halfTexel, 1.0f - halfTexel));
}

float cloudSkyNearRadius(VolumeArgs volume)
{
  // Without a weather sphere each ray gets its own finite fog length.
  const float range = volume.enable && !volume.enableAtmosphere ? volume.maxAttenuationDistanceForNoAtmosphere : 0;
  return range + volume.clouds.shapeScale;
}

public float cloudSkyTailStart(VolumeArgs volume, float3 camera, float3 direction)
{
  float2 weather;
  const bool hit = volume.enableAtmosphere && fogInterval(volume, camera, direction, kCloudSkyInfinity, weather);
  return max(cloudSkyNearRadius(volume), hit ? weather.y : 0.0f);
}

// For a unit direction the sphere equation is t² + 2bt + c = 0.
// Its last forward exit is nonincreasing in b, including the jump at a silhouette.
float skySphereExit(float b, float c)
{
  const float discriminant = b * b - c;
  if (discriminant <= 0.0f)
  {
    return 0.0f;
  }
  const float root = sqrt(discriminant);
  return max(0.0f, b > 0.0f ? -c / (root + b) : root - b);
}

// Bound dot(centerToOrigin, d) over every direction within angle of the central ray.
float2 skyProjectionRange(float b, float perpendicular, float angle)
{
  const float span = angle * (perpendicular + 0.5f * angle * abs(b));
  return b + float2(-span, span);
}

bool skyAirTailMatches(AirArgs air, float3 camera, float3 direction, float angle, float start,
  float3 origin, float3 rayDirection, float airEnd)
{
  const float3 p = airCoordinates(air, camera);
  const float lower = dot(p, p) + 2.0f * air.innerRadius * dot(p, air.up);
  const float upper = lower - air.atmosphereHeight * (2.0f * air.innerRadius + air.atmosphereHeight);
  if (lower <= 0.0f || upper >= 0.0f)
  {
    return false;
  }
  const float b = dot(p, direction) + air.innerRadius * dot(air.up, direction);
  const float perpendicular = sqrt(max(0.0f, lower + air.innerRadius * air.innerRadius - b * b));
  const float2 projection = skyProjectionRange(b, perpendicular, angle);
  const float horizon = -sqrt(lower);
  // The near root ends at deep air on the inward leg. The top exit is on the outward leg.
  const float queryEndAlong = dot(airCoordinates(air, origin), rayDirection)
    + air.innerRadius * dot(air.up, rayDirection) + airEnd * air.worldToKilometers;
  if (queryEndAlong == 0.0f)
  {
    return false;
  }
  if (queryEndAlong < 0.0f)
  {
    if (projection.y >= horizon)
    {
      return false;
    }
    const float nearestEnd = lower / (-projection.x + sqrt(projection.x * projection.x - lower));
    return nearestEnd > start * air.worldToKilometers;
  }
  return projection.x > horizon && skySphereExit(projection.y, upper) > start * air.worldToKilometers;
}

public bool projectCloudSkyTail(VolumeArgs volume, float3 camera, float3 origin, float3 direction,
  float endpoint, uint volumeHint, float fogEnd, float2 airRange, float filterRadius, out float begin, out float3 cacheDirection,
  float pixelParallax = 0.0f)
{
  begin = 0.0f;
  cacheDirection = direction;
  if (endpoint != kCloudSkyInfinity || volumeHint != 0)
  {
    return false;
  }
  const float radius = cloudSkyNearRadius(volume);
  const float3 relative = origin - camera;
  const float along = dot(relative, direction);
  const float3 lateral = relative - along * direction;
  const float cut = radius * radius - dot(lateral, lateral);
  const float ballEnd = cut > 0.0f ? sqrt(cut) - along : 0.0f;
  begin = volume.enableAtmosphere ? max(ballEnd, fogEnd) : ballEnd;
  if (begin <= 0.0f || begin < fogEnd || (volume.air.enable && (begin < airRange.x || begin >= airRange.y)))
  {
    return false;
  }

  // Both rays pass through the same world-space exit. Beyond it their angular
  // separation as seen by the camera grows monotonically up to this direction error.
  const float3 exit = relative + begin * direction;
  const float radial = length(exit);
  if (radial <= 0.0f)
  {
    return false;
  }
  cacheDirection = exit / radial;
  const float3 error = cacheDirection - direction;
  const float remainingAngle = kCloudSkyTexelAngle - pixelParallax / radial;
  if (remainingAngle < 0.0f || dot(error, error) > remainingAngle * remainingAngle)
  {
    return false;
  }

  // A bilinear lat-long tap can reach one row and one column from its center.
  const float angle = 1.414214f * kCloudSkyTexelAngle + filterRadius;
  float farthestStart = radius;
  if (volume.enable && volume.enableAtmosphere && volume.weatherSphereRadius > 0.0f)
  {
    const float3 fromTop = camera - volume.weatherSphereTop;
    const float3 fromCenter = fromTop + volume.weatherSphereRadius * volume.sceneUpDirection;
    float b;
    float c;
    weatherSphereEquation(volume, fromTop, cacheDirection, b, c);
    const float2 projection = skyProjectionRange(b, length(cross(fromCenter, cacheDirection)), angle);
    const float farExit = weatherSphereRoots(projection.x, c).y;
    if (fogEnd > ballEnd)
    {
      const float nearExit = weatherSphereRoots(projection.y, c).y;
      // Reject the near side of a detached weather sphere and footprints which
      // cross its silhouette or span more than one cloud feature scale in depth.
      if (b + radial <= 0.0f || nearExit <= radius || farExit - nearExit > volume.clouds.shapeScale)
      {
        return false;
      }
      farthestStart = farExit;
    }
    else if (farExit > radius)
    {
      return false;
    }
  }
  return !volume.air.enable || skyAirTailMatches(volume.air, camera, cacheDirection, angle, farthestStart,
    origin, direction, airRange.y);
}

// Project the extinction-weighted distance of this tap onto the query ray.
public float3 cloudSkyRayMoments(float first, float opacity, float high, float cosine, float normalizedAlong)
{
  return float3(first * cosine - opacity * normalizedAlong, opacity, high);
}

public float3 applySkyTransfer(float3 scattering, float3 transmittance, float3 boundary)
{
  return scattering + transmittance * boundary;
}

// Each layer's share of the first moment must fit its remaining world-space shell.
public bool cloudSkyMomentsFit(float3 moments, float scale, float begin, float2 intervals[4])
{
  float2 bounds = 0;
  [unroll]
  for (uint layer = 0; layer < 2; layer++)
  {
    const float mass = layer == 0 ? moments.y - moments.z : moments.z;
    if (mass > 0.0f)
    {
      float2 range = float2(kCloudSkyInfinity, 0.0f);
      [unroll]
      for (uint i = 0; i < 2; i++)
      {
        const float2 shell = intervals[2 * layer + i];
        const float start = max(shell.x, begin);
        if (shell.y > start)
        {
          range = float2(min(range.x, start), max(range.y, shell.y));
        }
      }
      if (range.x > range.y)
      {
        return false;
      }
      bounds += mass * range;
    }
  }
  const float first = moments.x * scale;
  return first >= bounds.x && first <= bounds.y;
}

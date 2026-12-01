// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module ray_differentials;

public static const float kRayDifferentialMinCosine = 1e-4f;

[ForceInline]
public float3 unitVectorDerivative(float3 unit, float inverseLength, float3 delta)
{
  return (delta - unit * dot(unit, delta)) * inverseLength;
}

// Differentiate the same Snell or mirror direction used by the optical ray.
// A refracted derivative exists only on the transmitted side of the critical angle.
[ForceInline]
public float3 opticalDirectionDerivative(float3 incident, float3 normal, float3 outgoing,
  float3 di, float3 dn, bool transmission, float eta)
{
  const float cosine = dot(incident, normal);
  if (!transmission)
  {
    return di - 2.0f * ((dot(di, normal) + dot(incident, dn)) * normal + cosine * dn);
  }
  const float transmittedCosine = dot(outgoing, normal);
  const float3 tangent = eta * di + (transmittedCosine - eta * cosine) * dn;
  return tangent - normal * (dot(outgoing, tangent) / transmittedCosine);
}

// A one-pixel secant. The steps can point backward at an interface edge.
public struct RayDifferentialAxis
{
  public float3 originDelta;
  public float3 directionDelta;
  public float step;
};

public struct RayDifferentials
{
  public RayDifferentialAxis x;
  public RayDifferentialAxis y;
  public float distanceToOrigin;
};

public interface ISurfaceFootprint
{
  bool project(float3 rayOrigin, float3 rayDirection, float hitDistance, float3 triangleNormal,
    out float3 offsetX, out float3 offsetY);
};

public struct RayConeFootprint : ISurfaceFootprint
{
  [ForceInline]
  public bool project(float3 rayOrigin, float3 rayDirection, float hitDistance, float3 triangleNormal,
    out float3 offsetX, out float3 offsetY)
  {
    offsetX = 0;
    offsetY = 0;
    return false;
  }
};

[ForceInline]
public float3 coplanarRayOriginDelta(float3 incident, float3 neighbor, float distance, float neighborCosine, float cosineDelta)
{
  return distance * ((neighbor - incident) - neighbor * (cosineDelta / neighborCosine));
}

// Intersect the neighboring ray with the center hit's tangent plane. This is
// the finite-step form of dp = do + t*dr + r*dt.
[ForceInline]
public bool projectRayDifferential(RayDifferentialAxis axis, float3 rayDirection, float distance,
  float3 triangleNormal, float cosine, out float3 offset)
{
  offset = 0;
  const float3 neighborDirection = rayDirection + axis.directionDelta;
  const float neighborCosine = dot(triangleNormal, neighborDirection);
  if (abs(neighborCosine) < kRayDifferentialMinCosine || cosine * neighborCosine <= 0.0f)
  {
    return false;
  }
  const float3 atCenterDistance = axis.originDelta + distance * axis.directionDelta;
  const float deltaDistance = -dot(triangleNormal, atCenterDistance) / neighborCosine;
  if (distance + deltaDistance <= 0.0f)
  {
    return false;
  }
  offset = (atCenterDistance + neighborDirection * deltaDistance) * axis.step;
  return all(isfinite(offset));
}

// Map a tangent-plane displacement through the triangle's affine UV map.
[ForceInline]
public float2 triangleTextureGradient(float3 offset, float3 normalOverArea,
  float3 edge01, float3 edge02, float2 uv01, float2 uv02)
{
  const float du = dot(normalOverArea, cross(offset, edge02));
  const float dv = dot(normalOverArea, cross(edge01, offset));
  return du * uv01 + dv * uv02;
}

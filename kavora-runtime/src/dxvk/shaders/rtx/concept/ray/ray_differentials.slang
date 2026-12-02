// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
module ray_differentials;

public static const float kRayDifferentialMinCosine = 1e-4f;

// The cleared plane record is zero. Both signs of a world height of zero
// encode the same valid plane; every other finite height retains all its bits.
public uint packOpticalPlaneHeight(float height)
{
  const uint bits = asuint(height);
  return ((bits & 0x7fffffffu) == 0u ? 0u : bits) ^ 0x80000000u;
}

// The two world-space edges have already been computed for the triangle normal.
// A horizontal triangle has one elevation. Taking it from a vertex makes its
// representation independent of the hit's barycentric coordinates.
public uint horizontalOpticalPlane(float3x4 objectToWorld, float3 vertex, float3 edge01, float3 edge02, bool zUp)
{
  const float2 verticalEdges = zUp ? float2(edge01.z, edge02.z) : float2(edge01.y, edge02.y);
  if (any(verticalEdges != 0.0f))
    return 0u;
  const float4 heightRow = zUp ? objectToWorld[2] : objectToWorld[1];
  return packOpticalPlaneHeight(dot(heightRow, float4(vertex, 1.0f)));
}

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

float pixelRadius(float3 x, float3 y)
{
  return 0.5f * sqrt(dot(x, x) + dot(y, y) + 2.0f * abs(dot(x, y)));
}

// The two signed, one-pixel angular derivatives span the pixel in direction space.
public struct SkyPixelFootprint
{
  public float3 dx;
  public float3 dy;
  public float originRadius;

  public bool valid() { return originRadius > 0.0f || any(dx != 0.0f) || any(dy != 0.0f); }

  public float radius()
  {
    return pixelRadius(dx, dy);
  }

  // The largest centered disk inside a parallelogram has diameter area / longest side.
  // Origin spread can reduce its width by up to one projected origin diameter.
  public float inscribedAngularDiameter(float distance)
  {
    const float longestSquared = max(dot(dx, dx), dot(dy, dy));
    if (longestSquared <= 0.0f || (distance <= 0.0f && originRadius > 0.0f))
    {
      return 0.0f;
    }
    const float diameter = length(cross(dx, dy)) * rsqrt(longestSquared);
    return max(0.0f, diameter - 2.0f * originRadius / max(distance, 1e-8f));
  }

  // Split the pixel into four equal areas. The child gradients include the
  // Jacobian of normalization at the child's own direction.
  public float3 quadrant(float3 center, uint index, out SkyPixelFootprint child)
  {
    const float3 point = center + ((index & 1u) ? 0.25f : -0.25f) * dx + ((index & 2u) ? 0.25f : -0.25f) * dy;
    const float inverseLength = rsqrt(dot(point, point));
    const float3 direction = point * inverseLength;
    child.dx = unitVectorDerivative(direction, 0.5f * inverseLength, dx);
    child.dy = unitVectorDerivative(direction, 0.5f * inverseLength, dy);
    child.originRadius = 0.5f * originRadius;
    return direction;
  }
};

public interface ISurfaceFootprint
{
  SkyPixelFootprint sky(float3 direction);
  bool project(float3 rayOrigin, float3 rayDirection, float hitDistance, float3 triangleNormal,
    out float3 offsetX, out float3 offsetY);
};

public struct RayConeFootprint : ISurfaceFootprint
{
  public SkyPixelFootprint sky(float3 direction) { return {}; }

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

public struct RayDifferentials : ISurfaceFootprint
{
  public RayDifferentialAxis x;
  public RayDifferentialAxis y;
  public float distanceToOrigin;

  public SkyPixelFootprint sky(float3 direction)
  {
    const float3 originX = x.step * (x.originDelta + distanceToOrigin * x.directionDelta);
    const float3 originY = y.step * (y.originDelta + distanceToOrigin * y.directionDelta);
    return { unitVectorDerivative(direction, x.step, x.directionDelta),
      unitVectorDerivative(direction, y.step, y.directionDelta), pixelRadius(originX, originY) };
  }

  public bool project(float3 rayOrigin, float3 rayDirection, float hitDistance, float3 triangleNormal,
    out float3 offsetX, out float3 offsetY)
  {
    offsetX = 0;
    offsetY = 0;
    const float cosine = dot(triangleNormal, rayDirection);
    const float distance = hitDistance + distanceToOrigin;
    return x.step != 0.0f && y.step != 0.0f && abs(cosine) >= kRayDifferentialMinCosine && distance > 0.0f
      && projectRayDifferential(x, rayDirection, distance, triangleNormal, cosine, offsetX)
      && projectRayDifferential(y, rayDirection, distance, triangleNormal, cosine, offsetY);
  }
};

// Map a tangent-plane displacement through the triangle's affine UV map.
[ForceInline]
public float2 triangleTextureGradient(float3 offset, float3 normalOverArea,
  float3 edge01, float3 edge02, float2 uv01, float2 uv02)
{
  const float du = dot(normalOverArea, cross(offset, edge02));
  const float dv = dot(normalOverArea, cross(edge01, offset));
  return du * uv01 + dv * uv02;
}

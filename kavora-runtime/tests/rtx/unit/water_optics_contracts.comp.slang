// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT

#include "rtx/pass/common_binding_indices.h"
#include "rtx/utility/shared_constants.h"
import "rtx/concept/camera/camera.slang";
import "rtx/concept/ray/ray_differentials.slang";
import "rtx/concept/surface_material/material_scattering.slang";
import "rtx/concept/surface_material/surface_material_types.slang";
import "rtx/concept/surface_material/translucent_bsdf.slang";
import "rtx/concept/surface_material/translucent_interface_optics.slang";
import "rtx/concept/surface_material/translucent_psr.slang";
import "rtx/concept/surface_material/water_surface.slang";
import "rtx/pass/gbuffer/gbuffer_motion.slang";
import "rtx/pass/integrate/optical_indirect_seed.slang";
import "rtx/utility/quaternion.slang";

RWStructuredBuffer<float4> results;

[shader("compute")]
[numthreads(4, 1, 1)]
void opticalHitDistance(uint index : SV_DispatchThreadID)
{
  const float distances[4] = { 0.0f, 0.125f, 1.0f, 1000.0f };
  const float diffuse = float(float16_t(encodeOpticalHitDistance(distances[index], true)));
  const float specular = float(float16_t(encodeOpticalHitDistance(distances[index], false)));
  results[index] = float4(abs(diffuse), abs(specular), opticalHitIsDiffuse(diffuse), opticalHitIsDiffuse(specular));
}

[shader("compute")]
[numthreads(4, 1, 1)]
void reflectedGuides(uint index : SV_DispatchThreadID)
{
  const float3 normals[4] = { float3(0, 1, 0), float3(0, -1, 0),
    normalize(float3(1, 4, -2)), normalize(float3(-2, 1, 3)) };
  const float3 guide = float3(0.25f, -0.5f, 0.75f);
  const float4 first = quaternionMultiply(getIdentityQuaternion(), getReflectionQuaternion(normals[index]), true);
  const float4 stored = float4(float16_t4(first));
  const float4 second = quaternionMultiply(getReflectionQuaternion(normals[(index + 1) % 4]), stored, true);
  results[index * 2] = float4(quaternionTransformVector(stored, guide, true), isQuatRightHanded(stored.w) ? 1 : 0);
  results[index * 2 + 1] = float4(quaternionTransformVector(second, guide, true), isQuatRightHanded(second.w) ? 1 : 0);
}

[shader("compute")]
[numthreads(4, 1, 1)]
void main(uint index : SV_DispatchThreadID)
{
  const bool exiting = index >= 2;
  const float3 up = float3(0, 1, 0);
  const float3 view = float3(0.8f, 0.6f, 0);
  const WaterFootprint footprint = WaterFootprint(view, up, 0.3f, false);
  const float3 normal = applyWaterSlope(up, float2(0.04f, 0.02f), 1.0f, false);
  const float eta = exiting ? 1.333f : rcp(1.333f);
  TranslucentSurfaceMaterialInteraction water = {};
  water.shadingNormal = normal;
  water.flags = TRANSLUCENT_SURFACE_MATERIAL_FLAG_SIMULATED_WATER;
  water.refractiveIndex = 1.333f;
  water.thicknessOrMeasurementDistance = 1.0f;
  TranslucentInterface boundary = { SURFACE_INDEX_INVALID, exiting, false, eta, 0.02037f };
  TranslucentLobeSampling sampling = {};
  TranslucentPsrHistory history = {};
  SurfaceMaterialInteractionPSRSample reflection;
  SurfaceMaterialInteractionPSRSample transmission;
  float3 diffuse = 0;
  bool reflectionSelected = false;
  float integrationPdf = 1.0f;
  uint medium = exiting ? 7u : SURFACE_INDEX_INVALID;
  bool penetrate = false;
  const float u = (index & 1) ? 0.99f : 0.01f;
  translucentSurfaceMaterialInteractionCalcPSRSample(water, u, view, boundary, 7, sampling, history,
    reflection, transmission, diffuse, reflectionSelected, integrationPdf, medium, penetrate);

  results[index * 4] = float4(footprint.major, footprint.minor);
  results[index * 4 + 1] = float4(reflection.inputDirection, reflection.attenuation.x);
  results[index * 4 + 2] = float4(transmission.performPSR ? transmission.inputDirection : float3(0),
    transmission.performPSR ? transmission.attenuation.x : 0.0f);
  results[index * 4 + 3] = float4(float(reflection.performPSR), float(transmission.performPSR), float(penetrate), float(medium == 7u));
}

[shader("compute")]
[numthreads(8, 1, 1)]
void footprints(uint index : SV_DispatchThreadID)
{
  const float3 up = float3(0, 1, 0);
  const float3 incident = -up;
  const float3 viewNeighbor = normalize(float3(0.01f, -1, 0.003f));
  const float3 originDelta = coplanarRayOriginDelta(incident, viewNeighbor, 2.0f,
    viewNeighbor.y, viewNeighbor.y - incident.y);
  const float distance = index == 7 ? 0.01f : 3.0f;
  const float3 outgoing = up;
  const float3 normal = index == 4 ? normalize(float3(0.4f, 1, -0.2f)) :
    (index == 7 ? normalize(float3(1, 1, 0)) : up);
  float3 neighbor = reflect(viewNeighbor, up);
  if (index == 1) neighbor = normalize(float3(0.03f, 1, 0.01f));
  if (index == 2) neighbor = normalize(up - originDelta / distance);
  if (index == 3) neighbor = normalize(float3(-0.01f, 1, -0.003f));
  if (index == 5) neighbor = normalize(float3(1, 1e-6f, 0));
  if (index == 6) neighbor = normalize(float3(1, -0.1f, 0));
  const RayDifferentialAxis axis = {
    index == 3 ? -originDelta : originDelta, neighbor - outgoing, index == 3 ? -1.0f : 1.0f
  };
  float3 delta;
  const bool valid = projectRayDifferential(axis, outgoing, distance, normal, dot(normal, outgoing), delta);
  const float3 u = float3(2, -2 * normal.x / normal.y, 0);
  const float3 v = float3(0, -4 * normal.z / normal.y, 4);
  const float3 nOverArea = cross(u, v) / dot(cross(u, v), cross(u, v));
  const float2 uv = triangleTextureGradient(delta, nOverArea, u, v, float2(3, 1), float2(-1, 2));
  results[index * 2] = float4(delta, float(valid));
  results[index * 2 + 1] = float4(uv, 0, 0);
}

[shader("compute")]
[numthreads(4, 1, 1)]
void motionJacobian(uint index : SV_DispatchThreadID)
{
  const float3 ray = float3(0.8f, -0.6f, 0.0f);
  const float3 normal = float3(0, 1, 0);
  const float3 raySlope = float3(0.2f, 0.12f, -0.5f);
  // A previous-frame endpoint can straddle z = 0 in its tangent frame.
  const float3 slope = (index & 2) ? float3(0.37f, 0, 0.2f) : float3(-0.3f, 0, -0.8f);
  const bool transmission = (index & 1) != 0;
  const float eta = 1.0f / 1.333f;
  const float3 outgoing = transmission ? refract(ray, normal, eta) : reflect(ray, normal);
  results[index] = float4(opticalDirectionDerivative(ray, normal, outgoing,
    unitVectorDerivative(ray, 1, raySlope), slope, transmission, eta), 0);
}

[shader("compute")]
[numthreads(8, 1, 1)]
void virtualHitProjection(uint index : SV_DispatchThreadID)
{
  // Perspective projection with near = 1 and far = 16, in both depth conventions.
  const bool reverseZ = index >= 4;
  const float a = reverseZ ? -1.0f / 15.0f : 16.0f / 15.0f;
  const float b = reverseZ ? 16.0f / 15.0f : -16.0f / 15.0f;
  const float3 eyeDelta = float3(0.25f, -0.125f, 0.125f);
  Camera camera = {};
  camera.resolution = uint2(128, 64);
  camera.viewToProjection = float4x4(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, a, b, 0, 0, 1, 0);
  camera.projectionToView = float4x4(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 1 / b, -a / b);
  camera.viewToWorld = float4x4(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1);
  camera.prevViewToWorld = camera.viewToWorld;
  camera.prevViewToWorld[0][3] = eyeDelta.x;
  camera.prevViewToWorld[1][3] = eyeDelta.y;
  camera.prevViewToWorld[2][3] = eyeDelta.z;
  camera.prevWorldToProjection = float4x4(1, 0, 0, -eyeDelta.x, 0, 1, 0, -eyeDelta.y,
    0, 0, a, b - a * eyeDelta.z, 0, 0, 1, -eyeDelta.z);
  camera.projectionToPrevProjection = mul(camera.prevWorldToProjection, camera.projectionToView);

  const uint2 pixel = uint2(79, 28);
  const uint sample = index % 4;
  const float distance = float4(0.5f, 4.0f, 32.0f, 96000.0f)[sample];
  const float3 motion = sample == 3 ? float3(96, -48, 0) : float3(0.1f, -0.1f, 0.0f);
  const VirtualHitProjection stationary = projectVirtualHit(camera, true, pixel, distance, motion);
  const VirtualHitProjection moving = projectVirtualHit(camera, false, pixel, distance, motion);
  results[index * 2] = float4(stationary.ndcDepth, moving.hardwareDepth(), moving.linearViewZ, 0);
  results[index * 2 + 1] = float4(stationary.screenSpaceMotion, moving.screenSpaceMotion);
}

// SPDX-License-Identifier: MIT
// CPU scene adapter. Each fixture face is a plane with declared front/back
// media. The production code chooses the observed side and integrates the path.
#define SURFACE_INDEX_INVALID 0x001fffffu
#define OBJECT_MASK_TRANSLUCENT 1
#define OBJECT_MASK_PORTAL 2
#define OBJECT_MASK_ALPHA_BLEND 4
#define OBJECT_MASK_OPAQUE 8
#define OBJECT_MASK_ALL_STANDARD 15
static const uint surfaceMaterialTypeTranslucent = 1, surfaceMaterialTypeRayPortal = 2;
static const uint visibilityModeDisableCulling = 1, visibilityModeLeanOpaqueHits = 2, visibilityModeDetectMediumBoundaries = 4;
static const uint invalidRayPortalIndex = 0, PORTAL_SPACE_NONE = 0;
static const uint TRANSLUCENT_SURFACE_MATERIAL_FLAG_SIMULATED_WATER = 1, TRANSLUCENT_SURFACE_MATERIAL_FLAG_WATER_CONTACT = 2;
static const bool SurfaceGenerateTangents = true;

struct Surface
{
  float4 plane;
  uint4 material; // surface index, kind (opaque/thick/thin/matched/portal/clipped), interior, exterior
  property uint surfaceMaterialIndex { get { return material.x; } }
  property bool isMatchedIorBoundary { get { return material.y == 3; } }
  property uint mask { get { return material.y == 0 ? OBJECT_MASK_OPAQUE : material.y == 4 ? OBJECT_MASK_PORTAL : OBJECT_MASK_TRANSLUCENT; } }
};
StructuredBuffer<Surface> surfaces;
#define surfaceMaterials surfaces
uniform uint Count, CameraMedium, PortalCount;
uniform float3 Camera, SkyDirection, LocalDirection, ContinuationDirection;
uniform float Endpoint, Horizon, SkyRadiance, Prior;
RWStructuredBuffer<float4> Result;
struct VolumeArgs { bool hasTranslucentGeometry; };
struct TestConstants
{
  property float3 camera { get { return Camera; } }
  property uint startInMediumMaterialIndex { get { return CameraMedium; } }
  property uint waterMediumMaterialIndex { get { return 7; } }
  property uint numActiveRayPortals { get { return PortalCount; } }
  property VolumeArgs volumeArgs { get { return {true}; } }
};
static const TestConstants cb = {};
float3 cameraGetWorldPosition(float3 camera) { return camera; }
struct Ray { float3 origin, direction; float tMax, coneRadius, spreadAngle; };
Ray rayCreateEmpty() { return {}; }
struct TestDesc { float3 Origin, Direction; float TMin, TMax; };
#define RayDesc TestDesc
RayDesc rayToRayDesc(Ray r) { return { r.origin, r.direction, 0, r.tMax }; }
struct RayHitInfo { bool hasHit, frontHit; float hitDistance; uint index; };

RayHitInfo planeHit(RayDesc r, uint i)
{
  const float4 plane = surfaces[i].plane;
  const float cosine = dot(plane.xyz, r.Direction);
  const float distance = (plane.w - dot(plane.xyz, r.Origin)) / cosine;
  return { cosine != 0 && distance >= r.TMin && distance <= r.TMax, cosine < 0, distance, i };
}
RayHitInfo traceOrderedIntersection(RayDesc r, uint flags, uint mask, float cone, float spread)
{
  RayHitInfo nearest = {};
  for (uint i = 0; i < Count; i++)
  {
    const RayHitInfo hit = planeHit(r, i);
    if ((mask & surfaces[i].mask) != 0 && hit.hasHit && (!nearest.hasHit || hit.hitDistance < nearest.hitDistance)) nearest = hit;
  }
  return nearest;
}
struct TestQuery<let Flags : uint> { int unused; };
#define RayQuery TestQuery
struct VisibilityResult { bool hasOpaqueHit, hasMediumBoundary; float3 attenuation; float hitDistance; };
VisibilityResult traceVisibilityRay<let Mode : uint>(inout TestQuery<0> q, Ray ray, uint mask, uint portal,
  uint space, bool model, bool previous, bool clear, bool clouds, uint slot)
{
  VisibilityResult result = {false, false, 1, ray.tMax};
  for (uint i = 0; i < Count; i++)
  {
    const RayHitInfo hit = planeHit(rayToRayDesc(ray), i);
    if ((surfaces[i].mask & mask) != 0 && hit.hasHit)
    {
      result.hasOpaqueHit |= surfaces[i].mask == OBJECT_MASK_OPAQUE;
      if (surfaces[i].mask == OBJECT_MASK_OPAQUE) result.hitDistance = hit.hitDistance;
      result.hasMediumBoundary |= surfaces[i].mask == OBJECT_MASK_TRANSLUCENT;
    }
  }
  return result;
}

struct RayInteraction { uint surfaceIndex, materialType; float3 viewDirection; bool frontHit; };
RayInteraction rayInteractionCreate(Ray ray, RayHitInfo hit)
{
  const uint mask = surfaces[hit.index].mask;
  return {hit.index, mask == OBJECT_MASK_PORTAL ? surfaceMaterialTypeRayPortal : mask == OBJECT_MASK_TRANSLUCENT ? surfaceMaterialTypeTranslucent : 0,
    -ray.direction, hit.frontHit};
}
struct SurfaceInteraction { float3 geometryNormal; uint medium; };
SurfaceInteraction surfaceInteractionCreateWithoutMotion<let Tangents : bool>(Surface s, RayInteraction i, Ray ray, bool previous)
{ return {s.plane.xyz, 0}; }
SurfaceInteraction surfaceInteractionCreateMatchedIorBoundary(Surface s, RayInteraction i, Ray ray, out float uniformExtinction)
{
  uniformExtinction = 0;
  return {s.plane.xyz, dot(s.plane.xyz, i.viewDirection) >= 0 ? s.material.z : s.material.w};
}
uint translucentBoundaryMedium(uint index, SurfaceInteraction s, float uniformExtinction) { return s.medium; }
bool isSurfaceClipped(Surface s, SurfaceInteraction si) { return s.material.y == 5; }
struct TranslucentSurfaceMaterial { float thicknessOrMeasurementDistance; uint flags, inside; float3 transmittanceColor; float baseReflectivity; };
typedef TranslucentSurfaceMaterial TranslucentSurfaceMaterialInteraction;
TranslucentSurfaceMaterial translucentSurfaceMaterialCreate(Surface s, bool current)
{
  return {s.material.y == 2 ? -1.0 : 1.0, (s.material.z == 7 ? 1u : 0u) | (s.material.w == 7 ? 2u : 0u), s.material.z, 0.8, 0};
}
TranslucentSurfaceMaterialInteraction translucentSurfaceMaterialInteractionCreate(TranslucentSurfaceMaterial m, Surface s, SurfaceInteraction si, RayInteraction i) { return m; }
uint translucentMediumEnter(TranslucentSurfaceMaterial m) { return m.inside; }
float translucentSurfaceMaterialInteractionGetThinWallThickness(TranslucentSurfaceMaterial m) { return 1; }
float3 thinTransparentVisibilityAttenuation(float t, float3 n, float3 d, float3 color) { return color; }
float evalTranslucentSchlickFresnel(float f, float c) { return f; }
float3 materialMediumExtinction(uint medium)
{ return medium == 7 ? 0.2 : medium == 11 ? 0.08 : medium == SURFACE_INDEX_INVALID ? 0 : 0.5; }
float3 volumeTransmittance(float3 extinction, float distance) { return exp(-extinction * distance); }
struct SceneAtmosphereFog { static float3 transmittance(VolumeArgs a, float3 p, float3 d, float t) { return 1; } };
float3 visibilityCloudTransmittance(Ray ray, float distance, uint slot) { return 1; }
float calcBt709Luminance(float3 rgb) { return dot(rgb, float3(.2126, .7152, .0722)); }

#include "training_visibility_fixture.slangh"

float mediumCode(uint medium) { return medium == volumeMediumUnknown ? -1.0 : medium == SURFACE_INDEX_INVALID ? 0.0 : float(medium); }
[shader("compute")]
[numthreads(1,1,1)]
void testMedium()
{
  uint origin = volumeMediumUnknown, end;
  Ray ray = volumeNrcRay(0, SkyDirection, 30);
  float3 transmission = volumeNrcVisibleLight(ray, ray.tMax, true, 0, true, origin, end);
  float visibility;
  const float3 residual = volumeNrcSkyResidual(SkyRadiance, transmission, Prior, visibility);
  Result[0] = float4(mediumCode(origin), mediumCode(end), transmission.x, residual.x * SkyRadiance);
  ray = volumeNrcRay(0, LocalDirection, 3);
  transmission = volumeNrcVisibleLight(ray, 3, false, 0, false, origin, end);
  Result[1] = float4(mediumCode(origin), mediumCode(end), transmission.x, visibility);
  ray = volumeNrcRay(0, ContinuationDirection, Horizon);
  transmission = volumeNrcVisibleLight(ray, Endpoint, false, 0, false, origin, end);
  Result[2] = float4(mediumCode(origin), mediumCode(end), transmission.x, mediumCode(volumeNrcOpticalMedium(end)));
}

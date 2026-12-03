// SPDX-License-Identifier: MIT
// CPU scene adapter. Each fixture face is a plane with declared front/back
// media. The production code chooses the observed side and integrates the path.
import "rtx/algorithm/visibility_material.slang";
import "rtx/utility/material_optics.slang";

#define SURFACE_INDEX_INVALID 0x001fffffu
#define OBJECT_MASK_TRANSLUCENT 1
#define OBJECT_MASK_PORTAL 2
#define OBJECT_MASK_ALPHA_BLEND 4
#define OBJECT_MASK_OPAQUE 8
#define OBJECT_MASK_ALL_STANDARD 15
static const uint surfaceMaterialTypeTranslucent = 1, surfaceMaterialTypeRayPortal = 2;
static const uint visibilityModeDisableCulling = 1, visibilityModeLeanOpaqueHits = 2;
static const uint TRANSLUCENT_SURFACE_MATERIAL_FLAG_SIMULATED_WATER = 1, TRANSLUCENT_SURFACE_MATERIAL_FLAG_WATER_CONTACT = 2;
static const uint TRANSLUCENT_SURFACE_MATERIAL_FLAG_USE_DIFFUSE_LAYER = 4, BINDING_INDEX_INVALID = ~0u;
static const uint topLevelAS = 0, RAY_FLAG_NONE = 0, CANDIDATE_NON_OPAQUE_TRIANGLE = 0, COMMITTED_TRIANGLE_HIT = 1;
static const uint RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH = 4;
static const float floatMax = 3.402823466e+38f;
static const bool SurfaceIgnoreTangents = false;

struct Surface
{
  float4 plane;
  uint4 material; // surface index, kind (opaque/thick/thin/matched/portal/clipped), interior, exterior
  property uint surfaceMaterialIndex { get { return material.x + 8; } }
  property bool isMatchedIorBoundary { get { return material.y == 3; } }
  property bool isClipPlaneEnabled { get { return material.y == 5; } }
  property bool hasWaterContact { get { return material.y == 8; } }
  property uint voxelCoverageLevel { get { return material.y == 9 ? 1 : 0; } }
  property uint mask { get { return material.y == 0 ? OBJECT_MASK_OPAQUE : material.y == 4 ? OBJECT_MASK_PORTAL :
    material.y == 6 || material.y == 7 ? OBJECT_MASK_ALPHA_BLEND : OBJECT_MASK_TRANSLUCENT; } }
};
StructuredBuffer<Surface> surfaces;
typedef Surface MemoryPolymorphicSurfaceMaterial;
StructuredBuffer<MemoryPolymorphicSurfaceMaterial> surfaceMaterials;
uniform uint Count, CameraMedium, PortalCount;
uniform bool KnownOnly;
uniform float3 Camera, SkyDirection, LocalDirection, ContinuationDirection;
uniform float Endpoint, Horizon, SkyDistance, SkyRadiance, Prior;
RWStructuredBuffer<float4> Result;
struct VolumeArgs { bool hasTranslucentGeometry; };
struct TestConstants
{
  property float3 camera { get { return Camera; } }
  property uint startInMediumMaterialIndex { get { return CameraMedium; } }
  property uint waterMediumMaterialIndex { get { return 7; } }
  property uint numActiveRayPortals { get { return PortalCount; } }
  property float resolveOpaquenessThreshold { get { return .95; } }
  property VolumeArgs volumeArgs { get { return {true}; } }
};
static const TestConstants cb = {};
float3 cameraGetWorldPosition(float3 camera) { return camera; }
struct Ray { float3 origin, direction; float tMax, coneRadius, spreadAngle; };
Ray rayCreateEmpty() { return {}; }
struct TestDesc { float3 Origin, Direction; float TMin, TMax; };
#define RayDesc TestDesc
RayDesc rayToRayDesc(Ray r) { return { r.origin, r.direction, 0, r.tMax }; }
struct RayHitInfo
{
  bool hasHit, frontHit; float hitDistance; uint index;
  property uint customIndex { get { return index; } set { index = newValue; } }
};

RayHitInfo planeHit(RayDesc r, uint i)
{
  const float4 plane = surfaces[i].plane;
  const float cosine = dot(plane.xyz, r.Direction);
  const float distance = (plane.w - dot(plane.xyz, r.Origin)) / cosine;
  return { cosine != 0 && distance >= r.TMin && distance <= r.TMax, cosine < 0, distance, i };
}
RayHitInfo traceOrderedIntersection(RayDesc r, uint flags, uint mask, float cone, float spread)
{
  Result[3].y += 1;
  RayHitInfo nearest = {};
  for (uint i = 0; i < Count; i++)
  {
    const RayHitInfo hit = planeHit(r, i);
    if ((mask & surfaces[i].mask) != 0 && surfaces[i].material.y != 9 && hit.hasHit &&
        (!nearest.hasHit || hit.hitDistance < nearest.hitDistance)) nearest = hit;
  }
  return nearest;
}
struct TestQuery<let Flags : uint>
{
  uint next, mask;
  RayDesc r;
  RayHitInfo candidate, committed;
  [mutating] void TraceRayInline(uint acceleration, uint flags, uint rayMask, RayDesc desc)
  {
    if (flags == 0) Result[3].x += 1;
    else Result[3].z += 1;
    r = desc;
    mask = rayMask;
    next = 0;
    committed = {};
    for (uint i = 0; i < Count; ++i)
    {
      RayHitInfo hit = planeHit(r, i);
      if (hit.hasHit && surfaces[i].mask == OBJECT_MASK_OPAQUE && (mask & OBJECT_MASK_OPAQUE) != 0 &&
          (!committed.hasHit || hit.hitDistance < committed.hitDistance)) committed = hit;
    }
  }
  [mutating] bool Proceed()
  {
    while (next < Count)
    {
      const uint i = next++;
      candidate = planeHit(r, i);
      if (candidate.hasHit && (surfaces[i].mask & mask) != 0 && surfaces[i].mask != OBJECT_MASK_OPAQUE &&
          (!committed.hasHit || candidate.hitDistance <= committed.hitDistance)) return true;
    }
    return false;
  }
  uint CandidateType() { return CANDIDATE_NON_OPAQUE_TRIANGLE; }
  uint CandidateInstanceID() { return candidate.index; }
  float CandidateTriangleRayT() { return candidate.hitDistance; }
  [mutating] void CommitNonOpaqueTriangleHit() { committed = candidate; }
  uint CommittedStatus() { return uint(committed.hasHit); }
  float CommittedRayT() { return committed.hitDistance; }
};
#define RayQuery TestQuery
#define RAY_HIT_INFO_CREATE_RAY_QUERY_CANDIDATE(hit, query) hit = query.candidate;
#define RAY_HIT_INFO_CREATE_RAY_QUERY_COMMITTED(hit, query) RayHitInfo hit = query.committed;
bool shouldTestAlphaCoverage() { return true; }
bool isOrderedCandidateClipped(Ray ray, RayHitInfo hit, bool testAlpha) { return surfaces[hit.index].material.y == 9; }
uint calculateSurfaceIndex(RayHitInfo hit) { return hit.index; }
uint calculateMaterialType(RayHitInfo hit) { return surfaces[hit.index].mask == OBJECT_MASK_TRANSLUCENT ? surfaceMaterialTypeTranslucent : 0; }
float3 handleVisibilityVertex<let Mode : uint>(Ray ray, RayHitInfo hit, bool previous)
{ return surfaces[hit.index].material.y == 6 ? .5 : 0; }
struct RayInteraction { uint surfaceIndex, materialType; float3 viewDirection; bool frontHit; };
RayInteraction rayInteractionCreate(Ray ray, RayHitInfo hit)
{
  const uint mask = surfaces[hit.index].mask;
  return {hit.index, mask == OBJECT_MASK_PORTAL ? surfaceMaterialTypeRayPortal : mask == OBJECT_MASK_TRANSLUCENT ? surfaceMaterialTypeTranslucent : 0,
    -ray.direction, hit.frontHit};
}
struct SurfaceInteraction { float3 geometryNormal; uint medium; float4 vertexColor; };
SurfaceInteraction surfaceInteractionCreateWithoutMotion<let Tangents : bool>(Surface s, RayInteraction i, Ray ray, bool previous)
{ return {s.plane.xyz, 0, s.hasWaterContact ? 0.0f : 1.0f}; }
SurfaceInteraction surfaceInteractionCreateMatchedIorBoundary(Surface s, RayInteraction i, Ray ray, out float uniformExtinction)
{
  uniformExtinction = 0;
  return {s.plane.xyz, dot(s.plane.xyz, i.viewDirection) >= 0 ? s.material.z : s.material.w, 1};
}
uint translucentBoundaryMedium(uint index, SurfaceInteraction s, float uniformExtinction) { return s.medium; }
bool isSurfaceClipped(Surface s, SurfaceInteraction si) { return s.material.y == 5; }
struct TranslucentSurfaceMaterial
{
  float thicknessOrMeasurementDistance;
  uint flags, inside;
  float3 transmittanceColor;
  float baseReflectivity;
  float refractiveIndex;
  property uint transmittanceOrDiffuseTextureIndex { get { return inside == 13 ? 101 : BINDING_INDEX_INVALID; } }
  property uint sourceSurfaceMaterialIndex { get { return inside; } set { inside = newValue; } }
};
typedef TranslucentSurfaceMaterial TranslucentSurfaceMaterialInteraction;
TranslucentSurfaceMaterial translucentSurfaceMaterialCreate(MemoryPolymorphicSurfaceMaterial s, bool current = false)
{
  const uint flags = (s.material.z == 7 || s.material.z == 14 ? 1u : 0u) | (s.material.w == 7 ? 2u : 0u);
  return {s.material.y == 2 ? -1.0 : 1.0, flags, s.material.z, 0.8,
    s.material.y == 10 ? 0.2 : 0.0, s.material.z == 7 || s.material.z == 14 ? 1.33 : 1.5};
}
TranslucentSurfaceMaterialInteraction translucentSurfaceMaterialInteractionCreate(TranslucentSurfaceMaterial m, Surface s, SurfaceInteraction si, RayInteraction i)
{
  if (s.hasWaterContact) m.flags |= TRANSLUCENT_SURFACE_MATERIAL_FLAG_WATER_CONTACT;
  if (m.inside == 13) m.inside = 11;
  return m;
}
uint translucentMediumEnter(TranslucentSurfaceMaterial m) { return m.inside; }
float3 materialMediumExtinction(uint medium)
{ return medium == 7 ? 0.2 : medium == 11 ? 0.08 : medium == SURFACE_INDEX_INVALID ? 0 : 0.5; }
float3 volumeTransmittance(float3 extinction, float distance) { return exp(-extinction * distance); }
struct SceneAtmosphereFog { static float3 transmittance(VolumeArgs a, float3 p, float3 d, float t) { return 1; } };
float3 visibilityCloudTransmittance(Ray ray, float distance, uint slot) { return 1; }
float calcBt709Luminance(float3 rgb) { return dot(rgb, float3(.2126, .7152, .0722)); }

#include "training_visibility_fixture.slangh"

[shader("compute")]
[numthreads(1,1,1)]
void testThinTangency()
{
  const float3 color = float3(1.0f, 0.8f, 0.0f);
  const float3 normal = float3(0, 1, 0);
  const float3 direction = float3(1, 0, 0);
  Result[0] = float4(thinTransparentVisibilityAttenuation(1.0f, normal, direction, color), 0);
  Result[1] = float4(thinWallTransmittance(color, 1.0f, normal, direction), 0);
}

float mediumCode(uint medium) { return medium == volumeMediumUnknown ? -1.0 : medium == SURFACE_INDEX_INVALID ? 0.0 : float(medium); }
[shader("compute")]
[numthreads(1,1,1)]
void testMedium()
{
  uint origin = volumeMediumUnknown, end;
  bool tryCamera = true;
  Result[3] = 0;
  if (KnownOnly)
  {
    const Ray path = volumeNrcRay(0, ContinuationDirection, Horizon);
    uint knownMedium = CameraMedium;
    const float3 transmission = volumePathVisibility<true>(path, Endpoint, knownMedium);
    Result[0] = float4(transmission.x, mediumCode(knownMedium), 0, 0);
    return;
  }
  Ray ray = volumeNrcRay(0, SkyDirection, SkyDistance);
  float3 transmission = volumeNrcRootTransmission(ray, true, 0, true, tryCamera, origin, end);
  Result[4] = Result[3];
  float visibility;
  const float3 residual = volumeNrcSkyResidual(SkyRadiance, transmission, Prior, visibility);
  Result[0] = float4(mediumCode(origin), mediumCode(end), transmission.x, residual.x * SkyRadiance);
  ray = volumeNrcRay(0, LocalDirection, 3);
  transmission = volumeNrcRootTransmission(ray, false, 0, false, tryCamera, origin, end);
  Result[1] = float4(mediumCode(origin), mediumCode(end), transmission.x, visibility);
  origin = volumeNrcFinishRootMedium(float3(0), origin, tryCamera);
  ray = volumeNrcRay(0, ContinuationDirection, Horizon);
  transmission = volumeNrcPathTransmission(ray, Endpoint, false, 0, origin, end);
  Result[2] = float4(mediumCode(origin), mediumCode(end), transmission.x, mediumCode(volumeNrcOpticalMedium(end)));
}

#ifdef TEST_NRC_DISPATCH
// Run the production dispatch entry points with deterministic direct and
// continuation estimators so every field crossing the dispatch can be checked.
#include "rtx/pass/volumetrics/volume_nrc_observation.slangh"
import "rtx/concept/volume/volume_nrc_grid.slang";
struct RecordVolumeArgs { int2 fogSceneOrigin; float3 fogCacheCamera; uint fogCacheMaxSamples; };
struct RecordConstants { uint frameIdx; RecordVolumeArgs volumeArgs; };
static const RecordConstants recordConstants = { 17, { int2(0), float3(0), 8 } };
#define cb recordConstants
struct RAB_RandomSamplerState { uint seed, index; };
uint uintHash(uint3 key) { return key.x ^ key.y ^ key.z; }
RAB_RandomSamplerState RAB_InitRandomSampler(uint2 index, uint frame, uint pass) { return { 0xff000000u | index.x, 1 }; }
float RAB_GetNextRandom(inout RAB_RandomSamplerState random) { return float(random.index++ & 7u) / 8; }
static const uint SkySamples = 0, NrcSurfaceParams = 0, NrcSurfaceCounters = 0, NrcSurfaceRadiance = 0;
static const uint VolumeWeights = 0, VolumeEncoding = 0;
struct VolumeNrcSurfaceCache { uint params, counters, radiance; };
VolumeRadiance volumeNrcRootTarget(float3 position, uint sky, float prior, inout RAB_RandomSamplerState random,
  out uint medium, out float skyTransmission)
{
  for (uint draw = 0; draw < 2 + (random.seed & 3u); draw++) RAB_GetNextRandom(random);
  medium = random.seed % 3 == 0 ? volumeMediumUnknown : random.seed % 3 == 1 ? SURFACE_INDEX_INVALID : 7;
  skyTransmission = .5;
  VolumeRadiance radiance = {};
  radiance.moments[0] = float4(position, prior);
  return radiance;
}
VolumeNrcContinuationTarget volumeNrcTraceContinuation(float3 position, uint medium, uint sky, VolumeNrcSurfaceCache surface,
  uint weights, uint encoding, bool allowBootstrap, inout RAB_RandomSamplerState random)
{
  VolumeNrcContinuationTarget target = {};
  target.radiance = float3(position.x, 2, 3);
  target.direction = float3(1, 0, 0);
  target.surface.index = random.seed;
  target.surface.weight = float3(float(random.index), position.y, float(allowBootstrap));
  target.surface.direction = medium;
  return target;
}
RWStructuredBuffer<VolumeNrcRootRecord> Roots;
RWStructuredBuffer<VolumeNrcSkyStats> SkyStatistics;
#include "training_dispatch_fixture.slangh"
#endif

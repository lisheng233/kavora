/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/concept/ray/ray.slangh"
#include "rtx/algorithm/visibility.slangh"
#include "rtx/algorithm/air_shadow_grid.slangh"
import "rtx/algorithm/air_medium.slang";

layout(binding = AIR_SHADOW_BUILD_BINDING)
RWTexture2DArray<float2> ShadowDepth;

// A dielectric or blended sheet has depth-dependent RGB transmission. Mark
// the first such surface without closing the ray to opaque geometry behind it.
float2 directionalShadowDepths(Ray ray, float lightEnd)
{
  RayQuery<0> query = RayQuery<0>();
  query.TraceRayInline(topLevelAS, RAY_FLAG_NONE, OBJECT_MASK_OPAQUE | OBJECT_MASK_ALPHA_BLEND | OBJECT_MASK_TRANSLUCENT,
    rayToRayDesc(ray));
  float materialDepth = -floatMax;
  while (query.Proceed())
  {
    if (query.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE) continue;
    RayHitInfo hit;
    RAY_HIT_INFO_CREATE_RAY_QUERY_CANDIDATE(hit, query)
    const Surface surface = surfaces[calculateSurfaceIndex(hit)];
    if (calculateMaterialType(hit) == surfaceMaterialTypeTranslucent ||
        (!surface.isFullyOpaque && !surface.isBlendingDisabled))
    {
      materialDepth = max(materialDepth, lightEnd - hit.hitDistance);
    }
    // Terrain cutouts use the material alpha test without the primary-ray
    // alpha-coverage flag. The map and the fog connection need the same holes.
    else if ((surface.isFullyOpaque && !surface.isClipPlaneEnabled && surface.voxelCoverageLevel == 0) ||
      all(handleVisibilityVertex<visibilityModeDisableCulling | visibilityModeLeanOpaqueHits>(ray, hit, false) == 0.0f))
    {
      query.CommitNonOpaqueTriangleHit();
    }
  }
  const float opaqueDepth = query.CommittedStatus() == COMMITTED_TRIANGLE_HIT
    ? lightEnd - query.CommittedRayT() : -floatMax;
  return float2(opaqueDepth, materialDepth > opaqueDepth ? materialDepth : -floatMax);
}

groupshared uint tileMaximum;

[shader("compute")]
[numthreads(AIR_SHADOW_TILE_SIZE, AIR_SHADOW_TILE_SIZE, 1)]
void main(uint3 cell : SV_DispatchThreadID, uint index : SV_GroupIndex)
{
  if (index == 0) tileMaximum = 0;
  GroupMemoryBarrierWithGroupSync();
  const AirArgs air = cb.volumeArgs.air;
  // Border taps leave the finite projection. Such fog can query the actual scene.
  float2 depth = float2(-floatMax, floatMax);
  if (any(air.lights[cell.z].irradiance > 0) && all(cell.xy > 0) && all(cell.xy < AIR_SHADOW_RESOLUTION - 1))
  {
    const AirShadowGrid grid = AirShadowGrid(air, cell.z);
    const float3 plane = cameraGetWorldPosition(cb.camera) + grid.offset(cell.xy);
    const float2 toward = airInterval(air, plane, grid.light);
    const float2 away = airInterval(air, plane, -grid.light);
    depth = -floatMax;
    if (toward.y + away.y > 0)
    {
      Ray ray = rayCreateEmpty();
      ray.origin = plane + toward.y * grid.light;
      ray.direction = -grid.light;
      ray.tMax = toward.y + away.y;
      depth = directionalShadowDepths(ray, toward.y);
    }
  }
  ShadowDepth[cell] = depth;
  const float highest = WaveActiveMax(max(depth.x, depth.y));
  if (WaveIsFirstLane())
  {
    // Flip the IEEE sign ordering for an unsigned atomic maximum (depths are signed).
    const uint bits = asuint(highest);
    InterlockedMax(tileMaximum, bits ^ ((bits & 0x80000000u) != 0 ? 0xffffffffu : 0x80000000u));
  }
  GroupMemoryBarrierWithGroupSync();
  if (index == 0)
  {
    const uint bits = tileMaximum ^ ((tileMaximum & 0x80000000u) != 0 ? 0x80000000u : 0xffffffffu);
    const uint2 address = AirShadowGrid.tileAddress(cell.xy / AIR_SHADOW_TILE_SIZE);
    ShadowDepth[uint3(address, cell.z)] = asfloat(bits);
  }
}

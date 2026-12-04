// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
#define RAY_PIPELINE 1
#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/gbuffer/cutout_call.slangh"
#include "rtx/pass/gbuffer/gbuffer_cutout_coverage.slangh"

// A fractional cutout can share its shaded receiver with the sky only when the
// continuation is clear. Even an unresolved procedural candidate rules it out.
bool hasBackdropGeometry(RaytracingAccelerationStructure scene, uint mask, RayDesc ray)
{
  RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
  query.TraceRayInline(scene, 0, mask, ray);
  if (query.Proceed()) return true;
  return query.CommittedStatus() != COMMITTED_NOTHING;
}

[shader("callable")]
void main(inout OpticalCutoutQuery data)
{
  const Surface surface = surfaces[data.surfaceIndex];
  const OpaqueSurfaceMaterial material = reinterpret<OpaqueSurfaceMaterial>(surfaceMaterials[surface.surfaceMaterialIndex]);
  const float fraction = filteredOpticalCutoutCoverage(material, surface, data);
  data.coverage = fraction;
  if (fraction > 0.0f && fraction < 1.0f)
  {
    RayDesc ray;
    ray.Origin = data.origin;
    ray.Direction = data.direction;
    ray.TMin = 0.0f;
    ray.TMax = floatMax;
    if (hasBackdropGeometry(topLevelAS, data.orderedMask, ray) ||
        (data.unorderedMask != 0 && hasBackdropGeometry(unorderedTLAS, data.unorderedMask, ray)))
    {
      data.coverage = -1.0f;
    }
  }
}

/*
* Copyright (c) 2023-2026, NVIDIA CORPORATION. All rights reserved.
*
* Permission is hereby granted, free of charge, to any person obtaining a
* copy of this software and associated documentation files (the "Software"),
* to deal in the Software without restriction, including without limitation
* the rights to use, copy, modify, merge, publish, distribute, sublicense,
* and/or sell copies of the Software, and to permit persons to whom the
* Software is furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
* THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
* LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
* FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
* DEALINGS IN THE SOFTWARE.
*/
module translucent_interface_optics;

import "rtx/concept/surface_material/surface_material_types.slang";
import "rtx/concept/surface_material/translucent_surface_material.slang";
import "rtx/concept/surface_material/translucent_medium.slang";
import "rtx/utility/material_optics.slang";

#include "rtx/pass/common_binding_indices.h"
#include "rtx/utility/shared_constants.h"

// Interface optics shared by BSDF sampling, primary surface replacement and straight transport.
bool translucentSurfaceMaterialInteractionIsThinWalled(
  TranslucentSurfaceMaterialInteraction translucentSurfaceMaterialInteraction)
{
  return translucentSurfaceMaterialInteraction.thicknessOrMeasurementDistance < 0.0f;
}

[ForceInline]
public float translucentSurfaceMaterialInteractionGetThinWallThickness(
  TranslucentSurfaceMaterialInteraction translucentSurfaceMaterialInteraction)
{
  return -translucentSurfaceMaterialInteraction.thicknessOrMeasurementDistance;
}

public struct TranslucentInterface
{
  public uint exteriorMedium;
  public bool exiting;
  public bool thin;
  public float eta;
  public float baseReflectivity;
};

struct RelativeTranslucentOptics
{
  float ratio;
  float baseReflectivity;
};

[ForceInline]
RelativeTranslucentOptics relativeTranslucentOptics(TranslucentSurfaceMaterialInteraction material, uint exteriorMedium,
  uint waterMediumMaterialIndex, StructuredBuffer<MemoryPolymorphicSurfaceMaterial> surfaceMaterials)
{
  float exteriorIor = materialIoRVacuum;
  if (isWaterMedium(exteriorMedium, waterMediumMaterialIndex))
  {
    exteriorIor = translucentSurfaceMaterialCreate(surfaceMaterials[exteriorMedium]).refractiveIndex;
  }
  RelativeTranslucentOptics optics;
  optics.ratio = exteriorIor / material.refractiveIndex;
  optics.baseReflectivity = material.baseReflectivity;
  if (exteriorIor != materialIoRVacuum)
  {
    const float vacuumRatio = (material.refractiveIndex - 1.0f) / (material.refractiveIndex + 1.0f);
    const float vacuumReflectivity = vacuumRatio * vacuumRatio;
    optics.baseReflectivity = clamp(translucentInterfaceReflectivity(
      optics.baseReflectivity, optics.ratio, vacuumReflectivity), 0.0f, 1.0f);
  }
  return optics;
}

// Thick faces delimit their material and their declared exterior. Thin sheets keep the incident medium.
[ForceInline]
public TranslucentInterface translucentInterface(TranslucentSurfaceMaterialInteraction material, uint medium,
  uint waterMediumMaterialIndex, StructuredBuffer<MemoryPolymorphicSurfaceMaterial> surfaceMaterials)
{
  TranslucentInterface boundary;
  boundary.thin = translucentSurfaceMaterialInteractionIsThinWalled(material);
  boundary.exteriorMedium = translucentExteriorMedium(material.flags, waterMediumMaterialIndex);
  boundary.exiting = !boundary.thin && medium != SURFACE_INDEX_INVALID && medium != boundary.exteriorMedium;

  const uint exteriorMedium = boundary.thin ? medium : boundary.exteriorMedium;
  const RelativeTranslucentOptics optics = relativeTranslucentOptics(material, exteriorMedium, waterMediumMaterialIndex, surfaceMaterials);
  boundary.eta = translucentInterfaceEta(optics.ratio, boundary.exiting);
  boundary.baseReflectivity = optics.baseReflectivity;
  return boundary;
}

[ForceInline]
public uint translucentTransmittedMedium(TranslucentSurfaceMaterialInteraction material, TranslucentInterface boundary,
  uint waterMediumMaterialIndex)
{
  return boundary.exiting ? boundary.exteriorMedium : translucentInteriorMedium(material, waterMediumMaterialIndex);
}

public struct StraightTranslucentMedia
{
  public uint incident;
  public uint transmitted;
};

[ForceInline]
public StraightTranslucentMedia straightTranslucentMedia(TranslucentSurfaceMaterialInteraction material,
  bool frontHit, uint waterMediumMaterialIndex)
{
  const uint interior = translucentInteriorMedium(material, waterMediumMaterialIndex);
  const uint exterior = translucentExteriorMedium(material.flags, waterMediumMaterialIndex);
  return { frontHit ? exterior : interior, frontHit ? interior : exterior };
}

[ForceInline]
public float3 straightTranslucentTransmittance(TranslucentSurfaceMaterialInteraction material,
  float3 geometryNormal, float3 rayDirection, uint waterMediumMaterialIndex,
  StructuredBuffer<MemoryPolymorphicSurfaceMaterial> surfaceMaterials)
{
  if (translucentSurfaceMaterialInteractionIsThinWalled(material))
  {
    return thinWallTransmittance(material.transmittanceColor,
      translucentSurfaceMaterialInteractionGetThinWallThickness(material), geometryNormal, rayDirection);
  }
  const uint exteriorMedium = translucentExteriorMedium(material.flags, waterMediumMaterialIndex);
  const RelativeTranslucentOptics optics = relativeTranslucentOptics(material, exteriorMedium, waterMediumMaterialIndex, surfaceMaterials);
  const float cosine = abs(dot(geometryNormal, rayDirection));
  // A straight connection uses reciprocal geometric Fresnel in both directions.
  return 1.0f - evalTranslucentSchlickFresnel(optics.baseReflectivity, cosine);
}

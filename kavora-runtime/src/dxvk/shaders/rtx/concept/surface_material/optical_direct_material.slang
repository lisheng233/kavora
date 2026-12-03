// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors.
// SPDX-License-Identifier: MIT
module optical_direct_material;

#include "rtx/pass/instance_definitions.h"

import "rtx/concept/surface_material/surface_material_types.slang";
import "rtx/utility/atlas_coordinates.slang";

// Scalar members keep the storage-buffer stride at five 32-bit words.
public struct OpticalDirectCoordinates
{
  public uint surfaceIndex;
  public float u;
  public float v;
  public uint boundsLo;
  public uint boundsHi;

  public static OpticalDirectCoordinates create(uint surfaceIndex, float2 uv, float4 bounds)
  {
    const uint2 packedBounds = asuint(packAtlasBounds(bounds));
    return { surfaceIndex, uv.x, uv.y, packedBounds.x, packedBounds.y };
  }

  public float4 textureCoordinates()
  {
    return float4(u, v, asfloat(boundsLo), asfloat(boundsHi));
  }
};

// Endpoint shading and intersections already have separate GBuffer slots.
// The pair stores the companion's BSDF and visibility flags and the reflected shadow offset.
public struct OpticalDirectMaterial
{
  public uint4 words;
  // Bits 24 and 25 carry the opaque height and thin-film flags.
  // Player instance mask bits 6 and 7 occupy bits 26 and 27. Paired receivers exclude viewmodels.
  static const uint materialDataMask = 0x0300ffffu;
  static const uint playerMaskShift = 20;
  static const uint companionPom = 1u << 28;
  static const uint reflected = 1u << 30;
  static const uint transmitted = 1u << 31;

  public bool complete() { return (words.x & (reflected | transmitted)) == (reflected | transmitted); }

  [mutating] public void setReceiver(bool transmission, float shadowOffset)
  {
    words.x |= transmission ? transmitted : reflected;
    if (!transmission)
    {
      words.y = (words.y & 0xffffu) | (f32tof16(shadowOffset) << 16);
    }
  }

  [mutating] public void setOther(uint opaqueData, PolymorphicSurfaceMaterialInteraction material, uint8_t objectMask, bool usesPom)
  {
    // The ordinary opaque layout uses bits 16..23 for emission. PSR has already integrated emission.
    words.x = (words.x & (reflected | transmitted)) | (opaqueData & materialDataMask) | (uint(material.bdata1) << 16) |
      (uint(objectMask & OBJECT_MASK_ALL_PLAYER_MODEL) << playerMaskShift) | (usesPom ? companionPom : 0u);
    words.y = (words.y & 0xffff0000u) | f32tof16(material.fdata5);
    words.zw = uint2(material.i32data0, material.i32data1);
  }

  public uint opaqueData() { return words.x & materialDataMask; }
  public uint8_t otherObjectMask() { return uint8_t((words.x >> playerMaskShift) & OBJECT_MASK_ALL_PLAYER_MODEL); }
  public bool otherUsesPom() { return (words.x & companionPom) != 0; }
  public float reflectionShadowOffset() { return f16tof32(words.y >> 16); }

  public void restoreSubsurface(inout PolymorphicSurfaceMaterialInteraction material)
  {
    material.fdata5 = f16tof32(words.y & 0xffffu);
    material.bdata1 = uint8_t(words.x >> 16);
    material.bdata2 = 0;
    material.i32data0 = words.z;
    material.i32data1 = words.w;
  }
};

// Successive users of the same four compact GBuffer words. The position is consumed
// before SDK inference. Only a resolved outgoing radiance can be read by Composite.
public struct OpticalIndirectReceiver
{
  public static uint4 surface(float3 position, float3 specular, float roughness)
  {
    const uint4 material = uint4(round(saturate(float4(specular, roughness)) * 255.0f));
    return material.w != 0u
      ? uint4(asuint(position), material.x | (material.y << 8) | (material.z << 16) | (material.w << 24))
      : uint4(0);
  }

  public static uint4 query(uint index, float3 reflectance, float selectedPdf)
  {
    // The selected PDF already comes from an R16F attachment.
    return uint4(index, f32tof16(reflectance.x) | (f32tof16(reflectance.y) << 16),
      f32tof16(reflectance.z) | (f32tof16(selectedPdf) << 16), 2u);
  }

  public static float3 reflectance(uint4 query)
  {
    return float3(f16tof32(query.y & 0xffffu), f16tof32(query.y >> 16), f16tof32(query.z & 0xffffu));
  }

  public static uint4 resolved(float3 radiance) { return uint4(asuint(radiance), 1u); }
  public static bool queued(uint4 record) { return record.w == 2u; }
  public static float selectedPdf(uint4 record) { return f16tof32(record.z >> 16); }
  public static bool hasRadiance(uint4 record) { return record.w == 1u; }
};

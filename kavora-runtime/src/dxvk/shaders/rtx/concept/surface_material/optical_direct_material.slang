// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors.
// SPDX-License-Identifier: MIT
module optical_direct_material;

import "rtx/concept/surface_material/surface_material_types.slang";

// Albedo, F0, roughness, normals and ray intersections already have a slot per endpoint.
// Only the other endpoint's BSDF payload and the reflected shadow offset are missing.
public struct OpticalDirectMaterial
{
  public uint4 words;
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

  [mutating] public void setOther(uint opaqueData, PolymorphicSurfaceMaterialInteraction material)
  {
    // The ordinary opaque layout uses bits 16..23 for emission. PSR has already integrated emission.
    words.x = (words.x & (reflected | transmitted)) | (opaqueData & 0x3f00ffffu) | (uint(material.bdata1) << 16);
    words.y = (words.y & 0xffff0000u) | f32tof16(material.fdata5);
    words.zw = uint2(material.i32data0, material.i32data1);
  }

  public uint opaqueData() { return words.x & 0x3f00ffffu; }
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

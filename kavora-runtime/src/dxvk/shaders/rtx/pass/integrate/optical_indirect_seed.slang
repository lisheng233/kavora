// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors.
// SPDX-License-Identifier: MIT
module optical_indirect_seed;

// PSR records the incident medium and NRC receiver state before Direct writes the sampled ray.
// Scalar members give the storage buffer the same stride on the host and in every shader variant.
public struct OpticalIndirectSeed
{
  public float originX;
  public float originY;
  public float originZ;
  public uint packedDirection;
  public uint packedThroughputXY;
  public uint packedThroughputZCone;
  public uint mediumState;
  public uint packedFlagsRoughness; // Geometry flags in the high half and roughness in the low half.
  public uint packedPdfNrcSpread;  // NRC spread in the high half and PDF with the opacity flag in the low half.
  public uint packedCellNrcFlags;  // NEE cell in the high half and NRC path flags in the low half.
};

// A sky miss has distance zero, so the lobe must survive an FP16 round trip at either signed zero.
public float encodeOpticalHitDistance(float distance, bool diffuse)
{
  return asfloat((asuint(distance) & 0x7fffffffu) | (diffuse ? 0x80000000u : 0u));
}

public bool opticalHitIsDiffuse(float distance)
{
  return (asuint(distance) & 0x80000000u) != 0u;
}

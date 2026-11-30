/* SPDX-License-Identifier: MIT */
#include "rtx/pass/volumetrics/air_shadow.h"

layout(binding = AIR_SHADOW_REDUCE_SOURCE_BINDING)
Texture2DArray<float2> SourceDepth;
layout(binding = AIR_SHADOW_REDUCE_MIP1_BINDING)
RWTexture2DArray<float2> Mip1;
layout(binding = AIR_SHADOW_REDUCE_MIP2_BINDING)
RWTexture2DArray<float2> Mip2;
layout(binding = AIR_SHADOW_REDUCE_MIP3_BINDING)
RWTexture2DArray<float2> Mip3;
layout(binding = AIR_SHADOW_REDUCE_MIP4_BINDING)
RWTexture2DArray<float2> Mip4;

groupshared float2 Tile[8][8];

float2 extrema(float2 a, float2 b, float2 c, float2 d)
{
  return float2(min(min(a.x, b.x), min(c.x, d.x)), max(max(a.y, b.y), max(c.y, d.y)));
}

float2 reduceTile(uint2 xy, uint stride)
{
  return extrema(Tile[xy.y][xy.x], Tile[xy.y][xy.x + stride],
    Tile[xy.y + stride][xy.x], Tile[xy.y + stride][xy.x + stride]);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void main(uint3 cell : SV_DispatchThreadID, uint3 local : SV_GroupThreadID)
{
  const uint2 parent = 2 * cell.xy;
  const float2 a = SourceDepth.Load(int4(parent, cell.z, 0));
  const float2 b = SourceDepth.Load(int4(parent + uint2(1, 0), cell.z, 0));
  const float2 c = SourceDepth.Load(int4(parent + uint2(0, 1), cell.z, 0));
  const float2 d = SourceDepth.Load(int4(parent + uint2(1, 1), cell.z, 0));
  const float2 bounds = extrema(a, b, c, d);
  Mip1[cell] = bounds;
  Tile[local.y][local.x] = bounds;
  GroupMemoryBarrierWithGroupSync();
  if (all((local.xy & 1) == 0))
  {
    const float2 reduced = reduceTile(local.xy, 1);
    Tile[local.y][local.x] = reduced;
    Mip2[uint3(cell.xy >> 1, cell.z)] = reduced;
  }
  GroupMemoryBarrierWithGroupSync();
  if (all((local.xy & 3) == 0))
  {
    const float2 reduced = reduceTile(local.xy, 2);
    Tile[local.y][local.x] = reduced;
    Mip3[uint3(cell.xy >> 2, cell.z)] = reduced;
  }
  GroupMemoryBarrierWithGroupSync();
  if (all(local.xy == 0))
  {
    Mip4[uint3(cell.xy >> 3, cell.z)] = reduceTile(local.xy, 4);
  }
}

// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
import "rtx/utility/atlas_coordinates.slang";

StructuredBuffer<float4> Inputs;
RWStructuredBuffer<float4> Results;

[shader("compute")]
[numthreads(1, 1, 1)]
void atlasOpticalFilter(uint index : SV_DispatchThreadID)
{
  const float4 derivatives = Inputs[2 * index];
  const AtlasOpticalFilter filter = createAtlasOpticalFilter(derivatives.xy, derivatives.zw, Inputs[2 * index + 1].x);
  float integral = 0.f;
  for (uint tap = 0; tap < filter.count; ++tap)
  {
    integral += 7.25f / filter.count;
  }
  Results[3 * index] = float4(filter.count, filter.width, integral, 0.f);
  Results[3 * index + 1] = float4(filter.offset(0), filter.offset(1));
  Results[3 * index + 2] = float4(filter.offset(2), filter.offset(3));
}

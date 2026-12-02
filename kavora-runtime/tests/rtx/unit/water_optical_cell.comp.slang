// SPDX-License-Identifier: MIT
import "rtx/pass/gbuffer/gbuffer_water_optical_cell.slang";

StructuredBuffer<float4> inputs;
RWStructuredBuffer<float4> output;

void writeRoots(uint i, WaterCellRoots roots)
{
  output[2*i] = float4(roots.first, roots.second);
  output[2*i+1] = float4(roots.count, 0, 0, 0);
}

[shader("compute")]
[numthreads(1,1,1)]
void bilinear(uint i : SV_DispatchThreadID)
{
  const uint p = i * 4;
  WaterCellRoots roots = inverseWaterBilinear(inputs[p].xy, inputs[p+1].xy, inputs[p+2].xy, inputs[p+3].xy);
  roots.orderFrom(inputs[p].zw);
  writeRoots(i, roots);
}

[shader("compute")]
[numthreads(1,1,1)]
void optical(uint i : SV_DispatchThreadID)
{
  const uint p = i * 8;
  const WaterNormalPatch patch = { inputs[p].xyz, inputs[p+1].xyz, inputs[p+2].xyz, inputs[p+3].xyz };
  const float4 settings = inputs[p+7];
  writeRoots(i, waterOpticalCellRoots(patch, settings.xy, inputs[p+4].xyz,
    inputs[p+5].xyz, inputs[p+6].xyz, settings.z != 0.0f));
}

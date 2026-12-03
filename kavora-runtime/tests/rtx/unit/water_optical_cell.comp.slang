// SPDX-License-Identifier: MIT
import "rtx/pass/gbuffer/gbuffer_water_optical_cell.slang";
import "rtx/concept/ray/ray_differentials.slang";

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
void coverage(uint i : SV_DispatchThreadID)
{
  const float4 sample = inputs[i];
  const uint4 bits = uint4(1, 2, 4, 8);
  const bool4 visible = (uint(sample.z) & bits) != 0;
  const bool4 dominant = (uint(sample.w) & bits) != 0;
  output[2*i] = float4(waterReceiverOwnsFootprint(sample.xy, visible, dominant) ? 1.0f : 0.0f, 0, 0, 0);
}

[shader("compute")]
[numthreads(1,1,1)]
void cloudDepth(uint i : SV_DispatchThreadID)
{
  const float4 sample = inputs[i];
  const bool4 covered = (uint(sample.z) & uint4(1, 2, 4, 8)) != 0;
  output[2*i] = float4(waterCloudDepthInFootprint(covered, float4(400, 900, 3200, 6100),
    sample.x, sample.y) ? 1.0f : 0.0f, 0, 0, 0);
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

[shader("compute")]
[numthreads(1,1,1)]
void planes(uint i : SV_DispatchThreadID)
{
  const uint p = i * 7;
  const float3x4 transform = float3x4(inputs[p], inputs[p+1], inputs[p+2]);
  const float3 a = inputs[p+3].xyz, b = inputs[p+4].xyz, c = inputs[p+5].xyz;
  const float4 settings = inputs[p+6];
  const float3 ab = mul(transform, float4(b-a, 0.0f));
  const float3 ac = mul(transform, float4(c-a, 0.0f));
  const bool zUp = settings.z != 0.0f;
  const uint plane = horizontalOpticalPlane(transform, a, ab, ac, zUp);
  const float3 hit = a * (1.0f - settings.x - settings.y) + b * settings.x + c * settings.y;
  const float3 worldHit = mul(transform, float4(hit, 1));
  output[2*i] = asfloat(uint4(plane, packOpticalPlaneHeight(zUp ? worldHit.z : worldHit.y),
    packOpticalPlaneHeight(settings.w), 0));
}

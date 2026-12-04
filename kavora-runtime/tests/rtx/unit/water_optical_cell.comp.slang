// SPDX-License-Identifier: MIT
import "rtx/pass/gbuffer/gbuffer_water_optical_cell.slang";
import "rtx/pass/gbuffer/gbuffer_cutout_coverage_domain.slang";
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
void cutoutDomain(uint i : SV_DispatchThreadID)
{
  const uint p = i * 15;
  const float4x4 projection = float4x4(inputs[p], inputs[p+1], inputs[p+2], inputs[p+3]);
  const float4x4 jittered = float4x4(inputs[p+4], inputs[p+5], inputs[p+6], inputs[p+7]);
  const float4x4 inverseJittered = float4x4(inputs[p+8], inputs[p+9], inputs[p+10], inputs[p+11]);
  const float4 settings = inputs[p+12];
  const float4 hitAndDx = inputs[p+13];
  const float2 dy = inputs[p+14].xy;
  float2 jitter;
  const bool valid = opticalCutoutRayJitter(projection, jittered, inverseJittered, uint2(settings.xy), jitter);
  const float2 center = opticalCutoutPixelCenter(hitAndDx.xy, hitAndDx.zw, dy, jitter);
  output[2*i] = float4(jitter, float(valid), 0);
  output[2*i+1] = float4(center, opticalCutoutTapOffset(uint(settings.z), jitter, settings.w != 0.0f));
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

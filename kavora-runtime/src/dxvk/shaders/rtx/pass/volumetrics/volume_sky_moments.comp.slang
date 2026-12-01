/* SPDX-License-Identifier: MIT */

#include "rtx/concept/light/spherical_harmonics.slangh"
#include "rtx/pass/volumetrics/volume_sky_sampling.h"

layout(rgba32f, binding = VOLUME_SKY_SAMPLES_BINDING)
RWTexture2D<float4> VolumeSkySamples;

static const uint kLaneCount = 128;
groupshared float4 skySH[3][kLaneCount];

[shader("compute")]
[numthreads(kLaneCount, 1, 1)]
void main(uint lane : SV_GroupIndex)
{
  // Use the same discrete distribution that the transport sampler draws from.
  float4 moments[3] = { float4(0), float4(0), float4(0) };
  for (uint sample = lane; sample < VOLUME_SKY_SAMPLE_COUNT; sample += kLaneCount)
  {
    const float4 basis = SphericalHarmonic::create().evalShBasis(VolumeSkySamples[uint2(sample, 0)].xyz);
    const float3 rgb = VolumeSkySamples[uint2(sample, 1)].rgb;
    [unroll]
    for (uint c = 0; c < 3; c++) moments[c] += basis * rgb[c];
  }
  [unroll]
  for (uint c = 0; c < 3; c++) skySH[c][lane] = moments[c];
  GroupMemoryBarrierWithGroupSync();
  for (uint stride = kLaneCount / 2; stride > 0; stride >>= 1)
  {
    if (lane < stride)
    {
      [unroll]
      for (uint c = 0; c < 3; c++) skySH[c][lane] += skySH[c][lane + stride];
    }
    GroupMemoryBarrierWithGroupSync();
  }
  if (lane == 0)
  {
    [unroll]
    for (uint c = 0; c < 3; c++)
    {
      moments[c] = skySH[c][0] / float(VOLUME_SKY_SAMPLE_COUNT);
      VolumeSkySamples[uint2(VOLUME_SKY_RGB_MOMENTS_BEGIN + c, VOLUME_SKY_MOMENTS_ROW)] = moments[c];
    }
    float4 y;
    [unroll]
    for (uint band = 0; band < 4; band++)
      y[band] = rgbToYCoCg(float3(moments[0][band], moments[1][band], moments[2][band])).x;
    const float3 dc = float3(moments[0].w, moments[1].w, moments[2].w) / SH_C0;
    VolumeSkySamples[uint2(0, VOLUME_SKY_MOMENTS_ROW)] = y;
    VolumeSkySamples[uint2(1, VOLUME_SKY_MOMENTS_ROW)] = float4(rgbToYCoCg(dc).yz, 0, 0);
  }
}

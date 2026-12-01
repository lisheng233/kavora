/* SPDX-License-Identifier: MIT */

#include "rtx/concept/light/spherical_harmonics.slangh"
#include "rtx/pass/volumetrics/volume_sky_sampling.h"

layout(rgba32f, binding = VOLUME_SKY_SAMPLES_BINDING)
RWTexture2D<float4> VolumeSkySamples;

static const uint kLaneCount = 128;
groupshared float4 skyY[kLaneCount];
groupshared float2 skyCoCg[kLaneCount];

[shader("compute")]
[numthreads(kLaneCount, 1, 1)]
void main(uint lane : SV_GroupIndex)
{
  // Use the same discrete distribution that the transport sampler draws from.
  SphericalHarmonic moments = SphericalHarmonic::create();
  for (uint sample = lane; sample < VOLUME_SKY_SAMPLE_COUNT; sample += kLaneCount)
  {
    moments.addRadiance(VolumeSkySamples[uint2(sample, 1)].rgb, VolumeSkySamples[uint2(sample, 0)].xyz);
  }
  skyY[lane] = moments.getY();
  skyCoCg[lane] = moments.getCoCg();
  GroupMemoryBarrierWithGroupSync();
  for (uint stride = kLaneCount / 2; stride > 0; stride >>= 1)
  {
    if (lane < stride)
    {
      skyY[lane] += skyY[lane + stride];
      skyCoCg[lane] += skyCoCg[lane + stride];
    }
    GroupMemoryBarrierWithGroupSync();
  }
  if (lane == 0)
  {
    VolumeSkySamples[uint2(0, VOLUME_SKY_MOMENTS_ROW)] = skyY[0] / float(VOLUME_SKY_SAMPLE_COUNT);
    VolumeSkySamples[uint2(1, VOLUME_SKY_MOMENTS_ROW)] = float4(skyCoCg[0] / float(VOLUME_SKY_SAMPLE_COUNT), 0, 0);
  }
}

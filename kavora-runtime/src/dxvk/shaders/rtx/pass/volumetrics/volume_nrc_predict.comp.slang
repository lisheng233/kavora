/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
#include "rtx/algorithm/volume_nrc_inference.slangh"
import "rtx/concept/volume/volume_nrc_grid.slang";

layout(binding = VOLUME_NRC_WEIGHTS_BINDING)
ByteAddressBuffer Weights;
layout(binding = VOLUME_NRC_ENCODING_BINDING)
Sampler3D<float2> Encoding;
layout(rgba16f, binding = VOLUME_NRC_RADIANCE_BINDING)
RWTexture3D<float4> Radiance;

[shader("compute")]
[numthreads(8, 4, 2)]
void main(uint3 probe : SV_DispatchThreadID)
{
  const uint level = probe.x / uint(volumeNrcProbeCount.x);
  const uint3 levelProbe = uint3(probe.x % uint(volumeNrcProbeCount.x), probe.yz);
  const int3 brick = int3(levelProbe / VOLUME_NRC_SAMPLES_PER_AXIS);
  const VolumeNrcGrid grid = VolumeNrcGrid(level, cb.volumeArgs.fogSceneOrigin,
    cb.volumeArgs.fogCacheCamera);
  const float3 offset = (float3(levelProbe % VOLUME_NRC_SAMPLES_PER_AXIS) + 0.5f) / VOLUME_NRC_SAMPLES_PER_AXIS;
  const float3 position = grid.position(brick, offset);
  const VolumeRadiance incident = volumeNrcIncident(Weights, Encoding, cb.volumeArgs, position);
  [unroll]
  for (uint c = 0; c < 3; c++)
  {
    Radiance[probe + uint3(0, 0, c * volumeNrcProbeCount.z)] = incident.moments[c];
  }
}

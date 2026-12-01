/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
import "rtx/concept/volume/volume_nrc_grid.slang";
import "rtx/algorithm/volume_nrc_model.slang";

layout(binding = VOLUME_NRC_WEIGHTS_BINDING)
ByteAddressBuffer Weights;
layout(rgba16f, binding = VOLUME_NRC_RADIANCE_Y_BINDING)
RWTexture3D<float4> RadianceY;
layout(rg16f, binding = VOLUME_NRC_RADIANCE_COCG_BINDING)
RWTexture3D<float2> RadianceCoCg;

[shader("compute")]
[numthreads(8, 4, 2)]
void main(uint3 probe : SV_DispatchThreadID)
{
  const uint level = probe.x / uint(volumeNrcProbeCount.x);
  const uint3 levelProbe = uint3(probe.x % uint(volumeNrcProbeCount.x), probe.yz);
  const int3 brick = int3(levelProbe / VOLUME_NRC_SAMPLES_PER_AXIS);
  const VolumeNrcGrid grid = VolumeNrcGrid(level, cb.volumeArgs.fogSceneOrigin,
    cb.volumeArgs.fogCacheCamera);
  const uint index = grid.modelIndex(grid.worldBase + brick);
  const float3 offset = (float3(levelProbe % VOLUME_NRC_SAMPLES_PER_AXIS) + 0.5f) / VOLUME_NRC_SAMPLES_PER_AXIS;
  float4 radianceY;
  float2 radianceCoCg;
  predictVolumeRadiance(Weights, index, offset, radianceY, radianceCoCg);
  RadianceY[probe] = clamp(radianceY, -65504.0f, 65504.0f);
  RadianceCoCg[probe] = clamp(radianceCoCg, -65504.0f, 65504.0f);
}

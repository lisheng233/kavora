/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
import "rtx/concept/volume/volume_nrc_grid.slang";
import "rtx/algorithm/volume_nrc_network.slang";

layout(binding = VOLUME_NRC_FEATURES_BINDING)
StructuredBuffer<VolumeNrcFeature> Features;
layout(rg16f, binding = VOLUME_NRC_ENCODING_BINDING)
RWTexture3D<float2> Encoding;

[shader("compute")]
[numthreads(8, 4, 2)]
void main(uint3 task : SV_DispatchThreadID)
{
  const uint level = task.x / VOLUME_NRC_BRICKS_X;
  const int3 cell = int3(task.x % VOLUME_NRC_BRICKS_X, task.yz);
  const VolumeNrcGrid grid = VolumeNrcGrid(level, cb.volumeArgs.fogSceneOrigin, cb.volumeArgs.fogCacheCamera);
  const int3 key = grid.worldBase + cell;
  const VolumeNrcFeature feature = Features[grid.modelIndex(key)];
  Encoding[task] = all(feature.key == key) ? feature.value : float2(0);
}

/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc_observation.slangh"
#include "rtx/utility/packing.slangh"
#include "rtx/utility/common.slangh"
#include "nrc/Include/NrcHelpers.hlsli"
import "rtx/algorithm/volume_nrc_network.slang";

layout(binding = VOLUME_NRC_OBSERVATIONS_BINDING)
StructuredBuffer<VolumeNrcObservation> Observations;
layout(binding = VOLUME_NRC_SURFACE_RADIANCE_BINDING)
StructuredBuffer<float3> SurfaceRadiance;
layout(binding = VOLUME_NRC_FEATURES_BINDING)
StructuredBuffer<VolumeNrcFeature> Features;
layout(binding = VOLUME_NRC_PARAMETERS_BINDING)
StructuredBuffer<float4> Parameters;
layout(binding = VOLUME_NRC_GRADIENTS_BINDING)
RWStructuredBuffer<int> Gradients;

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint index : SV_DispatchThreadID)
{
  const VolumeNrcObservation observation = Observations[index];
  if (!observation.active)
  {
    return;
  }

  VolumeRadiance radiance = observation.radiance;
  if (observation.surfaceQuery != 0xffffffffu)
  {
    const float3 outgoing = NrcUnpackQueryRadiance(cb.nrcArgs.nrcConstants, SurfaceRadiance[observation.surfaceQuery]);
    radiance.addRadiance(sanitize(outgoing * observation.surfaceWeight, float3(0)),
      snorm2x16ToSphereDirection(observation.surfaceDirection));
  }
  trainVolumeRadiance(VolumeNrcEncoding(cb.volumeArgs, Features, observation.position), Parameters, radiance, Gradients);
}

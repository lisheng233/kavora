// SPDX-License-Identifier: MIT
#pragma once

#ifdef __cplusplus
#include "cpu_gpu_compat.h"
namespace dxvk {
#endif

// The HG convolution scales degree one by g and preserves degree zero.
inline float4 volumePhaseBasis(float3 direction, float g)
{
  const float c0 = 0.28209479177387814f;
  const float c1 = 0.48860251190291992f;
  return float4(c1 * g * direction.x, c1 * g * direction.y, c1 * g * direction.z, c0);
}

inline float3 evaluateVolumeMoments(float4 red, float4 green, float4 blue, float4 phase)
{
  return float3(max(0.0f, dot(red, phase)), max(0.0f, dot(green, phase)), max(0.0f, dot(blue, phase)));
}

#ifdef __cplusplus
}
#include "cpu_gpu_compat_undef.h"
#endif

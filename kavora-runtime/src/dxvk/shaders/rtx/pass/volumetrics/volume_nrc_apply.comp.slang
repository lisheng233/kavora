/* SPDX-License-Identifier: MIT */
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/volumetrics/volume_nrc.h"
import "rtx/concept/volume/volume_nrc_grid.slang";
import "rtx/algorithm/volume_nrc_network.slang";

layout(binding = VOLUME_NRC_FEATURES_BINDING)
RWStructuredBuffer<VolumeNrcFeature> Features;
layout(binding = VOLUME_NRC_PARAMETERS_BINDING)
RWStructuredBuffer<float4> Parameters;
layout(binding = VOLUME_NRC_GRADIENTS_BINDING)
StructuredBuffer<int> Gradients;
layout(binding = VOLUME_NRC_WEIGHTS_BINDING)
RWByteAddressBuffer Weights;
layout(rg16f, binding = VOLUME_NRC_ENCODING_BINDING)
RWTexture3D<float2> Encoding;

float updateParameter(uint row, uint column, float inverseSamples)
{
  const uint index = row * (VOLUME_NRC_WIDTH + 1) + column;
  float4 state = Parameters[index];
  const float value = nrcParameterValue(state, row, column);
  const float gradient = nrcFloatGradient(Gradients[index]) * inverseSamples;
  state.y = lerp(gradient, state.y, 0.9f);
  state.z = lerp(gradient * gradient, state.z, 0.99f);
  state.w = min(state.w + 1.0f, 1024.0f);
  const float mean = state.y / (1.0f - pow(0.9f, state.w));
  const float squareMean = state.z / (1.0f - pow(0.99f, state.w));
  state.x = value - 0.005f * mean / (sqrt(squareMean) + 1e-6f);
  Parameters[index] = state;
  return state.x;
}

void publishRows(uint pair)
{
  const float inverseSamples = rcp(float(max(1, Gradients[VOLUME_NRC_PARAMETER_COUNT])));
  const uint biasBase = 2 * VOLUME_NRC_TENSOR_MATRIX_BYTES;
  float2 biases = 0;
  [unroll]
  for (uint lane = 0; lane < 2; lane++)
  {
    const uint row = 2 * pair + lane;
    [unroll]
    for (uint column = 0; column < VOLUME_NRC_WIDTH; column += 2)
    {
      float2 value = 0;
      if (row < VOLUME_NRC_PARAMETER_ROWS)
      {
        value.x = updateParameter(row, column, inverseSamples);
        value.y = updateParameter(row, column + 1, inverseSamples);
      }
      Weights.Store(row * VOLUME_NRC_TENSOR_ROW_BYTES + 2 * column, packHalf2x16(value));
    }
    if (row < VOLUME_NRC_PARAMETER_ROWS)
    {
      biases[lane] = updateParameter(row, VOLUME_NRC_WIDTH, inverseSamples);
    }
  }
  Weights.Store(biasBase + 4 * pair, packHalf2x16(biases));
}

[shader("compute")]
[numthreads(8, 4, 2)]
void main(uint3 task : SV_DispatchThreadID)
{
  // The first eight invocations publish both matrices and their biases.
  if (task.y == 0 && task.z == 0 && task.x < VOLUME_NRC_WIDTH)
  {
    publishRows(task.x);
  }

  const uint level = task.x / VOLUME_NRC_BRICKS_X;
  const int3 cell = int3(task.x % VOLUME_NRC_BRICKS_X, task.yz);
  const VolumeNrcGrid grid = VolumeNrcGrid(level, cb.volumeArgs.fogSceneOrigin, cb.volumeArgs.fogCacheCamera);
  const int3 key = grid.worldBase + cell;
  const uint index = grid.modelIndex(key);
  const uint base = VOLUME_NRC_GRADIENT_FEATURE_BASE + 3 * index;
  const float weight = nrcFloatGradient(Gradients[base + 2]);
  VolumeNrcFeature feature = Features[index];
  if (any(feature.key != key))
  {
    feature = {};
    feature.key = key;
  }
  if (weight > 0)
  {
    const float2 gradient = float2(nrcFloatGradient(Gradients[base]), nrcFloatGradient(Gradients[base + 1]));
    feature.value = clamp(feature.value - 0.02f * gradient / max(weight, 1.0f), -8.0f, 8.0f);
    feature.count = 1;
  }
  Features[index] = feature;
  Encoding[task] = feature.value;
}

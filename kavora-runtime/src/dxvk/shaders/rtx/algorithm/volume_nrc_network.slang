/* SPDX-License-Identifier: MIT */
module volume_nrc_network;

import "rtx/concept/volume/volume_nrc_grid.slang";
import "rtx/pass/volume_parameters.slang";
#include "rtx/pass/volumetrics/volume_nrc.h"

public struct VolumeNrcFeature
{
  public int3 key;
  public uint count;
  public float2 value;
};

public struct VolumeNrcEncoding
{
  uint indices[VOLUME_NRC_LEVELS * 8];
  float weights[VOLUME_NRC_LEVELS * 8];
  public float values[VOLUME_NRC_WIDTH];

  public __init(VolumeArgs args, StructuredBuffer<VolumeNrcFeature> features, float3 position)
  {
    [unroll]
    for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
    {
      const VolumeNrcGrid grid = VolumeNrcGrid(level, args.fogSceneOrigin, args.fogCacheCamera);
      const float3 cell = (position - grid.sceneBase) / grid.brickSize;
      const float3 edge = min(cell, float3(volumeNrcBrickCount) - cell);
      const float fade = saturate(min(edge.x, min(edge.y, edge.z)));
      const float3 centre = clamp(cell - 0.5f, 0.0f, float3(volumeNrcBrickCount) - 1.0f);
      const int3 low = int3(floor(centre));
      const float3 t = frac(centre);
      float2 latent = 0;
      [unroll]
      for (uint corner = 0; corner < 8; corner++)
      {
        const int3 high = int3(corner & 1, (corner >> 1) & 1, corner >> 2);
        const int3 key = grid.worldBase + min(low + high, volumeNrcBrickCount - 1);
        const uint index = grid.modelIndex(key);
        const float3 w = select(high != 0, t, 1.0f - t);
        const float weight = fade * w.x * w.y * w.z;
        const VolumeNrcFeature value = features[index];
        const uint cornerIndex = 8 * level + corner;
        indices[cornerIndex] = index;
        weights[cornerIndex] = weight;
        if (value.count && all(value.key == key))
        {
          latent += weight * value.value;
        }
      }
      values[2 * level] = latent.x;
      values[2 * level + 1] = latent.y;
    }
    values[6] = clamp((dot(position, args.sceneUpDirection) - args.heightFogBaseHeight) / 32.0f, -1.0f, 1.0f);
    values[7] = 0;
  }

  public void backward(float partials[VOLUME_NRC_WIDTH], RWStructuredBuffer<int> gradients)
  {
    [unroll]
    for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
    {
      [unroll]
      for (uint corner = 0; corner < 8; corner++)
      {
        const uint index = 8 * level + corner;
        const float weight = weights[index];
        if (weight > 0)
        {
          const uint base = VOLUME_NRC_GRADIENT_FEATURE_BASE + 3 * indices[index];
          InterlockedAdd(gradients[base], nrcFixedGradient(weight * partials[2 * level]));
          InterlockedAdd(gradients[base + 1], nrcFixedGradient(weight * partials[2 * level + 1]));
          InterlockedAdd(gradients[base + 2], nrcFixedGradient(weight));
        }
      }
    }
  }
};

public CoopVec<half, VOLUME_NRC_WIDTH> encodeVolumeQuery(VolumeArgs args,
  Sampler3D<float2> encoding, float3 position)
{
  CoopVec<half, VOLUME_NRC_WIDTH> x = CoopVec<half, VOLUME_NRC_WIDTH>(0);
  [unroll]
  for (uint level = 0; level < VOLUME_NRC_LEVELS; level++)
  {
    const VolumeNrcGrid grid = VolumeNrcGrid(level, args.fogSceneOrigin, args.fogCacheCamera);
    const float3 cell = (position - grid.sceneBase) / grid.brickSize;
    const float3 edge = min(cell, float3(volumeNrcBrickCount) - cell);
    const float fade = saturate(min(edge.x, min(edge.y, edge.z)));
    const float3 centre = clamp(cell, 0.5f, float3(volumeNrcBrickCount) - 0.5f);
    const float3 uvw = (centre + float3(level * VOLUME_NRC_BRICKS_X, 0, 0))
      / float3(VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS, VOLUME_NRC_BRICKS_Y, VOLUME_NRC_BRICKS_Z);
    const float2 value = fade * encoding.SampleLevel(uvw, 0);
    x[2 * level] = half(value.x);
    x[2 * level + 1] = half(value.y);
  }
  x[6] = half(clamp((dot(position, args.sceneUpDirection) - args.heightFogBaseHeight) / 32.0f, -1.0f, 1.0f));
  return x;
}

public int nrcFixedGradient(float gradient)
{
  // The maximum number of samples times the maximum fixed-point update fits
  // in int32 even if all samples choose the same parameter.
  return int(round(clamp(gradient, -4.0f, 4.0f) * 65536.0f));
}

public float nrcFloatGradient(int gradient)
{
  return float(gradient) * 0x1.0p-16f;
}

public float nrcParameterValue(float4 state, uint row, uint column)
{
  const uint index = row * (VOLUME_NRC_WIDTH + 1) + column;
  if (state.w > 0)
  {
    return state.x;
  }
  if (column == VOLUME_NRC_WIDTH)
  {
    return 0;
  }
  // Seed both layers so shared weights and spatial features receive a gradient
  // on the first update even when the feature cache starts empty.
  uint hash = (index + 1) * 747796405u + 2891336453u;
  hash = ((hash >> ((hash >> 28) + 4)) ^ hash) * 277803737u;
  return (float((hash >> 16) & 65535) / 65535.0f - 0.5f) * 0.4f;
}

float nrcParameter(StructuredBuffer<float4> parameters, uint row, uint column)
{
  return nrcParameterValue(parameters[row * (VOLUME_NRC_WIDTH + 1) + column], row, column);
}

float nrcActivate(float value)
{
  return max(value, 0.125f * value);
}

void nrcAccumulateGradient(RWStructuredBuffer<int> gradients, uint row, uint column, float value)
{
  const int partial = WaveActiveSum(nrcFixedGradient(value));
  if (WaveIsFirstLane())
  {
    InterlockedAdd(gradients[row * (VOLUME_NRC_WIDTH + 1) + column], partial);
  }
}

public void trainVolumeRadiance(VolumeNrcEncoding encoding, StructuredBuffer<float4> parameters,
  float target[VOLUME_NRC_OUTPUTS], RWStructuredBuffer<int> gradients)
{
  float hidden[VOLUME_NRC_WIDTH];
  float activated[VOLUME_NRC_WIDTH];
  float prediction[VOLUME_NRC_OUTPUTS];
  [unroll]
  for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
  {
    float value = nrcParameter(parameters, h, VOLUME_NRC_WIDTH);
    [unroll]
    for (uint i = 0; i < VOLUME_NRC_WIDTH; i++)
    {
      value = mad(nrcParameter(parameters, h, i), encoding.values[i], value);
    }
    hidden[h] = value;
    activated[h] = nrcActivate(value);
  }
  [unroll]
  for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c++)
  {
    const uint row = VOLUME_NRC_WIDTH + c;
    float value = nrcParameter(parameters, row, VOLUME_NRC_WIDTH);
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      value = mad(nrcParameter(parameters, row, h), activated[h], value);
    }
    prediction[c] = value;
  }

  // The normalization depends on the detached prediction, not on the
  // sampled target, so bright observations do not receive a lower weight.
  const float normalizer = rcp(0.01f + prediction[3] * prediction[3]);
  float hiddenPartials[VOLUME_NRC_WIDTH] = {};
  [unroll]
  for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c++)
  {
    const uint row = VOLUME_NRC_WIDTH + c;
    const float error = clamp((prediction[c] - target[c]) * normalizer, -4.0f, 4.0f);
    nrcAccumulateGradient(gradients, row, VOLUME_NRC_WIDTH, error);
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      hiddenPartials[h] += error * nrcParameter(parameters, row, h);
      nrcAccumulateGradient(gradients, row, h, error * activated[h]);
    }
  }
  float encodingPartials[VOLUME_NRC_WIDTH] = {};
  [unroll]
  for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
  {
    const float error = hiddenPartials[h] * (hidden[h] < 0 ? 0.125f : 1.0f);
    nrcAccumulateGradient(gradients, h, VOLUME_NRC_WIDTH, error);
    [unroll]
    for (uint i = 0; i < VOLUME_NRC_WIDTH; i++)
    {
      encodingPartials[i] += error * nrcParameter(parameters, h, i);
      nrcAccumulateGradient(gradients, h, i, error * encoding.values[i]);
    }
  }
  const uint activeCount = WaveActiveCountBits(true);
  if (WaveIsFirstLane())
  {
    InterlockedAdd(gradients[VOLUME_NRC_PARAMETER_COUNT], int(activeCount));
  }
  encoding.backward(encodingPartials, gradients);
}

public void predictVolumeRadiance(ByteAddressBuffer weights, CoopVec<half, VOLUME_NRC_WIDTH> x,
  out float4 radianceY, out float2 radianceCoCg)
{
  const int decoder = VOLUME_NRC_TENSOR_MATRIX_BYTES;
  const int biases = 2 * VOLUME_NRC_TENSOR_MATRIX_BYTES;
  x = coopVecMatMulAdd<half, VOLUME_NRC_WIDTH, VOLUME_NRC_WIDTH, half>(x,
    CoopVecComponentType::Float16, weights, 0, CoopVecComponentType::Float16,
    weights, biases, CoopVecComponentType::Float16,
    CoopVecMatrixLayout::RowMajor, false, VOLUME_NRC_TENSOR_ROW_BYTES);
  x = max(x, half(0.125f) * x);
  const CoopVec<half, VOLUME_NRC_WIDTH> signal = coopVecMatMulAdd<half, VOLUME_NRC_WIDTH, VOLUME_NRC_WIDTH, half>(x,
    CoopVecComponentType::Float16, weights, decoder, CoopVecComponentType::Float16,
    weights, biases + VOLUME_NRC_TENSOR_ROW_BYTES, CoopVecComponentType::Float16,
    CoopVecMatrixLayout::RowMajor, false, VOLUME_NRC_TENSOR_ROW_BYTES);
  radianceY = float4(signal[0], signal[1], signal[2], signal[3]);
  radianceCoCg = float2(signal[4], signal[5]);
}

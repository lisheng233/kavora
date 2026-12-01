/* SPDX-License-Identifier: MIT */
module volume_nrc_model;

#include "rtx/pass/volumetrics/volume_nrc.h"

public struct VolumeNrcModel
{
  public int3 brick;
  public uint sampleCount;
  public float skyVisibility;
  float4 encoder[VOLUME_NRC_WIDTH];
  float decoder[VOLUME_NRC_OUTPUTS][VOLUME_NRC_WIDTH + 1];

  public static VolumeNrcModel create(int3 brick)
  {
    VolumeNrcModel model = {};
    model.brick = brick;
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      const float3 corner = float3(h & 1, (h >> 1) & 1, h >> 2);
      model.encoder[h] = float4(corner * 2.0f - 1.0f, 0.25f);
    }
    return model;
  }

  void encode(float4 x, out float features[VOLUME_NRC_WIDTH])
  {
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      features[h] = max(dot(encoder[h], x), 0.0f);
    }
  }

  uint packWeights(float a, float b)
  {
    return packHalf2x16(clamp(float2(a, b), -65504.0f, 65504.0f));
  }

  public void publish(RWByteAddressBuffer weights, uint index)
  {
    const uint base = index * VOLUME_NRC_TENSOR_BYTES;
    const uint decoderBase = base + VOLUME_NRC_TENSOR_MATRIX_BYTES;
    const uint biases = decoderBase + VOLUME_NRC_TENSOR_MATRIX_BYTES;
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      const float4 row = encoder[h];
      weights.Store4(base + h * VOLUME_NRC_TENSOR_ROW_BYTES,
        uint4(packWeights(row.x, row.y), packWeights(row.z, 0), 0, 0));
    }
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h += 2)
    {
      weights.Store(biases + h * 2, packWeights(encoder[h].w, encoder[h + 1].w));
    }
    [unroll]
    for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c++)
    {
      weights.Store4(decoderBase + c * VOLUME_NRC_TENSOR_ROW_BYTES,
        uint4(packWeights(decoder[c][0], decoder[c][1]), packWeights(decoder[c][2], decoder[c][3]),
          packWeights(decoder[c][4], decoder[c][5]), packWeights(decoder[c][6], decoder[c][7])));
    }
    [unroll]
    for (uint c = VOLUME_NRC_OUTPUTS; c < VOLUME_NRC_WIDTH; c++)
    {
      weights.Store4(decoderBase + c * VOLUME_NRC_TENSOR_ROW_BYTES, uint4(0));
    }
    [unroll]
    for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c += 2)
    {
      weights.Store(biases + VOLUME_NRC_TENSOR_ROW_BYTES + c * 2,
        packWeights(decoder[c][VOLUME_NRC_WIDTH], decoder[c + 1][VOLUME_NRC_WIDTH]));
    }
    weights.Store(biases + 2 * VOLUME_NRC_TENSOR_ROW_BYTES - 4, 0);
  }

  [mutating]
  public void train(float3 offset, float target[VOLUME_NRC_OUTPUTS], float skyTransmission, uint maxSamples)
  {
    // Bootstrap a constant estimate from the first observation. Subsequent
    // samples train the spatial residual and the nonlinear encoding together.
    if (sampleCount == 0)
    {
      [unroll]
      for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c++)
      {
        decoder[c][VOLUME_NRC_WIDTH] = target[c];
      }
      skyVisibility = skyTransmission;
      sampleCount = 1;
      return;
    }

    const float4 x = float4(offset - 0.5f, 1.0f);
    float features[VOLUME_NRC_WIDTH];
    encode(x, features);
    float gradient[VOLUME_NRC_WIDTH] = {};
    float norm = 1.0f;
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      norm = mad(features[h], features[h], norm);
    }
    const float rate = rcp(float(min(sampleCount, maxSamples - 1) + 1));
    skyVisibility = lerp(skyVisibility, skyTransmission, rate);
    [unroll]
    for (uint c = 0; c < VOLUME_NRC_OUTPUTS; c++)
    {
      float value = decoder[c][VOLUME_NRC_WIDTH];
      [unroll]
      for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
      {
        value = mad(decoder[c][h], features[h], value);
      }
      const float error = value - target[c];
      decoder[c][VOLUME_NRC_WIDTH] -= rate * error;
      [unroll]
      for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
      {
        gradient[h] = mad(error, decoder[c][h], gradient[h]);
        decoder[c][h] -= (rate / norm) * error * features[h];
      }
    }
    // Scale the encoder step by the radiance scale so that an HDR emitter
    // cannot make the implicit position representation numerically unstable.
    const float encoderRate = 0.125f * rate / (1.0f + target[3] * target[3]);
    [unroll]
    for (uint h = 0; h < VOLUME_NRC_WIDTH; h++)
    {
      if (features[h] > 0)
      {
        encoder[h] -= clamp(encoderRate * gradient[h], -rate, rate) * x;
      }
    }
    sampleCount = min(sampleCount + 1, maxSamples);
  }
}

public void predictVolumeRadiance(ByteAddressBuffer weights, uint index, float3 offset,
  out float4 radianceY, out float2 radianceCoCg)
{
  const int base = int(index * VOLUME_NRC_TENSOR_BYTES);
  const int decoder = base + VOLUME_NRC_TENSOR_MATRIX_BYTES;
  const int biases = decoder + VOLUME_NRC_TENSOR_MATRIX_BYTES;
  const half3 x = half3(offset - 0.5f);
  CoopVec<half, VOLUME_NRC_WIDTH> features = CoopVec<half, VOLUME_NRC_WIDTH>(0);
  features[0] = x.x;
  features[1] = x.y;
  features[2] = x.z;
  features = coopVecMatMulAdd<half, VOLUME_NRC_WIDTH, VOLUME_NRC_WIDTH, half>(features,
    CoopVecComponentType::Float16, weights, base, CoopVecComponentType::Float16,
    weights, biases, CoopVecComponentType::Float16,
    CoopVecMatrixLayout::RowMajor, false, VOLUME_NRC_TENSOR_ROW_BYTES);
  features = max(features, CoopVec<half, VOLUME_NRC_WIDTH>(0));
  const CoopVec<half, VOLUME_NRC_WIDTH> signal = coopVecMatMulAdd<half, VOLUME_NRC_WIDTH, VOLUME_NRC_WIDTH, half>(
    features, CoopVecComponentType::Float16, weights, decoder, CoopVecComponentType::Float16,
    weights, biases + VOLUME_NRC_TENSOR_ROW_BYTES, CoopVecComponentType::Float16,
    CoopVecMatrixLayout::RowMajor, false, VOLUME_NRC_TENSOR_ROW_BYTES);
  radianceY = float4(signal[0], signal[1], signal[2], signal[3]);
  radianceCoCg = float2(signal[4], signal[5]);
}

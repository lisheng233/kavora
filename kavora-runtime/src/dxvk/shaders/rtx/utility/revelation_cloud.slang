/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 HaringPro
 * SPDX-License-Identifier: Apache-2.0
 * Port of Revelation's Shape.glsl to Slang and Kavora's texture descriptors.
 * https://github.com/HaringPro/Revelation/blob/d5911393856d9dd97375b46a1a088e6b8fddd755/shaders/lib/atmosphere/clouds/Shape.glsl
 */
module revelation_cloud;

static const float kCloudDensityEpsilon = 0.001;
static const float kProfileTexelInset = 0.5f / 32.0f;

public struct RevelationField
{
  public Sampler2DArray<float4> map;
  public Sampler3D<float4> baseNoise;
  public Sampler3D<float4> curlNoise;
};

float linearstep(float low, float high, float x)
{
  return saturate((x - low) / (high - low));
}

public float2 revelationRotate(float2 position)
{
  const float goldenAngle = 2.39996322973;
  const float c = cos(goldenAngle);
  const float s = sin(goldenAngle);
  return float2(c * position.x - s * position.y, s * position.x + c * position.y);
}

float meanShapedDensity(float2 noiseMoments, float gradient, float dimensionalProfile, float lod)
{
  const float erosionScale = 0.75f * gradient;
  const float mean = dimensionalProfile - 0.75f + erosionScale * noiseMoments.x;
  if (lod <= 0.0f)
  {
    return mean < kCloudDensityEpsilon ? 0.0f : lerp(mean, sqrt(max(mean, 0.0f)), dimensionalProfile);
  }

  // Integrate the two shaping terms over a distribution with the stored
  // mean and variance. Thresholding the mean alone erases small clouds.
  const float variance = max(0.0f, noiseMoments.y - noiseMoments.x * noiseMoments.x);
  const float radius = max(erosionScale * sqrt(3.0f * variance), kCloudDensityEpsilon * min(lod, 1.0f));
  const float lower = max(kCloudDensityEpsilon, mean - radius);
  const float upper = max(lower, mean + radius);
  const float rootLow = sqrt(lower);
  const float rootHigh = sqrt(upper);
  const float linearMean = 0.5f * (lower + upper);
  const float rootMean = (2.0f / 3.0f) * (lower + upper + rootLow * rootHigh) / (rootLow + rootHigh);
  const float coverage = saturate((upper - lower) / max(2.0f * radius, 1e-5f));
  return coverage * lerp(linearMean, rootMean, dimensionalProfile);
}

public float revelationLowDensity(RevelationField field, float3 rayPos, float heightFraction,
  float thickness, float coverage, float wetness, bool useCurl = true, float footprint = 0)
{
  const float weatherLod = min(5.0, log2(max(1.0, footprint * (1024.0 / 64000.0))));
  const float2 cloudMap = field.map.SampleLevel(float3(rayPos.xz / 64000.0, 0), weatherLod).rg;
  const float2 stepEdge = lerp(float2(0.7, 1.0) - coverage * 0.5,
    float2(0.1, 0.3), wetness * wetness);
  coverage = linearstep(stepEdge.x, stepEdge.y, cloudMap.x);
  // The last height row of the authored profile is empty for every cloud type.
  if (coverage < 0.1 || heightFraction >= (1.0f - kProfileTexelInset) * cloudMap.x)
  {
    return 0;
  }
  const float localCoverage = field.map.SampleLevel(float3(rayPos.xz / 512000.0 + 0.75, 2), 2).b;
  coverage *= linearstep(stepEdge.x, stepEdge.y * 0.8, localCoverage);

  heightFraction = saturate(heightFraction / cloudMap.x);
  // Iris defaults to linear filtering and edge clamp for this raw LUT.
  const float2 profileUV = clamp(float2(cloudMap.y, heightFraction), kProfileTexelInset, 1.0f - kProfileTexelInset);
  const float gradient = field.map.SampleLevel(float3(profileUV, 2), 5).x;
  const float dimensionalProfile = gradient * coverage;
  const float noiseTexels = footprint * (128.0 / 2000.0);
  const float maximumErosion = select(noiseTexels <= 1.0f, 0.75f, 1.125f);
  // Filtered moments obey n <= m, so m + sqrt(3 * m * (1 - m)) is at most 1.5.
  // Above the profile cutoff the bound also covers the minimum radius.
  // Keep the density epsilon as headroom for filtering and arithmetic.
  const float zeroDensityBelow = fma(-maximumErosion, gradient, 0.75f);
  if (dimensionalProfile < max(0.05f, zeroDensityBelow))
  {
    return 0;
  }

  const float3 windDir = float3(cos(radians(20.0)), 0.5, sin(radians(20.0)));
  float3 noisePos = rayPos - windDir * heightFraction * thickness * 0.3;
  noisePos.y += dot(noisePos.xz, float2(0.2, 0.3));
  noisePos *= 1.0 / 2000.0;
  const float detailLod = min(7.0, log2(max(1.0, noiseTexels)));
  if (useCurl)
  {
    const float3 curlNoise = field.curlNoise.SampleLevel(noisePos * 2.0, detailLod).xyz;
    noisePos += curlNoise * gradient * (1.0 - coverage) * 0.3;
  }

  const float2 noise = field.baseNoise.SampleLevel(noisePos, detailLod).xy;
  const float density = meanShapedDensity(noise, gradient, dimensionalProfile, detailLod);
  const float heightFade = smoothstep(0.1, 0.5, heightFraction);
  return density * lerp(0.1, 1.0, heightFade);
}

float3 highCloudTypes(float3 weather, float coverage)
{
  // Cirrus, cirrostratus and cirrocumulus are all enabled in Revelation.
  float3 types = saturate(weather * (1.0 + coverage) - 0.5);
  types.z *= 2.0;
  return types * types * types;
}

float2 highCloudCurl(Sampler2DArray<float4> map, float2 rayPos)
{
  // The high curl occupies the low weather map's BA channels with a repeat border.
  const float2 uv = (frac(rayPos / 24000.0) * 512.0 + 1.0) / 1024.0;
  return map.SampleLevel(float3(uv, 0), 0).ba;
}

struct HighCloudShape
{
  float3 fine;
  float3 coarse;

  static HighCloudShape sample(Sampler2DArray<float4> map, float2 local, float2 lookupOrigin, float localCoverage, float2 curl, float footprint)
  {
    // Rotation is linear. Its world-origin translation was reduced in double precision.
    const float2 uv = revelationRotate(local * 0.001 + curl) * 0.05 + lookupOrigin - localCoverage * 0.1;
    const float lod = min(5.0, log2(max(1.0, footprint * (2048.0 / 20000.0))));
    return { map.SampleLevel(float3(uv * 2.0, 1), lod).xyz,
      map.SampleLevel(float3(uv, 1), max(0.0, lod - 1.0)).xyz };
  }

  float density(float4 weather, float3 types)
  {
    const float3 shapes = lerp(fine * fine, coarse, weather.xyz);
    return saturate(dot(shapes, types) * (weather.w * weather.w * 8.0));
  }
};

public float revelationHighDensity(RevelationField field, float2 local, float2 mapOrigin,
  float2 lookupOrigin, float coverage, float footprint = 0)
{
  const float2 rayPos = local + mapOrigin;
  const float4 weather = field.map.SampleLevel(float3(rayPos / 786000.0, 2), 1);
  if (weather.w < kCloudDensityEpsilon) return 0;
  const float3 types = highCloudTypes(weather.xyz, coverage);
  if (dot(types, float3(1)) < 1e-6) return 0;
  const float2 curl = highCloudCurl(field.map, rayPos);
  return HighCloudShape.sample(field.map, local, lookupOrigin, weather.w, curl, footprint).density(weather, types);
}

// Both Gauss nodes issue each stage before either consumes its results.
[ForceInline]
public float2 revelationHighDensityPair(Sampler2DArray<float4> map, float2 local[2], float2 mapOrigin,
  float2 lookupOrigin, float coverage, float2 footprint, bool2 supported)
{
  float4 weather[2];
  [ForceUnroll]
  for (int i = 0; i < 2; ++i)
  {
    weather[i] = 0;
    if (supported[i]) weather[i] = map.SampleLevel(float3((local[i] + mapOrigin) / 786000.0, 2), 1);
  }
  float3 types[2];
  float2 curl[2];
  bool2 active;
  [ForceUnroll]
  for (int i = 0; i < 2; ++i)
  {
    types[i] = highCloudTypes(weather[i].xyz, coverage);
    active[i] = weather[i].w >= kCloudDensityEpsilon && dot(types[i], float3(1)) >= 1e-6;
    curl[i] = 0;
    if (active[i]) curl[i] = highCloudCurl(map, local[i] + mapOrigin);
  }
  if (!any(active)) return 0;
  HighCloudShape shape[2];
  [ForceUnroll]
  for (int i = 0; i < 2; ++i)
  {
    shape[i] = {};
    if (active[i]) shape[i] = HighCloudShape.sample(map, local[i], lookupOrigin, weather[i].w, curl[i], footprint[i]);
  }
  return float2(shape[0].density(weather[0], types[0]), shape[1].density(weather[1], types[1]));
}

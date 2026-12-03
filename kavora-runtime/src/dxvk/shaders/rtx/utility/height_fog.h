/* SPDX-License-Identifier: MIT */
#pragma once

#ifdef __cplusplus
#include <algorithm>
#include <cmath>
namespace dxvk {
#endif

// Integral on one side of the density peak, starting at the nearer endpoint.
inline float heightFogSideIntegral(float nearestHeight, float span, float falloff) {
#ifdef __cplusplus
  using std::exp;
#endif
  if (falloff <= 0.0f || span <= 0.0f) {
    return span;
  }
  const float x = span / falloff;
  // Use the series near zero to avoid cancellation.
  const float integral = x < 0.01f
    ? span * (1.0f - x * (0.5f - x / 6.0f))
    : falloff * (1.0f - exp(-x));
  return exp(-nearestHeight / falloff) * integral;
}

// Mean density of two exponential profiles joined at their common peak.
// A zero scale means constant density on that side.
inline float heightFogSegmentDensity(float fromHeight, float toHeight, float baseHeight,
  float upperFalloff, float lowerFalloff = 0.0f) {
#ifdef __cplusplus
  using std::abs;
  using std::clamp;
  using std::exp;
  using std::max;
  using std::min;
#endif
  if (upperFalloff <= 0.0f && lowerFalloff <= 0.0f) {
    return 1.0f;
  }
  const float low = min(fromHeight, toHeight) - baseHeight;
  const float high = max(fromHeight, toHeight) - baseHeight;
  const float span = high - low;
  if (span == 0.0f) {
    const float falloff = low < 0.0f ? lowerFalloff : upperFalloff;
    return falloff > 0.0f ? exp(-abs(low) / falloff) : 1.0f;
  }
  const float below = clamp(-low, 0.0f, span);
  const float integral = heightFogSideIntegral(max(-high, 0.0f), below, lowerFalloff)
    + heightFogSideIntegral(max(low, 0.0f), span - below, upperFalloff);
  return clamp(integral / span, 0.0f, 1.0f);
}

// Inverse normalized mass of an exponential, measured away from its peak.
inline float heightFogSideSample(float span, float falloff, float u) {
#ifdef __cplusplus
  using std::exp;
  using std::log;
#endif
  if (u <= 0.0f || u >= 1.0f || falloff <= 0.0f || span <= 0.0f) {
    return u;
  }
  const float x = span / falloff;
  if (x < 0.01f) {
    return u + x * u * (u - 1.0f) * (0.5f + x * (2.0f * u - 1.0f) / 6.0f);
  }
  return -log(1.0f - u * (1.0f - exp(-x))) / x;
}

// Returns a segment fraction whose accumulated height-density mass is u.
// Sample the horizontal modulation here and multiply its mean by the exact mass.
inline float heightFogSegmentSample(float fromHeight, float toHeight, float baseHeight,
  float upperFalloff, float u, float lowerFalloff = 0.0f) {
#ifdef __cplusplus
  using std::abs;
  using std::clamp;
  using std::max;
  using std::min;
#endif
  if (u <= 0.0f || u >= 1.0f || fromHeight == toHeight) {
    return clamp(u, 0.0f, 1.0f);
  }
  const float low = min(fromHeight, toHeight) - baseHeight;
  const float high = max(fromHeight, toHeight) - baseHeight;
  const float span = abs(toHeight - fromHeight);
  const float below = clamp(-low, 0.0f, span);
  const float above = span - below;
  const float lowerMass = heightFogSideIntegral(max(-high, 0.0f), below, lowerFalloff);
  const float upperMass = heightFogSideIntegral(max(low, 0.0f), above, upperFalloff);
  const float mass = lowerMass + upperMass;
  if (mass <= 0.0f) {
    return u;
  }
  const float target = (fromHeight > toHeight ? 1.0f - u : u) * mass;
  float fraction;
  if (upperMass <= 0.0f || target < lowerMass) {
    fraction = below * (1.0f - heightFogSideSample(below, lowerFalloff, 1.0f - target / lowerMass)) / span;
  } else {
    fraction = (below + above * heightFogSideSample(above, upperFalloff, (target - lowerMass) / upperMass)) / span;
  }
  return clamp(fromHeight > toHeight ? 1.0f - fraction : fraction, 0.0f, 1.0f);
}

#ifdef __cplusplus
}
#endif

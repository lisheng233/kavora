// SPDX-FileCopyrightText: Copyright (c) 2023-2024 NVIDIA CORPORATION.
// SPDX-License-Identifier: MIT
module ggx_sampling;

import "rtx/utility/math_constants.slang";

// Eto, Bounded VNDF Sampling for Smith-GGX Reflections, equation 5.
public float calcBoundedVNDFLowerBoundScalar(float2 roughness, float3 view)
{
  const float a = saturate(min(roughness.x, roughness.y));
  const float s = 1.0f + length(view.xy);
  const float a2 = a * a;
  const float s2 = s * s;
  return (1.0f - a2) * s2 / (s2 + a2 * view.z * view.z);
}

// [Dupuy 2023, "Sampling Visible GGX Normals with Spherical Caps"]
// Calculates a new direction based on the visible GGX normal distribution function for a given view direction using
// the spherical cap method. Lower bound scalar parameter should only be set to 1 in typical use cases, intended to be
// set by different sampling methods using the general spherical cap method as a basis.
// Note: This function operates in tangent space so any vectors given to it or retreived from it should also be in
// tangent space.
public float3 calcGGXVisibleNormalDistributionSphericalCapSample(float2 anisotropicRoughness, float3 outputDirection, float2 u, float k = 1.0f)
{
  // Unstretch the view direction back to a hemisphere
  const float3 unstretchedOutputDirection = normalize(float3(
    anisotropicRoughness * outputDirection.xy,
    outputDirection.z
  ));

  // Note: This b is from Listing 1 in "Bounded VNDF Sampling for Smith-GGX Reflections" for use with bounded
  // VNDF sampling. When k = 1 (default) this line is equal to unstretchedOutputDirection.z.
  // Note: Probably could be >= 0 rather than > 0 to consider parallel view directions to the triangle as I do not think
  // that would affect the math, but keeping it like this for now. If ever changed however, a similar condition exists
  // in evalGGXShadowing which would also need to be updated.
  const float b = outputDirection.z > 0.0f ? k * unstretchedOutputDirection.z : unstretchedOutputDirection.z;

  // Listing 3: Spherical cap sampling
  const float phi = float(twoPi) * u.x;
  const float z = fma(1.0f - u.y, 1.0f + b, -b);
  const float sinTheta = sqrt(clamp(1.0f - z * z, 0.0f, 1.0f));
  const float x = sinTheta * cos(phi);
  const float y = sinTheta * sin(phi);
  const float3 c = float3(x, y, z);
  const float3 unstretchedMicrofacetNormal = c + unstretchedOutputDirection;

  // Stretch the microfacet normal back to the anisotropic ellipsoid
  const float3 microfacetNormal = normalize(float3(
    anisotropicRoughness * unstretchedMicrofacetNormal.xy,
    unstretchedMicrofacetNormal.z
  ));

  return microfacetNormal;
}

/*
* Copyright (c) 2022-2026, NVIDIA CORPORATION. All rights reserved.
*
* Permission is hereby granted, free of charge, to any person obtaining a
* copy of this software and associated documentation files (the "Software"),
* to deal in the Software without restriction, including without limitation
* the rights to use, copy, modify, merge, publish, distribute, sublicense,
* and/or sell copies of the Software, and to permit persons to whom the
* Software is furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
* THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
* LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
* FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
* DEALINGS IN THE SOFTWARE.
*/
#include "rtx/pass/ray_reconstruction/ray_reconstruction.h"
#include "rtx/utility/packing.slangh"
#include "rtx/algorithm/camera_transport.slangh"
#include "rtx/utility/brdf.slangh"
import "rtx/concept/camera/camera.slang";
#include "rtx/utility/debug_view_helpers.slangh"
#include "rtx/utility/geometry_flags.slangh"
#include "rtx/utility/common.slangh"
#include "rtx/pass/ray_reconstruction/rr_guide_albedo.slangh"

// Inputs
layout(binding = RAY_RECONSTRUCTION_CONSTANTS_INPUT)
ConstantBuffer<RayReconstructionArgs> cb;

layout(binding = RAY_RECONSTRUCTION_PRIMARY_ATTENUATION_INPUT)
Texture2D<uint> PrimaryAttenuation;

layout(rgba16, binding = RAY_RECONSTRUCTION_PRIMARY_VIRTUAL_WORLD_SHADING_NORMAL_INPUT)
Texture2D<float4> PrimaryVirtualWorldNormalPerceptualRoughness;

layout(binding = RAY_RECONSTRUCTION_SECONDARY_ALBEDO_INPUT)
Texture2D<float4> SecondaryAlbedo;

layout(rgb10_a2, binding = RAY_RECONSTRUCTION_SECONDARY_SPECULAR_ALBEDO_INPUT)
Texture2D<float4> SecondarySpecularAlbedo;

layout(binding = RAY_RECONSTRUCTION_SECONDARY_ATTENUATION_INPUT)
Texture2D<uint> SecondaryAttenuation;

layout(rgba16, binding = RAY_RECONSTRUCTION_SECONDARY_VIRTUAL_WORLD_SHADING_NORMAL_INPUT)
Texture2D<float4> SecondaryVirtualWorldNormalPerceptualRoughness;

layout(r16ui, binding = RAY_RECONSTRUCTION_SHARED_FLAGS_INPUT)
Texture2D<uint16_t> SharedFlags;

layout(rgba16f, binding = RAY_RECONSTRUCTION_NORMALS_DLSSRR_INPUT)
RWTexture2D<float4> InNormalsDLSSRR;

layout(r32f, binding = RAY_RECONSTRUCTION_DEPTHS_INPUT)
RWTexture2D<float> InDepth;

layout(rg16f, binding = RAY_RECONSTRUCTION_MOTION_VECTOR_INPUT)
Texture2D<float2> InMotionVector;

layout(binding = RAY_RECONSTRUCTION_REFLECTION_GUIDE_INPUT)
Texture2D<uint4> ReflectionGuide;
layout(binding = RAY_RECONSTRUCTION_REFLECTION_MOTION_INPUT)
Texture2D<float2> ReflectionMotion;
layout(rg16f, binding = RAY_RECONSTRUCTION_RESOLVED_MOTION_OUTPUT)
RWTexture2D<float2> ResolvedMotion;

// Color fed into DLSS-RR (composite output); used for the input-color debug view.
layout(binding = RAY_RECONSTRUCTION_INPUT_COLOR_INPUT)
Texture2D<float4> InputColor;

layout(r16f, binding = RAY_RECONSTRUCTION_PRIMARY_DISOCCLUSION_MASK_INPUT)
Texture2D<float> DisocclusionMask;

// Input/Outputs
layout(binding = RAY_RECONSTRUCTION_PRIMARY_ALBEDO_INPUT_OUTPUT)
RWTexture2D<float4> PrimaryAlbedo;

layout(rgb10_a2, binding = RAY_RECONSTRUCTION_PRIMARY_SPECULAR_ALBEDO_INPUT_OUTPUT)
RWTexture2D<float4> PrimarySpecularAlbedo;

layout(binding = RAY_RECONSTRUCTION_DEBUG_VIEW_OUTPUT)
RWTexture2D<float4> DebugView;

layout(r32f, binding = RAY_RECONSTRUCTION_PRIMARY_DISOCCLUSION_MASK_OUTPUT)
RWTexture2D<float> DisocclusionMaskOutput;

float getRoughnessFactor(float roughness)
{
  roughness = roughness + 0.1;
  float factor = cb.enableDemodulateRoughness ? cb.upscalerRoughnessDemodulationMultiplier * (pow(1.0 / roughness, cb.upscalerRoughnessDemodulationOffset)) : 1.0;
  return factor;
}

// Function to calculate Gaussian weight
float calcGaussianWeight(float squaredDistance, float rcpSquaredSigma) {
  return exp(-0.5 * squaredDistance * rcpSquaredSigma);
}

float convertBlurredDisocclusionMaskForRRUse(float disocclusionMask)
{
  // The disocclusion mask value is used with in a log() function in RR,
  // but it is blurred post log() for smoother results. So revert that now.
  return disocclusionMask > 0 ? exp(disocclusionMask) : 0;
}

// Blurs disocclusion mask using a spiral pattern
void blurDisocclusionMask(uint2 pixelCoordinate)
{
  if (!cb.enableDisocclusionMaskBlur)
  {
    return;
  }

  const float2 centerPixel = pixelCoordinate + 0.5f;
  const int numSamples = 8; // Number of samples in the spiral blur
  const float rcpNumSamples = 1.0f / numSamples;
  const float twoPi = 2 * 3.14159265359f;
  const float twoPiRcpNumSamples = twoPi * rcpNumSamples;
  
  const float numRotations = 2; // Number of rotations in the spiral
  const float angleDeltaPerSample = numRotations * twoPiRcpNumSamples;
  const float distanceDeltaPerSample = cb.disocclusionMaskBlurRadius * rcpNumSamples;
   
  // Introduce a frame-dependent offset to the starting angle
  const float numFramesToCycle = 16;
  const float baseAngleOffset = (cb.frameIdx % numFramesToCycle) / numFramesToCycle * twoPi;

  float sum = 0.0;
  float weightSum = 0.0;

  // Spiral blur kernel
  [unroll]
  for (int i = 0; i < numSamples; ++i) 
  {
    // Start with the center sample
    float2 offset = float2(0, 0);
    float squaredNormalizedDistance = 0.f;
    
    if (i > 0)
    {
      // Calculate angle and distance for the current sample
      float angle = i * angleDeltaPerSample + baseAngleOffset;
      float distance = i * distanceDeltaPerSample;
      float normalizedDistance = i * rcpNumSamples;
      squaredNormalizedDistance = normalizedDistance * normalizedDistance;

      // Compute sample offset in a spiral pattern
      offset = float2(cos(angle), sin(angle)) * distance;
    }

    int2 neighborCoordinate = centerPixel + offset;

    if (any(neighborCoordinate < 0) || any(neighborCoordinate >= int2(cb.camera.resolution)))
    {
      continue;
    }

    // Sample the texture at the offset position
    float sample = DisocclusionMask[neighborCoordinate];

    // Calculate Gaussian weight based on distance
    float weight = calcGaussianWeight(squaredNormalizedDistance, cb.rcpSquaredDisocclusionMaskBlurGaussianWeightSigma);

    sum += sample * weight;
    weightSum += weight;
  }

  // Normalize the result
  float blurredValue = sum / weightSum;

  // Write the blurred value to the output
  DisocclusionMaskOutput[pixelCoordinate] = convertBlurredDisocclusionMaskForRRUse(blurredValue);
}

void writeDebugViewOutputs(uint2 pixelCoordinate)
{
  switch (cb.debugView)
  {
  case DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_DISOCCLUSION_MASK:
    if (cb.enableDisocclusionMaskBlur || cb.enableOpticalGuide)
    {
      storeInDebugView(pixelCoordinate, DisocclusionMaskOutput[pixelCoordinate]);
    }
    else
    {
      storeInDebugView(pixelCoordinate, DisocclusionMask[pixelCoordinate]);
    }
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_DIFFUSE_ALBEDO:
    storeInDebugView(pixelCoordinate, PrimaryAlbedo[pixelCoordinate]);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_SPECULAR_ALBEDO:
    storeInDebugView(pixelCoordinate, PrimarySpecularAlbedo[pixelCoordinate]);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_WORLD_SHADING_NORMAL:
    storeInDebugView(pixelCoordinate, InNormalsDLSSRR[pixelCoordinate]);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_DEPTH:
    storeInDebugView(pixelCoordinate, InDepth[pixelCoordinate]);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_SCREEN_SPACE_MOTION_VECTOR:
    storeInDebugView(pixelCoordinate, cb.enableOpticalGuide ? ResolvedMotion[pixelCoordinate] : InMotionVector[pixelCoordinate]);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_INPUT_COLOR:
    storeInDebugView(pixelCoordinate, InputColor[pixelCoordinate].rgb);
    break;
  case DEBUG_VIEW_NAN:
    bool isValid = true;

    // DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_DISOCCLUSION_MASK
    if (cb.enableDisocclusionMaskBlur || cb.enableOpticalGuide)
    {
      isValid &= isValidValue(DisocclusionMaskOutput[pixelCoordinate]);
    }
    else
    {
      isValid &= isValidValue(DisocclusionMask[pixelCoordinate]);
    }

    // DEBUG_VIEW_RAY_RECONSTRUCTION_DIFFUSE_ALBEDO
    isValid &= isValidValue(PrimaryAlbedo[pixelCoordinate]);

    // DEBUG_VIEW_RAY_RECONSTRUCTION_SPECULAR_ALBEDO
    isValid &= isValidValue(PrimarySpecularAlbedo[pixelCoordinate]);

    // DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_WORLD_SHADING_NORMAL
    isValid &= isValidValue(InNormalsDLSSRR[pixelCoordinate]);

    // DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_DEPTH
    isValid &= isValidValue(InDepth[pixelCoordinate]);

    // DEBUG_VIEW_RAY_RECONSTRUCTION_PRIMARY_SCREEN_SPACE_MOTION_VECTOR
    const float2 motion = cb.enableOpticalGuide ? ResolvedMotion[pixelCoordinate] : InMotionVector[pixelCoordinate];
    isValid &= isValidValue(motion);

    // DEBUG_VIEW_RAY_RECONSTRUCTION_INPUT_COLOR
    isValid &= isValidValue(InputColor[pixelCoordinate]);

    accumulateInDebugViewAnd(pixelCoordinate, isValid);
  }
}

void preprocessInputsForRR(uint2 pixelCoordinate, uint4 opticalGuide, bool pairedWater)
{
  const GeometryFlags geometryFlags = geometryFlagsReadFromGBuffer(pixelCoordinate, SharedFlags);
  const bool hasSecondary = geometryFlags.hasSecondarySurface();
  const bool finiteReflection = (opticalGuide.x & kOpticalWeightMagnitudeMask) != 0;
  const bool finiteTransmission = (opticalGuide.y & kOpticalFiniteTransmission) == kOpticalFiniteTransmission;

  if (finiteReflection && hasSecondary && !pairedWater)
  {
    const vec3 attenuation = unpackSceneAttenuation(SecondaryAttenuation[pixelCoordinate], cb.enableRaytracedRenderTarget);
    const float roughness = SecondaryVirtualWorldNormalPerceptualRoughness[pixelCoordinate].w;
    PrimarySpecularAlbedo[pixelCoordinate] = vec4(
      SecondarySpecularAlbedo[pixelCoordinate].rgb * getRoughnessFactor(roughness) * rrPathTint(attenuation), 0.0f);
    return;
  }

  const vec3 primaryAttenuation = unpackSceneAttenuation(PrimaryAttenuation[pixelCoordinate], cb.enableRaytracedRenderTarget);
  const float primaryRoughness = PrimaryVirtualWorldNormalPerceptualRoughness[pixelCoordinate].w;
  const vec3 primaryTint = rrPathTint(primaryAttenuation);
  vec3 specularGuide = PrimarySpecularAlbedo[pixelCoordinate].rgb * getRoughnessFactor(primaryRoughness) * primaryTint;

  if (pairedWater)
  {
    // Both terminal surfaces have dense lighting G-buffers. Their throughput
    // determines the mix and the hue of each response, without applying its magnitude twice.
    const vec3 secondaryAttenuation = unpackSceneAttenuation(SecondaryAttenuation[pixelCoordinate], cb.enableRaytracedRenderTarget);
    const float secondaryRoughness = SecondaryVirtualWorldNormalPerceptualRoughness[pixelCoordinate].w;
    const vec3 secondaryTint = rrPathTint(secondaryAttenuation);
    const float primaryWeight = calcBt709Luminance(primaryAttenuation);
    const float totalWeight = primaryWeight + calcBt709Luminance(secondaryAttenuation);
    const float transmissionFraction = totalWeight > 0.0f ? primaryWeight / totalWeight : 0.5f;
    const vec3 diffuse = lerp(SecondaryAlbedo[pixelCoordinate].rgb * secondaryTint,
      PrimaryAlbedo[pixelCoordinate].rgb * primaryTint, transmissionFraction);
    const vec3 reflectedSpecular = SecondarySpecularAlbedo[pixelCoordinate].rgb * getRoughnessFactor(secondaryRoughness) * secondaryTint;
    PrimaryAlbedo[pixelCoordinate] = vec4(diffuse, 1.0f);
    specularGuide = lerp(reflectedSpecular, specularGuide, transmissionFraction);
  }
  else if (finiteTransmission)
  {
    const vec4 diffuseGuide = PrimaryAlbedo[pixelCoordinate];
    PrimaryAlbedo[pixelCoordinate] = vec4(diffuseGuide.rgb * primaryTint, diffuseGuide.a);
  }
  else if (!finiteReflection && hasSecondary)
  {
    const float secondaryRoughness = SecondaryVirtualWorldNormalPerceptualRoughness[pixelCoordinate].w;
    specularGuide += rrReflectedAlbedo(SecondaryAlbedo[pixelCoordinate].rgb,
      SecondarySpecularAlbedo[pixelCoordinate].rgb * getRoughnessFactor(secondaryRoughness),
      unpackSceneAttenuation(SecondaryAttenuation[pixelCoordinate], cb.enableRaytracedRenderTarget));
  }

  PrimarySpecularAlbedo[pixelCoordinate] = vec4(specularGuide, 0.0f);
}

bool resolveOpticalGuide(uint2 pixel, uint4 guide, bool pairedWater)
{
  if (!cb.enableOpticalGuide)
  {
    return false;
  }

  const bool sky = asint(guide.x) < 0;
  if (!sky && (guide.x & kOpticalWeightMagnitudeMask) == 0)
  {
    // Ordinary primary hits and finite transmitted winners already own the primary guides.
    ResolvedMotion[pixel] = InMotionVector[pixel];
    return false;
  }
  const float2 motion = sky && guide.z == kOpticalSkyTransmission ? InMotionVector[pixel] : ReflectionMotion[pixel];
  const bool rejected = motion.x < -float(cb.camera.resolution.x);
  InDepth[pixel] = asfloat(guide.y & kOpticalDepthMask);
  if (!pairedWater)
  {
    const float4 material = unorm4x8ToFloat4x32(guide.w);
    InNormalsDLSSRR[pixel] = float4(sky ? float3(0.0f) : snorm2x16ToSphereDirection(guide.z), material.w);
    PrimaryAlbedo[pixel] = float4(material.xyz, sky ? 0.0f : 1.0f);
  }
  ResolvedMotion[pixel] = motion;
  DisocclusionMaskOutput[pixel] = rejected || !waterOpticalHistoryVisible(unpackOpticalGuideHistory(guide.xy)) ? 10000.0f : 0.0f;
  return true;
}

[shader("compute")]
[numthreads(16, 16, 1)]
void main(uint2 threadId : SV_DispatchThreadID)
{
  // Early out for pixels outside the camera
  if (any(threadId >= cb.camera.resolution))
  {
    return;
  }

  uvec2 pixelCoordinate = threadId;
  // Read before the optical winner replaces this pixel with its motion vector.
  const float2 foreground = cb.useCameraFogGuide ? ResolvedMotion[pixelCoordinate] : float2(0);

  uint4 opticalGuide = 0;
  bool pairedWater = false;
  if (cb.enableOpticalGuide)
  {
    opticalGuide = ReflectionGuide[pixelCoordinate];
    const bool finiteOpticalGuide = asint(opticalGuide.x) >= 0 &&
      ((opticalGuide.x & kOpticalWeightMagnitudeMask) != 0 ||
        (opticalGuide.y & kOpticalFiniteTransmission) == kOpticalFiniteTransmission);
    if (finiteOpticalGuide)
    {
      float4 surfaceGuide = InNormalsDLSSRR[pixelCoordinate];
      pairedWater = surfaceGuide.w < 0.0f;
      if (pairedWater)
      {
        surfaceGuide.w = -1.0f - surfaceGuide.w;
        InNormalsDLSSRR[pixelCoordinate] = surfaceGuide;
      }
    }
  }
  if (asint(opticalGuide.x) < 0)
  {
    PrimarySpecularAlbedo[pixelCoordinate] = vec4(0.0f);
  }
  else if (cb.sparseRenderingArgs.mode == SparseRenderingMode::Off)
  {
    // The compacted GBuffer already wrote the optical albedo guides.
    preprocessInputsForRR(pixelCoordinate, opticalGuide, pairedWater);
  }

  if (!resolveOpticalGuide(pixelCoordinate, opticalGuide, pairedWater))
  {
    if (cb.enableDisocclusionMaskBlur)
    {
      blurDisocclusionMask(pixelCoordinate);
    }
    else if (cb.enableOpticalGuide)
    {
      DisocclusionMaskOutput[pixelCoordinate] = DisocclusionMask[pixelCoordinate];
    }
  }

  if (foreground.x > 0.0f)
  {
    // Unit-white response of the common weather medium, followed by the chosen layer.
    const float4 background = PrimaryAlbedo[pixelCoordinate];
    PrimaryAlbedo[pixelCoordinate] = float4((1.0f - foreground.x) * background.rgb + foreground.y, background.a);
  }
  writeDebugViewOutputs(pixelCoordinate);
}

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
import "rtx/utility/cloud_density.slang";
import "rtx/pass/cloud_parameters.slang";
import "rtx/algorithm/air_medium.slang";
import "rtx/algorithm/cloud_sky.slang";
#include "rtx/pass/composite/composite_bindings.slangh"
#include "rtx/algorithm/scene_cloud_lighting.slangh"
#include "rtx/algorithm/scene_air_shadow.slangh"

#include "rtx/pass/composite/composite_args.h"
#include "rtx/pass/composite/composite.slangh"
#include "rtx/pass/ray_reconstruction/rr_guide_albedo.slangh"
#include "rtx/pass/ray_reconstruction/specular_motion.slangh"

#include "rtx/utility/common.slangh"
#include "rtx/utility/packing.slangh"
#include "rtx/algorithm/camera_transport.slangh"
#include "rtx/utility/noise.slangh"
#include "rtx/utility/color.slangh"
#include "rtx/utility/brdf.slangh"
#include "rtx/utility/demodulate_helpers.slangh"
#include "rtx/utility/debug_view_helpers.slangh"
import "rtx/concept/camera/camera.slang";
#include "rtx/concept/surface/alpha_blend_surface.slangh"
#include "rtx/utility/geometry_flags.slangh"
#include "rtx/pass/post_fx/post_fx_motion_blur_geometry_flags.slangh"

#include "rtx/concept/light/spherical_harmonics.slangh"
import "rtx/algorithm/atmosphere.slang";
import "rtx/algorithm/clouds.slang";
import "rtx/utility/lat_long_projection.slang";
#include "rtx/algorithm/volume_lighting.slangh"
#include "rtx/algorithm/accumulate.slangh"
#include "rtx/pass/sparse_rendering/sparse_rendering.slangh"
#include "rtx/pass/sparse_rendering/compact_active_pixels.slangh"

float3 sampleCloudAmbientRadiance()
{
  if (!cb.volumeArgs.clouds.enable)
  {
    return 0;
  }
  return CloudAmbientInput.Load(int3(0, 0, 0)).rgb;
}

void preCompositeDebugView(uint2 pixelCoordinate, uint2 compactedCoordinate, bool pixelIsActive)
{
  // Debug views that need to run before the active early-out so they cover every pixel.
  switch(cb.debugViewIdx)
  {
  case DEBUG_VIEW_SPARSE_RENDERING_PIXEL_SAMPLING_RATE:
    storeInDebugView(pixelCoordinate, SparseRenderingPixelSamplingRate[pixelCoordinate]);
    break;
  case DEBUG_VIEW_DENOISED_PRIMARY_INDIRECT_DIFFUSE_RADIANCE:
  case DEBUG_VIEW_DENOISED_PRIMARY_INDIRECT_DIFFUSE_HIT_T:
    // Inactive pixels have no compacted radiance and keep the cleared value.
    if (cb.enableSeparatedDenoisers && pixelIsActive)
    {
      storeInDebugView(pixelCoordinate, PrimaryIndirectDiffuseRadianceHitDistance[compactedCoordinate]);
    }
    break;
  case DEBUG_VIEW_DENOISED_PRIMARY_INDIRECT_SPECULAR_RADIANCE:
  case DEBUG_VIEW_DENOISED_PRIMARY_INDIRECT_SPECULAR_HIT_T:
    if (cb.enableSeparatedDenoisers && pixelIsActive)
    {
      storeInDebugView(pixelCoordinate, PrimaryIndirectSpecularRadianceHitDistance[compactedCoordinate]);
    }
    break;

  case DEBUG_VIEW_SPARSE_RENDERING_ACTIVE_PIXELS_OUTPUT_SCALE:
  {
    const float rate = SparseRenderingPixelSamplingRate[pixelCoordinate];
    storeInDebugView(pixelCoordinate, rate > 0.f ? 1.0 / rate : 0.f);
    break;
  }

  case DEBUG_VIEW_SPARSE_RENDERING_ACTIVE_PIXELS_MASK:
  {
    if (isActivePixelFromMask(SparseRenderingActivePixelMask[activePixelMaskCoordinate(pixelCoordinate)], pixelCoordinate))
    {
      storeInDebugView(pixelCoordinate, 1.0);
    }
    break;
  }

  case DEBUG_VIEW_NAN:
  {
    bool isValid = true;
    // DEBUG_VIEW_SPARSE_RENDERING_PIXEL_SAMPLING_RATE / _ACTIVE_PIXELS_OUTPUT_SCALE
    isValid &= isValidValue(SparseRenderingPixelSamplingRate[pixelCoordinate]);
    // DEBUG_VIEW_SPARSE_RENDERING_ACTIVE_PIXELS_MASK
    isValid &= isValidValue(float(isActivePixelFromMask(SparseRenderingActivePixelMask[activePixelMaskCoordinate(pixelCoordinate)], pixelCoordinate)));

    accumulateInDebugViewAnd(pixelCoordinate, isValid);
    break;
  }
  }
}

void updateAlphaBlendDebugView(
  uint2 pixelCoordinate,
  AlphaBlendSurface surface)
{
  // Output Debug Information
  switch(cb.debugViewIdx)
  {
  case DEBUG_VIEW_STOCHASTIC_ALPHA_BLEND_COLOR:
    storeInDebugView(pixelCoordinate, surface.isValid() ? surface.color.rgb : f16vec3(1,0,1));
    break;
  case DEBUG_VIEW_STOCHASTIC_ALPHA_BLEND_NORMAL:
    storeInDebugView(pixelCoordinate, surface.isValid() ? surface.normal : f16vec3(0));
    break;
  case DEBUG_VIEW_STOCHASTIC_ALPHA_BLEND_GEOMETRY_HASH:
    storeInDebugView(pixelCoordinate, r5g6b5ToColor(surface.geometryHash));
    break;    
  case DEBUG_VIEW_STOCHASTIC_ALPHA_BLEND_BACKGROUND_TRANSPARENCY:
    storeInDebugView(pixelCoordinate, surface.backgroundTransparency);
    break;
  }
}

void postCompositeDebugView(
  uint2 pixelCoordinate,
  GeometryFlags geometryFlags,
  bool pixelIsActive)
{
  // Output Debug Information
  switch(cb.debugViewIdx)
  {
  case DEBUG_VIEW_GEOMETRY_FLAGS_FIRST_SAMPLED_LOBE_IS_SPECULAR:
    storeInDebugView(pixelCoordinate, geometryFlags.firstSampledLobeIsSpecular);
    break;
  case DEBUG_VIEW_RAY_RECONSTRUCTION_SPECULAR_MOTION:
    if (cb.useRayReconstruction)
    {
      storeInDebugView(pixelCoordinate, float3(abs(RayReconstructionSpecularMotion[pixelCoordinate]) / 32.0f, 0.0f));
    }
    break;
  case DEBUG_VIEW_SPARSE_RENDERING_ACTIVE_THREADS:
    if (pixelIsActive)
    {
      storeInDebugView(pixelCoordinate, 1.0);
    }
    break;

  case DEBUG_VIEW_NAN:
  {
    bool isValid = true;
    // DEBUG_VIEW_GEOMETRY_FLAGS_FIRST_SAMPLED_LOBE_IS_SPECULAR
    isValid &= isValidValue(float(geometryFlags.firstSampledLobeIsSpecular));
    if (cb.useRayReconstruction)
    {
      isValid &= validRRSpecularMotion(RayReconstructionSpecularMotion[pixelCoordinate]);
    }

    accumulateInDebugViewAnd(pixelCoordinate, isValid);
    break;
  }
  }
}

// Loads the secondary (PSR) radiance contribution. RR consumes the raw combined signal directly;
// other upscalers retain the NRD unpack and remodulation path.
vec3 loadSecondaryRadiance(
  uint2 compactedCoordinate,
  GeometryFlags geometryFlags,
  vec3 secondaryAlbedo,
  vec3 secondarySpecularAlbedo,
  vec3 secondaryAttenuation)
{
  if (!geometryFlags.secondarySurfaceMask)
  {
    return vec3(0);
  }

  vec3 secondaryCombinedDiffuseRadiance = SecondaryCombinedDiffuseRadianceHitDistance[compactedCoordinate].xyz;
  vec3 secondaryCombinedSpecularRadiance = SecondaryCombinedSpecularRadianceHitDistance[compactedCoordinate].xyz;

  if (!cb.compositeSecondaryCombinedDiffuse)
  {
    secondaryCombinedDiffuseRadiance = vec3(0);
  }
  if (!cb.compositeSecondaryCombinedSpecular)
  {
    secondaryCombinedSpecularRadiance = vec3(0);
  }

  if (cb.useRayReconstruction)
  {
    return (secondaryCombinedDiffuseRadiance + secondaryCombinedSpecularRadiance) * secondaryAttenuation;
  }

  unpackDenoiserRadiance(secondaryCombinedDiffuseRadiance, cb.secondaryCombinedDenoiser);
  unpackDenoiserRadiance(secondaryCombinedSpecularRadiance, cb.secondaryCombinedDenoiser);

  return (secondaryCombinedDiffuseRadiance * secondaryAlbedo +
          secondaryCombinedSpecularRadiance * secondarySpecularAlbedo) * secondaryAttenuation;
}

// Loads, combines, and remodulates the primary direct + indirect radiance contribution.
// Caller must gate this on pixelIsActive — the radiance inputs are only valid on active pixels.
vec3 loadPrimaryRadiance(
  uint2 pixelCoordinate,
  uvec2 compactedCoordinate,
  vec3 primaryAlbedo,
  vec3 primarySpecularAlbedo,
  vec3 primaryAttenuation,
  float perceptualRoughness,
  bool primaryMiss)
{
  // In combined-denoiser mode the indirect radiance is combined in the direct buffer.
  vec3 primaryDirectDiffuseRadiance = PrimaryDirectDiffuseRadianceHitDistance[compactedCoordinate].xyz;
  vec3 primaryDirectSpecularRadiance = PrimaryDirectSpecularRadianceHitDistance[compactedCoordinate].xyz;

  unpackDenoiserRadiance(primaryDirectDiffuseRadiance, cb.primaryDirectDenoiser);
  unpackDenoiserRadiance(primaryDirectSpecularRadiance, cb.primaryDirectDenoiser);

  vec3 primaryIndirectDiffuseRadiance = vec3(0);
  vec3 primaryIndirectSpecularRadiance = vec3(0);

  if (cb.enableSeparatedDenoisers)
  {
    if (cb.usePostFilter)
    {
      primaryIndirectDiffuseRadiance = applyPostFilter(PrimaryIndirectDiffuseRadianceHitDistance, pixelCoordinate, cb.primaryIndirectDenoiser);
      primaryIndirectSpecularRadiance = applyPostFilter(PrimaryIndirectSpecularRadianceHitDistance, pixelCoordinate, cb.primaryIndirectDenoiser);
    }
    else
    {
      primaryIndirectDiffuseRadiance = PrimaryIndirectDiffuseRadianceHitDistance[compactedCoordinate].xyz;
      primaryIndirectSpecularRadiance = PrimaryIndirectSpecularRadianceHitDistance[compactedCoordinate].xyz;

      unpackDenoiserRadiance(primaryIndirectDiffuseRadiance, cb.primaryIndirectDenoiser);
      unpackDenoiserRadiance(primaryIndirectSpecularRadiance, cb.primaryIndirectDenoiser);
    }
  }

  if (!cb.compositePrimaryDirectDiffuse)
  {
    primaryDirectDiffuseRadiance = vec3(0);
  }
  if (!cb.compositePrimaryDirectSpecular)
  {
    primaryDirectSpecularRadiance = vec3(0);
  }
  if (!cb.compositePrimaryIndirectDiffuse)
  {
    primaryIndirectDiffuseRadiance = vec3(0);
  }
  if (!cb.compositePrimaryIndirectSpecular)
  {
    primaryIndirectSpecularRadiance = vec3(0);
  }

  vec2 bsdfFactor = vec2(1);
  if (cb.enableRtxdi)
  {
    bsdfFactor = BSDFFactor[compactedCoordinate].xy;
  }

  vec2 bsdfFactor2 = vec2(1);
  if (cb.enableReSTIRGI)
  {
    bsdfFactor2 = BSDFFactor2[pixelCoordinate].xy;
  }

  if (cb.enhanceAlbedo && cb.enableReSTIRGI)
  {
    // Note: this is not a reachable path when Sparse Rendering is enabled (bsdfFactor2.x == 1.0f),
    // since only NRC path is supported. Otherwise, this would have to be done for inactive pixels as well.
    PrimaryAlbedo[compactedCoordinate].xyz = primaryAlbedo * sqrt(bsdfFactor2.x);
  }

  vec3 primaryCombinedDiffuseRadiance;
  vec3 primaryCombinedSpecularRadiance;

  if (cb.enableSeparatedDenoisers)
  {
    primaryCombinedDiffuseRadiance = primaryDirectDiffuseRadiance * bsdfFactor.x + primaryIndirectDiffuseRadiance * bsdfFactor2.x;
    primaryCombinedSpecularRadiance = primaryDirectSpecularRadiance * bsdfFactor.y + primaryIndirectSpecularRadiance * bsdfFactor2.y;
  }
  else
  {
    bsdfFactor.x = clamp(bsdfFactor.x, 0.7f, 1.3f);
    bsdfFactor = 0.5f * (bsdfFactor + bsdfFactor2);
    primaryCombinedDiffuseRadiance = primaryDirectDiffuseRadiance * bsdfFactor.x;
    primaryCombinedSpecularRadiance = primaryDirectSpecularRadiance * bsdfFactor.y;
  }

  float roughnessFactor = 1.0f;
  if (cb.demodulateRoughness)
  {
    roughnessFactor = getRoughnessDemodulationFactor(perceptualRoughness, cb.roughnessDemodulationOffset);
  }

  vec3 remodulatedTotalPrimaryRadiance =
    (primaryCombinedDiffuseRadiance * primaryAlbedo +
     primaryCombinedSpecularRadiance * primarySpecularAlbedo / roughnessFactor) * primaryAttenuation;

  if (cb.enableReSTIRGI)
  {
    float specularWeight = pow(perceptualRoughness, cb.pixelHighlightReuseStrength);
    LastFinalOutput[pixelCoordinate] = primaryMiss
      ? vec4(0)
      : vec4(primaryIndirectDiffuseRadiance, calcBt709Luminance(primaryIndirectSpecularRadiance) / roughnessFactor * specularWeight);
  }

  return primaryMiss ? cb.clearColorFinalColor : remodulatedTotalPrimaryRadiance;
}

void loadInputRadiance(
  uint2 pixelCoordinate,
  uvec2 compactedCoordinate,
  GeometryFlags geometryFlags,
  bool pixelIsActive,
  vec3 primaryAlbedo,
  vec3 primarySpecularAlbedo,
  vec3 primaryAttenuation,
  vec3 secondaryAlbedo,
  vec3 secondarySpecularAlbedo,
  vec3 secondaryAttenuation,
  float perceptualRoughness,
  bool primaryMiss,
  out vec3 sharedRadiance,
  out vec3 remodulatedTotalPrimaryRadiance,
  out vec3 remodulatedTotalSecondaryRadiance)
{
  // Shared radiance (emissive + pre-attenuated layers) is addressed by pixel in every mode.
  sharedRadiance = vec3(SharedRadianceRG[pixelCoordinate].xy, SharedRadianceB[pixelCoordinate]);

  // Inactive pixels take default flags with no secondary surface, so this returns zero there.
  remodulatedTotalSecondaryRadiance = loadSecondaryRadiance(
    compactedCoordinate, geometryFlags,
    secondaryAlbedo, secondarySpecularAlbedo, secondaryAttenuation);

  remodulatedTotalPrimaryRadiance = vec3(0);
  if (pixelIsActive)
  {
    remodulatedTotalPrimaryRadiance = loadPrimaryRadiance(
      pixelCoordinate,
      compactedCoordinate,
      primaryAlbedo, primarySpecularAlbedo, primaryAttenuation,
      perceptualRoughness, primaryMiss);
  }
}

void applyAlphaBlendForeground(
  uint2 pixelCoordinate,
  CameraDirections primaryRayDirections,
  vec3 sharedRadiance,
  out vec3 alphaBlendOutput,
  out float backgroundAlpha)
{
  alphaBlendOutput = vec3(0);
  backgroundAlpha = 1.0f;

  // Stochastic alpha blend

  if (cb.enableStochasticAlphaBlend)
  {    
    AlphaBlendSurface surface = AlphaBlendSurface.createFromPacked(AlphaBlendGBuffer[pixelCoordinate], cb.alphaBlendSurfacePackMult);
    vec3 cameraPosition = cameraGetWorldPosition(cb.camera);

    // composite_alpha_blend only writes the radiance where the surface is valid.
    vec4 centerLight = vec4(0.0f);
    if (surface.isValid())
    {
      centerLight = AlphaBlendRadiance[pixelCoordinate];
    }

    bool discardPixel = cb.stochasticAlphaBlendDiscardBlackPixel && all(centerLight.xyz == 0);

    if (!discardPixel && surface.isValid())
    {
      vec3 particleNormal = surface.normal;
      backgroundAlpha = surface.backgroundTransparency;

      vec4 totalLight = vec4(centerLight.xyz, 1);

      if (cb.stochasticAlphaBlendEnableFilter)
      {
        float minHitT = surface.hitT;
        float maxHitT = surface.hitT;
        float4 multilayerLight = totalLight;
        for (int i = 0; i < 25; ++i)
        {
          int2 offset = int2(i % 5, i / 5) - 2;
          if (all(offset == 0))
          {
            continue;
          }
          int2 neighborPixel = clamp(int2(pixelCoordinate) + offset * 2, int2(0), cb.camera.resolution - 1);

          AlphaBlendSurface neighborSurface = AlphaBlendSurface.createFromPacked(AlphaBlendGBuffer[neighborPixel], cb.alphaBlendSurfacePackMult);
          if (neighborSurface.isValid())
          {
            const CameraDirections neighborRayDirections = cameraPixelCoordinateToDirection(cb.camera, neighborPixel.xy);
            vec3 neighborPosition = cameraPosition + neighborSurface.hitT * neighborRayDirections.worldDirection;

            const float transparencyBandwidth = 0.05;
            const float distanceWeight = 0.5;
            float weight = exp(
              -abs(neighborSurface.backgroundTransparency - surface.backgroundTransparency) / transparencyBandwidth +
              // Note: Convert offset to float to avoid need for integer dot product Vulkan feature to be enabled.
              -distanceWeight * dot(float2(offset), float2(offset))
            );

            minHitT = min(minHitT, neighborSurface.hitT);
            maxHitT = max(maxHitT, neighborSurface.hitT);

            vec4 neighborLight = AlphaBlendRadiance[neighborPixel];
            multilayerLight += vec4(neighborLight.xyz * weight, weight);
          }
        }
        multilayerLight.rgb /= multilayerLight.w;

        float depthRange = maxHitT - minHitT;
        float depthBandwidth = 0.05;
        totalLight.xyz = lerp(totalLight.xyz, multilayerLight.xyz, saturate(depthRange / surface.hitT / depthBandwidth));
      }
      alphaBlendOutput = totalLight.xyz;

      if (cb.volumeArgs.enable || cb.volumeArgs.clouds.enable || cb.volumeArgs.air.enable)
      {
        AtmosphereRay ray = createAtmosphereRay<SceneAtmosphereFog>(cb.volumeArgs, CloudPhaseSampler,
          cameraPosition, primaryRayDirections.worldDirection, surface.hitT,
          0, 0, volumeLightingSampleOffset(pixelCoordinate, cb.frameIdx));
        const float3 ambient = ray.hasCloud ? sampleCloudAmbientRadiance() : float3(0);
        const float3 exterior = cb.volumeArgs.air.enable ? CloudAmbientInput.Load(int3(kExteriorAmbientTexel, 0, 0)).rgb : float3(0);
        const AirTables air = { AirTransmittanceInput, AirScatteringInput, AirLinearSampler, exterior };
        prepareDirectFog<SceneAtmosphereFog, SceneAirVisibility>(cb.volumeArgs, air, ray, surface.hitT, false);
        AtmosphereSegment atmosphere = integrateAtmosphereRange<SceneAtmosphereFog, SceneAirVisibility>(cb.volumeArgs, VolumeFilteredRadianceY,
          VolumeFilteredRadianceCoCg,
          CloudWeatherSampler, CloudBaseSampler, CloudDetailSampler, sceneCloudLightingCache(), ray, 0, surface.hitT, ambient, air);
        alphaBlendOutput = (alphaBlendOutput * atmosphere.transmittance + atmosphere.radiance) * (1 - backgroundAlpha);
      }
      else
      {
        const vec4 fogColor = calculateFog(surface.hitT);
        alphaBlendOutput = alphaBlendOutput * (1.0f - fogColor.a) + fogColor.rgb * fogColor.a;
        alphaBlendOutput *= (1 - backgroundAlpha);
      }

      // No sparse compensation scaling: alphaBlendOutput is already a dense per-pixel signal.
      // composite_alpha_blend writes AlphaBlendRadiance at every valid surface,
      // and it undoes the sparse scale of the neighbor radiance it samples, so there are no sparse holes to compensate for.
      // Applying radianceScale here would over-count active pixels and amplify surfaces seen
      // through alpha-blended particles.

      if (surface.hasEmissive)
      {
        alphaBlendOutput += sharedRadiance;
      }
    }

    updateAlphaBlendDebugView(pixelCoordinate, surface);
  }

}

float applyFog(
  float viewDistance,
  float radianceScale,
  inout vec3 radianceOutput)
{
  if (cb.volumeArgs.enable)
  {
    return 1.0f; // Volumetric fog is applied in volume integration
  }

  // Todo: Using view distance is a bit of a hack here, the primary emissive contribution will not be fully weighted correctly
  // as emissive hits will be over-attenuated.
  vec4 fogColor = calculateFog(viewDistance);

  if (cb.sparseRenderingArgs.mode != SparseRenderingMode::Off)
  {
    fogColor.xyz *= radianceScale;
  }

  // Blend fog over output
  radianceOutput = lerp(radianceOutput, fogColor.rgb, fogColor.a);

  return 1.0f - fogColor.a;
}

// Sparse rendering scale for sky and fog in-scatter: 1 / rate at active sparse misses, 0 at inactive ones, otherwise 1.
float calculateRadianceScale(uint2 pixelCoordinate, bool pixelIsActive, bool primaryMiss)
{
  // Hits blend fog at every pixel, so only sparse misses need a scale.
  if (cb.sparseRenderingArgs.mode == SparseRenderingMode::Off ||
      !primaryMiss ||
      !cb.sparseRenderingArgs.enableSparsePrimaryRayMissComposition)
  {
    return 1.f;
  }

  if (!pixelIsActive)
  {
    // Inactive misses get no sky or fog in-scatter; active misses carry both at 1 / rate for ray reconstruction.
    return 0.f;
  }

  return calculateRadianceScaleFromSamplingRate(SparseRenderingPixelSamplingRate[pixelCoordinate]);
}

void resolveSpecularMotionGuide(uint2 pixel, uint2 compactedPixel, bool active, bool primaryMiss,
  GeometryFlags flags, float linearViewZ, float perceptualRoughness)
{
  if (!cb.useRayReconstruction || validRRSpecularMotion(RayReconstructionSpecularMotion[pixel]))
  {
    return;
  }
  const float2 primaryMotion = RayReconstructionPrimaryMotion[pixel];
  float2 motion = primaryMotion;
  if (cb.estimateRRSpecularMotionFromHitDistance && active && !primaryMiss && !flags.performedAnyPSR() &&
      perceptualRoughness < kRRPlanarMotionMaxPerceptualRoughness &&
      (cb.enableReSTIRGI || !flags.firstSampledLobeUsesDiffuseSignal))
  {
    const float hitDistance = PrimaryIndirectSpecularRadianceHitDistance[compactedPixel].a;
    if (hitDistance > 0.0f && isfinite(hitDistance))
    {
      motion = estimateRRSpecularMotion(cb.camera, pixel, linearViewZ, hitDistance, primaryMotion);
    }
  }
  RayReconstructionSpecularMotion[pixel] = motion;
}

vec4 compositeResult(
  uint2 pixelCoordinate,
  uvec2 compactedCoordinate,
  bool pixelIsActive,
  GeometryFlags geometryFlags,
  float primaryLinearViewZ,
  bool primaryMiss,
  float primaryCloudTransmittance,
  out float controlMaskTransmittance)
{
  // Load GBuffer Information.
  // Inactive pixels have no compacted slot.
  // The primary reads are therefore gated on activity, and the default flags of inactive pixels skip the secondary reads.
  vec3 primaryAttenuation = vec3(0);
  vec3 primaryAlbedo = vec3(0);
  vec3 primarySpecularAlbedo = vec3(0);
  float perceptualRoughness = 0.0f;
  vec3 secondaryAttenuation = vec3(0);
  vec3 secondaryAlbedo = vec3(0);
  vec3 secondarySpecularAlbedo = vec3(0);
  if (geometryFlags.secondarySurfaceMask)
  {
    secondaryAttenuation = unpackSceneAttenuation(imageLoad(SecondaryAttenuation, ivec2(compactedCoordinate)), cb.enableRaytracedRenderTarget);
    secondaryAlbedo = SecondaryAlbedo[compactedCoordinate].xyz;
    secondarySpecularAlbedo = SecondarySpecularAlbedo[compactedCoordinate].xyz;
  }
  if (pixelIsActive)
  {
    primaryAttenuation = unpackSceneAttenuation(PrimaryAttenuation[compactedCoordinate], cb.enableRaytracedRenderTarget);
    primaryAlbedo = PrimaryAlbedo[compactedCoordinate].xyz;
    primarySpecularAlbedo = PrimarySpecularAlbedo[compactedCoordinate].xyz;
    perceptualRoughness = PrimaryVirtualWorldNormalPerceptualRoughness[compactedCoordinate].w;
  }
  resolveSpecularMotionGuide(pixelCoordinate, compactedCoordinate, pixelIsActive, primaryMiss,
    geometryFlags, primaryLinearViewZ, perceptualRoughness);

  // Reconstruct the primary ray direction and view hit distance for the current pixel

  const CameraDirections primaryRayDirections = cameraPixelCoordinateToDirection(cb.camera, pixelCoordinate);
  const vec3 viewPosition = cameraReconstructViewPosition(cb.camera, primaryRayDirections.viewDirection, primaryLinearViewZ);
  // Note: Should be equal to the virtual hit distance just without needing to read it (since we need the linear view Z in world space for
  // other calculations here anyways and can just use it to reconstruct this).
  const float viewDistance = length(viewPosition);

  vec3 sharedRadiance;
  vec3 remodulatedTotalPrimaryRadiance;
  vec3 remodulatedTotalSecondaryRadiance;

  vec3 alphaBlendOutput;
  float backgroundAlpha;
  vec3 radianceOutput;
  vec3 sharedFinalOutput;

  const float radianceScale = calculateRadianceScale(pixelCoordinate, pixelIsActive, primaryMiss);

  // Load Input Radiance
  loadInputRadiance(
    pixelCoordinate, compactedCoordinate, geometryFlags, pixelIsActive,
    primaryAlbedo, primarySpecularAlbedo, primaryAttenuation,
    secondaryAlbedo, secondarySpecularAlbedo, secondaryAttenuation,
    perceptualRoughness, primaryMiss,
    sharedRadiance,
    remodulatedTotalPrimaryRadiance, remodulatedTotalSecondaryRadiance);

  // Keep the weighted contributions inspectable before fog, denoising and tonemapping.
  switch (cb.debugViewIdx)
  {
  case DEBUG_VIEW_COMPOSITE_SECONDARY_RADIANCE:
    storeInDebugView(pixelCoordinate, remodulatedTotalSecondaryRadiance);
    break;
  case DEBUG_VIEW_SECONDARY_ATTENUATION:
    storeInDebugView(pixelCoordinate, secondaryAttenuation);
    break;
  case DEBUG_VIEW_COMPOSITE_SHARED_RADIANCE:
    storeInDebugView(pixelCoordinate, sharedRadiance);
    break;
  case DEBUG_VIEW_COMPOSITE_PRIMARY_RADIANCE:
    storeInDebugView(pixelCoordinate, remodulatedTotalPrimaryRadiance);
    break;
  }

  applyAlphaBlendForeground(pixelCoordinate, primaryRayDirections, sharedRadiance, alphaBlendOutput, backgroundAlpha);
  radianceOutput = remodulatedTotalSecondaryRadiance;

  // Calculate final combined radiance output
  // Note: The primary hit accumulated radiance value is not affected by the throughput (rather takes attenuation into account
  // while accumulating already), so it can be added in here without issue.
  radianceOutput += remodulatedTotalPrimaryRadiance;

  // Note: Shared radiance should always be pre-attenuated so no need to factor that in here - it contains multiple layers of signal so each contribution must be attenuated inline.
  radianceOutput += sharedRadiance;

  vec3 controlMaskVolumeAttenuation = vec3(1);
  if (cb.enableDlssNrVolumetricControlMask || cb.debugViewIdx == DEBUG_VIEW_PRIMARY_VOLUME_TRANSMITTANCE)
  {
    float3 origin = cameraGetWorldPosition(cb.camera);
    vec3 fogAttenuation = SceneAtmosphereFog.transmittance(cb.volumeArgs, origin, primaryRayDirections.worldDirection,
      primaryMiss ? floatMax : viewDistance);
    controlMaskVolumeAttenuation = fogAttenuation * primaryCloudTransmittance;
    if (cb.debugViewIdx == DEBUG_VIEW_PRIMARY_VOLUME_TRANSMITTANCE) storeInDebugView(pixelCoordinate, fogAttenuation);
  }
  if (cb.debugViewIdx == DEBUG_VIEW_CLOUD_LIGHT_IRRADIANCE)
  {
    const CloudArgs cloudArgs = cb.volumeArgs.clouds;
    storeInDebugView(pixelCoordinate, cloudLightIrradiance(cloudArgs.lights[0], cloudArgs.baseHeight)
      + cloudLightIrradiance(cloudArgs.lights[1], cloudArgs.baseHeight));
  }

  // Apply fog
  const float fogTransmittance = applyFog(viewDistance, radianceScale, radianceOutput);
  controlMaskTransmittance = calcBt709Luminance(saturate(controlMaskVolumeAttenuation));
  controlMaskTransmittance *= fogTransmittance * backgroundAlpha;

  if (cb.enableCoverageAov != 0) {
    PrimaryCoverage[pixelCoordinate] = saturate(1.0f - PrimaryCoverage[pixelCoordinate] * backgroundAlpha);
  }

  // Combine the alpha-blended foreground with the background before upscaling.
  return vec4(radianceOutput * backgroundAlpha + alphaBlendOutput, 1.f);
}

[shader("compute")]
[numthreads(COMPOSITE_THREAD_GROUP_WIDTH, COMPOSITE_THREAD_GROUP_HEIGHT, 1)]
void main(uint2 threadIndex : SV_DispatchThreadID, uint2 localIndex : SV_GroupThreadID)
{
  // Launched over the screen grid even with sparse rendering on,
  // because inactive pixels are still composited and the debug views below need every pixel.
  if (any(threadIndex >= cb.camera.resolution))
  {
    return;
  }

  uvec2 pixelCoordinate;
  uvec2 compactedCoordinate;
  const bool pixelIsActive = loadPixelCoordinate(
    threadIndex, ActiveLocalPixelCoords, TileActiveCounts,
    cb.camera.resolution, cb.sparseRenderingArgs,
    pixelCoordinate, compactedCoordinate);

  // Takes the resolved coordinates rather than the dispatch index, because the compaction table permutes pixels within each tile.
  preCompositeDebugView(pixelCoordinate, compactedCoordinate, pixelIsActive);

  // Load GBuffer Information.
  // Linear view Z is per pixel.
  // SharedFlags is compacted, so inactive pixels take default flags,
  // which have no PSR and no secondary surface and therefore also skip the secondary reads below.
  GeometryFlags geometryFlags = geometryFlagsDecode(uint16_t(0));
  if (pixelIsActive)
  {
    geometryFlags = geometryFlagsReadFromGBuffer(compactedCoordinate, SharedFlags);
  }
  const float primaryLinearViewZ = PrimaryLinearViewZ[pixelCoordinate];
  // Note: Relying on the same sentinel value outputted to the linear view Z which NRD relies on, so this is safe (and lets us not have to read
  // in the cone radius texture which typically contains the flag we use to determine this).
  bool primaryMiss = primaryLinearViewZ == cb.primaryDirectMissLinearViewZ
                     && !geometryFlags.performedAnyPSR();  // must not be PSR

  // Inactive pixels take default flags, so a PSR lobe that missed would pass the check above.
  if (primaryMiss && !pixelIsActive && usesPrimaryRayMissFlag(cb.sparseRenderingArgs))
  {
    primaryMiss = packedFlagGet(PrimarySurfaceFlags[pixelCoordinate], kPrimarySurfaceFlagPrimaryRayMiss);
  }

  float controlMaskTransmittance;
  const float4 surfaceControlMask = cb.enableDlssNrVolumetricControlMask ? DlssNrControlMask[pixelCoordinate] : 1.0f.xxxx;
  vec4 finalOutput = compositeResult(
    pixelCoordinate, compactedCoordinate, pixelIsActive, geometryFlags, primaryLinearViewZ, primaryMiss,
    surfaceControlMask.a, controlMaskTransmittance);

  if (cb.enableDlssNrVolumetricControlMask)
  {
    // Fog and alpha-blended volumetrics carry no stable surface detail for DLSS-NR to enhance.
    // Transmittance preserves the surface controls in clear regions and suppresses them as fog becomes opaque.
    DlssNrControlMask[pixelCoordinate] = vec4(surfaceControlMask.rgb * controlMaskTransmittance, 1.f);
  }

  FinalOutput[pixelCoordinate] = accumulate(pixelCoordinate, finalOutput, cb.accumulationArgs, true, AccumulatedFinalOutput);

  if (cb.useRayReconstruction && primaryMiss && (cb.volumeArgs.clouds.enable || cb.volumeArgs.air.enable))
  {
    // The directional sky cache uses full scattering quadrature. Feed its
    // stable RGB to RR without copying the stochastic color into a guide.
    const float3 direction = cameraPixelCoordinateToDirection(cb.camera, pixelCoordinate).worldDirection;
    const float2 skyUv = cloudSkyUv(cb.volumeArgs.clouds, direction);
    const float3 sky = StableSky.SampleLevel(float3(skyUv, kCloudSkyIrradianceLayer), 0).rgb;
    const float4 guide = float4(rrStableSkyAlbedo(sky), 0.0f);
    if (cb.sparseRenderingArgs.mode == SparseRenderingMode::Off)
    {
      PrimaryAlbedo[pixelCoordinate] = guide;
    }
    else
    {
      RrDiffuseGuide[pixelCoordinate] = guide;
    }
  }

  // Note: we only debug output for active pixels
  postCompositeDebugView(pixelCoordinate, geometryFlags, pixelIsActive);
}

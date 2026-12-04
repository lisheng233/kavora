/*
* Copyright (c) 2022-2025, NVIDIA CORPORATION. All rights reserved.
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
#pragma once

#if defined(__cplusplus) || defined(KAVORA_DECLARE_VOLUME_PARAMETERS)
#include "rtx/utility/shader_types.h"
#ifdef __cplusplus
#include "rtx/pass/cloud_args.h"
#include "rtx/pass/air_args.h"
#define VOLUME_PARAMETER
#else
import "rtx/pass/cloud_parameters.slang";
import "rtx/pass/air_parameters.slang";
#define VOLUME_PARAMETER public
#endif

VOLUME_PARAMETER static const float kGroundMistDetailFrequency = 3.1f;
VOLUME_PARAMETER static const uint kFogLightingRayTraced = 0;
VOLUME_PARAMETER static const uint kFogLightingPrimary = 1;
VOLUME_PARAMETER static const uint kFogLightingDistance = 2;

// Shared optical parameters and world frame of the volume radiance field.
VOLUME_PARAMETER struct VolumeArgs {
  VOLUME_PARAMETER CloudArgs clouds;
  VOLUME_PARAMETER AirArgs air;

  VOLUME_PARAMETER vec3 attenuationCoefficient;
  VOLUME_PARAMETER uint16_t enable;
  VOLUME_PARAMETER uint16_t enableAtmosphere;

  VOLUME_PARAMETER vec3 scatteringCoefficient;
  VOLUME_PARAMETER float volumetricFogAnisotropy;

  VOLUME_PARAMETER vec3 ambientRadiance;
  VOLUME_PARAMETER float maxAttenuationDistanceForNoAtmosphere;

  VOLUME_PARAMETER vec3 sceneUpDirection;
  VOLUME_PARAMETER float heightFogBaseHeight;

  VOLUME_PARAMETER vec3 weatherSphereTop;
  VOLUME_PARAMETER float weatherSphereRadius;

  VOLUME_PARAMETER vec3 fogCacheCamera;
  VOLUME_PARAMETER uint fogCacheMaxSamples;

  VOLUME_PARAMETER int2 fogSceneOrigin;
  VOLUME_PARAMETER uint16_t enableNoiseFieldDensity;
  VOLUME_PARAMETER uint16_t hasTranslucentGeometry;
  VOLUME_PARAMETER uint16_t heightFogLowerFalloff;
  VOLUME_PARAMETER uint16_t fogLighting;

  VOLUME_PARAMETER float heightFogFalloff;
  VOLUME_PARAMETER float densityTimeMS;
  VOLUME_PARAMETER uint fogIntegrationMode;
  VOLUME_PARAMETER uint fogIntegrationPixelStride;

  VOLUME_PARAMETER float noiseFieldSubStepSize;
  VOLUME_PARAMETER uint noiseFieldOctaves;
  VOLUME_PARAMETER float noiseFieldTimeScale;
  VOLUME_PARAMETER float noiseFieldDensityScale;

  VOLUME_PARAMETER float noiseFieldDensityExponent;
  VOLUME_PARAMETER float noiseFieldInitialFrequency;
  VOLUME_PARAMETER float noiseFieldLacunarity;
  VOLUME_PARAMETER float noiseFieldGain;

  VOLUME_PARAMETER float groundMistExtinction;
  VOLUME_PARAMETER float groundMistBaseHeight;
  VOLUME_PARAMETER float groundMistFalloff;
  VOLUME_PARAMETER float groundMistRegionSize;
  VOLUME_PARAMETER vec4 groundMistNoisePhase;

  VOLUME_PARAMETER vec3 waterExtinction;
  VOLUME_PARAMETER float waterAnisotropy;
  VOLUME_PARAMETER vec3 waterScattering;
  VOLUME_PARAMETER uint waterScatters;
};

VOLUME_PARAMETER inline bool hasLitFog(VolumeArgs args) {
  return args.enable != 0 && args.fogLighting != kFogLightingDistance;
}

VOLUME_PARAMETER inline bool usesVolumeNrc(VolumeArgs args) {
  return hasLitFog(args) || args.waterScatters != 0;
}

VOLUME_PARAMETER inline bool usesPsrFogQueries(VolumeArgs args) {
  return args.fogLighting != kFogLightingPrimary && usesVolumeNrc(args);
}

#undef VOLUME_PARAMETER

#ifdef __cplusplus
// We're packing these into a constant buffer (see: raytrace_args.h), so need to remain aligned
static_assert((sizeof(VolumeArgs) & 15) == 0);
#endif
#else
import "rtx/pass/volume_parameters.slang";
#endif

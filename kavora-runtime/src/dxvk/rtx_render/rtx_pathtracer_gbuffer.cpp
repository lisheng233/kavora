/*
* Copyright (c) 2023-2026, NVIDIA CORPORATION. All rights reserved.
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
#include <algorithm>

#include "rtx_voxel_coverage_shader.h"
#include "rtx_pathtracer_gbuffer.h"
#include "dxvk_device.h"
#include "rtx_shader_manager.h"
#include "rtx_options.h"
#include "rtx_asset_exporter.h"
#include "rtx_composite.h"
#include "rtx_debug_view.h"
#include "rtx_neural_radiance_cache.h"
#include "rtx_spatially_hashed_radiance_cache.h"

#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/pass/volumetrics/volume_sky_sampling.h"
#include "rtx/pass/gbuffer/gbuffer_water_bindings.h"
#include "rtx/pass/gbuffer/primary_haze_cache.h"
#include "rtx/concept/surface_material/surface_material_hitgroup.h"

#include <rtx_shaders/gbuffer_rayquery_variants.h>
#include <rtx_shaders/gbuffer_psr_prepare.h>
#include <rtx_shaders/gbuffer_primary_trace.h>
#include <rtx_shaders/gbuffer_primary_atmosphere.h>
#include <rtx_shaders/gbuffer_haze_columns.h>
#include <rtx_shaders/gbuffer_haze_radiance.h>
#include <rtx_shaders/gbuffer_psr_fog_radiance.h>
#include <rtx_shaders/gbuffer_primary_queue_args.h>
#include <rtx_shaders/gbuffer_atmosphere.h>
#include <rtx_shaders/gbuffer_psr_queue_args.h>
#include <rtx_shaders/gbuffer_psr_queue_shade_variants.h>
#include <rtx_shaders/gbuffer_decal_prepare_variants.h>
#include <rtx_shaders/gbuffer_traversal_miss.h>

#include "dxvk_scoped_annotation.h"
#include "rtx_context.h"
#include "rtx_sparse_rendering.h"

namespace dxvk {

  std::optional<DxvkPathtracerGbuffer::WaterOpticsCapture> DxvkPathtracerGbuffer::waterOpticsCapture(uint32_t frame) const {
    if (m_waterOpticsFrame != frame) {
      return std::nullopt;
    }
    return WaterOpticsCapture { m_waterOptics[frame & 1u], m_waterOptics[(frame & 1u) ^ 1u], m_waterSurfaceId };
  }

  // Defined within an unnamed namespace to ensure unique definition across binary
  namespace {
    uint32_t hazeColumnStride(const VolumeArgs& volume) {
      return volume.fogIntegrationMode == 1
        ? volume.fogIntegrationPixelStride : GBUFFER_HAZE_COLUMN_STRIDE;
    }

    class GbufferRayGenShader : public ManagedShader {
    public:
      BINDLESS_ENABLED()

      PUSH_CONSTANTS(GbufferPushConstants)

      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS

        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_PATH_STORAGE)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_PATH_QUEUE)
        { GBUFFER_BINDING_FG_FOREGROUND_GUIDE, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, VK_IMAGE_VIEW_TYPE_2D,
          VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT },
        SAMPLER(GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
#define GBUFFER_WATER_LAYOUT(binding, descriptor, type, name, view) descriptor(binding)
        GBUFFER_WATER_IMAGES(GBUFFER_WATER_LAYOUT)
        RW_TEXTURE2D(GBUFFER_BINDING_WATER_OPTICS_CURRENT)
        TEXTURE2D(GBUFFER_BINDING_WATER_OPTICS_PREVIOUS)
        RW_TEXTURE2D(GBUFFER_BINDING_WATER_ENDPOINT_CURRENT)
        TEXTURE2D(GBUFFER_BINDING_WATER_ENDPOINT_PREVIOUS)
        RW_TEXTURE2D(GBUFFER_BINDING_WATER_SURFACE_ID)
        SAMPLER(GBUFFER_BINDING_SKY_BACKGROUND_SAMPLER)
        RW_TEXTURE2D(GBUFFER_BINDING_RR_REFLECTION_GUIDE)
        RW_TEXTURE2D(GBUFFER_BINDING_CAMERA_FOG_GUIDE)
#undef GBUFFER_WATER_LAYOUT
        SAMPLER(GBUFFER_BINDING_WATER_TILE_SAMPLER)
        SAMPLER(GBUFFER_BINDING_WATER_CLIP_SAMPLER)
        STRUCTURED_BUFFER(GBUFFER_BINDING_RAIN_GROUND_COLUMNS)

        SAMPLER3D(GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT)
        TEXTURE2D(VOLUME_FOG_SKY_MOMENTS_BINDING)

        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_BINDING_SHARC_HASH_ENTRIES_INPUT_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_BINDING_SHARC_ACCUMULATION_INPUT_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_BINDING_SHARC_RESOLVED_INPUT_OUTPUT)
        TEXTURE2D(GBUFFER_BINDING_COMPACTED_PIXEL_INDICES_INPUT)
        TEXTURE2D(GBUFFER_BINDING_RADIANCE_CACHE_UPDATE_QUERY_RESERVOIR_INPUT)
        TEXTURE2D(GBUFFER_BINDING_TILE_ACTIVE_COUNTS_INPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_FLAGS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_RADIANCE_RG_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_RADIANCE_B_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_INTEGRATION_SURFACE_PDF_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_MATERIAL_DATA0_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_MATERIAL_DATA1_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_MEDIUM_STATE_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_TEXTURE_COORD_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_SURFACE_INDEX_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_SUBSURFACE_DATA_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_SUBSURFACE_DIFFUSION_PROFILE_DATA_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_ATTENUATION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_WORLD_SHADING_NORMAL_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_PERCEPTUAL_ROUGHNESS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_LINEAR_VIEW_Z_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_ALBEDO_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_BASE_REFLECTIVITY_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_VIRTUAL_MVEC_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_SCREEN_SPACE_MOTION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_VIRTUAL_WORLD_SHADING_NORMAL_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_VIRTUAL_WORLD_SHADING_NORMAL_DENOISING_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_HIT_DISTANCE_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_VIEW_DIRECTION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_CONE_RADIUS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_POSITION_ERROR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_SHADOW_TERMINATOR_FIX_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_OBJECT_PICKING_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_RAW_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_TEXCOORDS_RAW_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_NORMAL_F32_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_COVERAGE_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_ATTENUATION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_WORLD_SHADING_NORMAL_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_PERCEPTUAL_ROUGHNESS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_LINEAR_VIEW_Z_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_ALBEDO_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_BASE_REFLECTIVITY_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_VIRTUAL_MVEC_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_VIRTUAL_WORLD_SHADING_NORMAL_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_VIRTUAL_WORLD_SHADING_NORMAL_DENOISING_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_HIT_DISTANCE_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_VIEW_DIRECTION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_CONE_RADIUS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_WORLD_POSITION_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SECONDARY_POSITION_ERROR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_SURFACE_FLAGS_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_DISOCCLUSION_THRESHOLD_MIX_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_DEPTH_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_BIAS_CURRENT_COLOR_MASK_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_ALPHA_BLEND_GBUFFER_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_ALPHA_BLEND_TRANSPORT)
        SAMPLER2D(GBUFFER_BINDING_SKYMATTE)
        SAMPLERCUBE(GBUFFER_BINDING_SKYPROBE)

        RW_TEXTURE2D(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_0)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_1)

        RW_TEXTURE2D(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_2)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_TRANSMISSION_PSR_DATA_STORAGE)

        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_DEPTH_DLSSRR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_NORMAL_DLSSRR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_RR_SPECULAR_MOTION)
        RW_TEXTURE2D(GBUFFER_BINDING_DLSS_NR_CONTROL_MASK_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_FLAGS_DENSE_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_ALBEDO_DLSSRR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_SPECULAR_ALBEDO_DLSSRR_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_COMPACTED_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_PRIMARY_WORLD_SHADING_NORMAL_DENSE_OUTPUT)

        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_NRC_QUERY_PATH_INFO_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_NRC_TRAINING_PATH_INFO_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_NRC_TRAINING_PATH_VERTICES_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_NRC_QUERY_RADIANCE_PARAMS_OUTPUT)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_NRC_COUNTERS_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_NRC_QUERY_PATH_DATA0_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_NRC_QUERY_PATH_DATA1_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_NRC_TRAINING_PATH_DATA1_OUTPUT)

        RW_TEXTURE2D(GBUFFER_BINDING_RADIANCE_CACHE_UPDATE_GBUFFER_SURFACE_RADIANCE_RG_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_RADIANCE_CACHE_UPDATE_GBUFFER_SURFACE_RADIANCE_B_OUTPUT)

      END_PARAMETER()
    };

    class GbufferTraversalMissShader : public ManagedShader {
      SHADER_SOURCE(GbufferTraversalMissShader, VK_SHADER_STAGE_MISS_BIT_KHR, gbuffer_traversal_miss)

      BEGIN_PARAMETER()
      END_PARAMETER()
    };

    class GbufferHazeRadianceShader : public ManagedShader {
      SHADER_SOURCE(GbufferHazeRadianceShader, VK_SHADER_STAGE_COMPUTE_BIT, gbuffer_haze_radiance)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        SAMPLER(GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
        RW_STRUCTURED_BUFFER(GBUFFER_BINDING_PATH_STORAGE)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GbufferHazeRadianceShader);

    class GbufferPsrFogRadianceShader : public ManagedShader {
      SHADER_SOURCE(GbufferPsrFogRadianceShader, VK_SHADER_STAGE_COMPUTE_BIT, gbuffer_psr_fog_radiance)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        SAMPLER(GBUFFER_BINDING_LINEAR_WRAP_SAMPLER)
        STRUCTURED_BUFFER(GBUFFER_BINDING_PATH_STORAGE)
        STRUCTURED_BUFFER(GBUFFER_BINDING_VOLUME_NRC_WEIGHTS)
        SAMPLER3D(GBUFFER_BINDING_VOLUME_NRC_ENCODING)
        TEXTURE2D(VOLUME_FOG_SKY_MOMENTS_BINDING)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_RADIANCE_RG_OUTPUT)
        RW_TEXTURE2D(GBUFFER_BINDING_SHARED_RADIANCE_B_OUTPUT)
        SAMPLER3D(GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GbufferPsrFogRadianceShader);

    class GbufferAtmosphereShader : public ManagedShader {
      SHADER_SOURCE(GbufferAtmosphereShader, VK_SHADER_STAGE_CALLABLE_BIT_KHR, gbuffer_atmosphere)

      BEGIN_PARAMETER()
      END_PARAMETER()
    };

    constexpr uint32_t kGbufferVariantSER = 1u << 2;
    constexpr uint32_t kGbufferVariantLeanPSRFeatures = 1u << 4;
    constexpr uint32_t kGbufferVariantDebugFeatures = 1u << 6;
    constexpr uint32_t kGbufferVariantNRC = 1u << 7;
    constexpr uint32_t kGbufferVariantSHARC = 1u << 8;
    constexpr uint32_t kGbufferVariantRRPSRFeatures = 1u << 9;
    constexpr uint32_t kGbufferVariantPSRStart = 1u << 11;

    constexpr uint32_t kGbufferDecalPrepareVariantDebug = 1u << 0;

    constexpr uint32_t kGbufferRayQueryFeatureRaytracedRenderTarget = 1u << 0;
    constexpr uint32_t kGbufferRayQueryFeatureStochasticAlpha = 1u << 1;
    constexpr uint32_t kGbufferRayQueryFeatureVariantNRC = 1u << 10;
    constexpr uint32_t kGbufferRayQueryFeatureVariantSHARC = 1u << 11;
    constexpr uint32_t kGbufferRayQueryContinuation = 1u << 12;
    constexpr uint32_t kGbufferRayQueryFeatureVariantCount =
      RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_DEBUG + 1u;

    static_assert(RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_NO_PSR == 0u);
    static_assert(RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_INLINE == 4u);
    static_assert(RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE == 8u);
    static_assert(RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_DEBUG == 10u);

    constexpr uint32_t getPsrFeatureVariantKey(
      const uint32_t features) {
      switch (features) {
      case RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_DEBUG:
        return kGbufferVariantDebugFeatures;
      case RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_LEAN_PSR:
        return kGbufferVariantLeanPSRFeatures;
      case RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_RR_PSR:
        return kGbufferVariantRRPSRFeatures;
      default:
        return 0u;
      }
    }

    constexpr uint32_t getGbufferVariantKey(
      const uint32_t features,
      const bool nrcEnabled,
      const bool sharcEnabled) {
      assert(!(nrcEnabled && sharcEnabled));
      return
        getPsrFeatureVariantKey(features) |
        (nrcEnabled ? kGbufferVariantNRC : 0u) |
        (sharcEnabled ? kGbufferVariantSHARC : 0u);
    }

    constexpr uint32_t selectPsrFeatureVariant(
      const bool debugViewEnabled,
      const bool objectPickingEnabled,
      const bool rayReconstructionEnabled,
      const bool useDefaultFeatureVariant) {
      if (debugViewEnabled || objectPickingEnabled) {
        return RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_DEBUG;
      }

      if (useDefaultFeatureVariant) {
        return RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_NONE;
      }

      return rayReconstructionEnabled
        ? RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_RR_PSR
        : RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_LEAN_PSR;
    }

    constexpr uint32_t getGbufferRayQueryFeatureMask(
      const bool raytracedRenderTargetEnabled,
      const bool stochasticAlphaEnabled) {
      return
        (raytracedRenderTargetEnabled ? kGbufferRayQueryFeatureRaytracedRenderTarget : 0u) |
        (stochasticAlphaEnabled ? kGbufferRayQueryFeatureStochasticAlpha : 0u);
    }

    constexpr uint32_t getGbufferRayQueryPSRPrepareFeatureMask(
      const uint32_t featureMask) {
      return (featureMask & kGbufferRayQueryFeatureStochasticAlpha) >> 1u;
    }

    constexpr uint32_t selectGbufferRayQueryFeatureVariant(
      const bool debugViewEnabled,
      const bool objectPickingEnabled,
      const bool psrEnabled,
      const bool usePSRPrepare,
      const bool raytracedRenderTargetEnabled,
      const bool stochasticAlphaEnabled) {
      if (debugViewEnabled || objectPickingEnabled) {
        return RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_DEBUG;
      }

      const uint32_t featureMask = getGbufferRayQueryFeatureMask(
        raytracedRenderTargetEnabled,
        stochasticAlphaEnabled);

      if (!psrEnabled) {
        return RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_NO_PSR + featureMask;
      }

      if (usePSRPrepare) {
        return RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE +
          getGbufferRayQueryPSRPrepareFeatureMask(featureMask);
      }

      return RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_INLINE + featureMask;
    }

    constexpr uint32_t getGbufferRayQueryMatrixVariantKey(
      const uint32_t features,
      const uint32_t radianceCache) {
      return
        features |
        (radianceCache == RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_RADIANCE_CACHE_NRC ? kGbufferRayQueryFeatureVariantNRC : 0u) |
        (radianceCache == RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_RADIANCE_CACHE_SHARC ? kGbufferRayQueryFeatureVariantSHARC : 0u);
    }

    constexpr uint32_t getGbufferRayQueryVariantKey(
      const uint32_t features,
      const bool nrcEnabled,
      const bool sharcEnabled) {
      assert(!(nrcEnabled && sharcEnabled));
      return
        features |
        (nrcEnabled ? kGbufferRayQueryFeatureVariantNRC : 0u) |
        (sharcEnabled ? kGbufferRayQueryFeatureVariantSHARC : 0u);
    }

    constexpr uint32_t getGbufferDecalPrepareMatrixVariantKey(
      const uint32_t debug) {
      return
        (debug == RTX_SHADER_VARIANT_MATRIX_GBUFFER_DECAL_PREPARE_DEBUG_DEBUG ? kGbufferDecalPrepareVariantDebug : 0u);
    }

    constexpr uint32_t getGbufferDecalPrepareVariantKey(
      const bool debugViewEnabled,
      const bool objectPickingEnabled) {
      return
        (debugViewEnabled || objectPickingEnabled ? kGbufferDecalPrepareVariantDebug : 0u);
    }

    Rc<DxvkShader> getGbufferRayQueryComputeShader(const uint32_t key, bool continuation = false) {
      switch (key | (continuation ? kGbufferRayQueryContinuation : 0u)) {
#define GBUFFER_RAYQUERY_COMPUTE_CASE(features, phase, radianceCache, code) \
        case getGbufferRayQueryMatrixVariantKey(features, radianceCache) \
          | (phase == RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_PHASE_CONTINUE ? kGbufferRayQueryContinuation : 0u): \
          return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, code);
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_RADIANCE_CACHE_NONE_COMP(GBUFFER_RAYQUERY_COMPUTE_CASE)
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_RADIANCE_CACHE_NRC_COMP(GBUFFER_RAYQUERY_COMPUTE_CASE)
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_RADIANCE_CACHE_SHARC_COMP(GBUFFER_RAYQUERY_COMPUTE_CASE)
#undef GBUFFER_RAYQUERY_COMPUTE_CASE
        default:
          assert(false && "Invalid GBuffer RayQuery compute shader variant");
          return nullptr;
      }
    }

    Rc<DxvkShader> getGbufferPrimaryTraceComputeShader() {
      return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_primary_trace);
    }

    Rc<DxvkShader> getGbufferHazeColumnsComputeShader() {
      return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_haze_columns);
    }

    Rc<DxvkShader> getGbufferPrimaryAtmosphereComputeShader() {
      return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_primary_atmosphere);
    }

    Rc<DxvkShader> getGbufferPSRQueueShadeShader(const uint32_t features,
      const bool nrcEnabled, const bool sharcEnabled, const bool serEnabled, const bool firstBounce) {
      const uint32_t key = getGbufferVariantKey(features, nrcEnabled, sharcEnabled)
        | (serEnabled ? kGbufferVariantSER : 0u)
        | (firstBounce ? kGbufferVariantPSRStart : 0u);
      switch (key) {
#define GBUFFER_PSR_QUEUE_SHADE_CASE(feature, phase, pipeline, cache, code) \
        case getGbufferVariantKey(feature, \
          cache == RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_RADIANCE_CACHE_NRC, \
          cache == RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_RADIANCE_CACHE_SHARC) \
          | (pipeline == RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_PIPELINE_RAYGEN_SER ? kGbufferVariantSER : 0u) \
          | (phase == RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_PHASE_START ? kGbufferVariantPSRStart : 0u): \
          return GET_SHADER_VARIANT(VK_SHADER_STAGE_RAYGEN_BIT_KHR, GbufferRayGenShader, code);
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_PIPELINE_RAYGEN_RGEN(GBUFFER_PSR_QUEUE_SHADE_CASE)
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_PIPELINE_RAYGEN_SER_RGEN(GBUFFER_PSR_QUEUE_SHADE_CASE)
#undef GBUFFER_PSR_QUEUE_SHADE_CASE
        default:
          assert(false && "Invalid PSR queue shader variant");
          return nullptr;
      }
    }

    DxvkRaytracingPipelineShaders getGbufferPSRQueuePipeline(
      const uint32_t features, const bool nrcEnabled, const bool sharcEnabled,
      const bool serEnabled, const bool firstBounce) {
      DxvkRaytracingPipelineShaders pipeline;
      pipeline.addGeneralShader(getGbufferPSRQueueShadeShader(
        features, nrcEnabled, sharcEnabled, serEnabled, firstBounce));
      pipeline.addGeneralShader(GbufferAtmosphereShader::getShader());
      if (serEnabled) {
        pipeline.addGeneralShader(GbufferTraversalMissShader::getShader());
        pipeline.addHitGroup(nullptr, OrderedCoverageAnyHitShader::getTraversalShader(), nullptr);
      }
      pipeline.debugName = firstBounce ? "PSR first bounce" : "PSR queued shading";
      return pipeline;
    }

    Rc<DxvkShader> getGbufferPSRPrepareComputeShader() {
      return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_psr_prepare);
    }

    Rc<DxvkShader> getGbufferDecalPrepareComputeShader(const uint32_t key) {
      switch (key) {
#define GBUFFER_DECAL_PREPARE_CASE(debug, code) \
        case getGbufferDecalPrepareMatrixVariantKey(debug): \
          return GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, code);
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_DECAL_PREPARE_DEBUG_NONE_COMP(GBUFFER_DECAL_PREPARE_CASE)
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_DECAL_PREPARE_DEBUG_DEBUG_COMP(GBUFFER_DECAL_PREPARE_CASE)
#undef GBUFFER_DECAL_PREPARE_CASE
        default:
          assert(false && "Invalid GBuffer decal prepare shader variant");
          return nullptr;
      }
    }

    void prewarmGbufferDecalPrepareComputeShaders() {
      for (uint32_t key = 0; key < (1u << 1); key++) {
        getGbufferDecalPrepareComputeShader(key);
      }
    }

    void prewarmGbufferRayQueryComputeShaders(
      const bool allVariants,
      const bool nrcEnabled,
      const bool sharcEnabled) {
      const auto prewarmVariant = [](uint32_t features, bool nrc, bool sharc) {
        const bool preparesPsr =
          features == RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE ||
          features == RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE_STOCHASTIC_ALPHA;
        if (preparesPsr && (nrc || sharc)) {
          return;
        }
        const uint32_t key = getGbufferRayQueryVariantKey(features, nrc, sharc);
        getGbufferRayQueryComputeShader(key);
        getGbufferRayQueryComputeShader(key, true);
      };

      if (allVariants) {
        for (uint32_t featureVariant = 0; featureVariant < kGbufferRayQueryFeatureVariantCount; featureVariant++) {
          const int32_t radianceCacheVariantCount = nrcEnabled ? 3 : 2;
          for (int32_t radianceCacheVariant = 0; radianceCacheVariant < radianceCacheVariantCount; radianceCacheVariant++) {
            const bool useNRC = radianceCacheVariant == 2;
            const bool useSHARC = radianceCacheVariant == 1;
            if (useSHARC && !sharcEnabled) {
              continue;
            }
            prewarmVariant(featureVariant, useNRC, useSHARC);
          }
        }

        return;
      }

      const uint32_t featureVariants[] = {
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_NO_PSR,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_NO_PSR + 3u,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_INLINE,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_INLINE + 3u,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_PSR_PREPARE + 1u,
        RTX_SHADER_VARIANT_MATRIX_GBUFFER_RAYQUERY_FEATURES_DEBUG,
      };

      for (const uint32_t featureVariant : featureVariants) {
        prewarmVariant(featureVariant, nrcEnabled, sharcEnabled);
      }
    }

  }

  DxvkPathtracerGbuffer::DxvkPathtracerGbuffer(DxvkDevice* device) : CommonDeviceObject(device) {
  }

  void DxvkPathtracerGbuffer::prewarmShaders(DxvkPipelineManager& pipelineManager) const {
    ScopedCpuProfileZoneN("Gbuffer Shader Prewarming");

    const bool isNrcSupported = NeuralRadianceCache::checkIsSupported(device());
    const bool isSharcSupported = SpatiallyHashedRadianceCache::checkIsSupported(device());
    const bool serEnabled = RtxOptions::isShaderExecutionReorderingInPathtracerGbufferEnabled();
    const bool ommEnabled = RtxOptions::getEnableOpacityMicromap();
    const uint32_t featureVariants[] = {
      RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_NONE,
      RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_DEBUG,
      RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_LEAN_PSR,
      RTX_SHADER_VARIANT_MATRIX_GBUFFER_PSR_QUEUE_SHADE_FEATURES_RR_PSR,
    };

    const auto prewarmPSR = [&](uint32_t features, bool useNRC, bool useSHARC, bool useSER) {
      for (const bool firstBounce : { true, false }) {
        pipelineManager.registerRaytracingShaders(getGbufferPSRQueuePipeline(
          features, useNRC, useSHARC, useSER, firstBounce));
      }
    };

    if (RtxOptions::Shader::prewarmAllVariants()) {
      const bool isShaderExecutionReorderingSupported =
        RtxContext::checkIsShaderExecutionReorderingSupported(*m_device) && serEnabled;
      const int32_t cacheVariants = isNrcSupported ? 3 : 2;
      for (const uint32_t features : featureVariants) {
        for (int32_t cache = 0; cache < cacheVariants; ++cache) {
          const bool useNRC = cache == 2;
          const bool useSHARC = cache == 1;
          if (useSHARC && !isSharcSupported) {
            continue;
          }
          for (int32_t useSER = isShaderExecutionReorderingSupported; useSER >= 0; --useSER) {
            prewarmPSR(features, useNRC, useSHARC, useSER);
          }
        }
      }
      prewarmGbufferRayQueryComputeShaders(true, isNrcSupported, isSharcSupported);
    } else {
      const bool nrcEnabled = RtxOptions::integrateIndirectMode() == IntegrateIndirectMode::NeuralRadianceCache;
      const bool sharcEnabled = isSharcSupported && RtxOptions::integrateIndirectMode() == IntegrateIndirectMode::SHaRC;
      const bool useDefaultFeatures = RtxOptions::RaytracedRenderTarget::enable() ||
        CompositePass::enableStochasticAlphaBlend();
      prewarmPSR(selectPsrFeatureVariant(
        DebugView::debugViewIdx() != 0, false,
        RtxOptions::isRayReconstructionEnabled(), useDefaultFeatures),
        nrcEnabled, sharcEnabled, serEnabled);

      prewarmGbufferRayQueryComputeShaders(false, nrcEnabled, sharcEnabled);
    }

    getGbufferPrimaryTraceComputeShader();
    getGbufferHazeColumnsComputeShader();
    getGbufferPrimaryAtmosphereComputeShader();
    GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_primary_queue_args);
    getGbufferPSRPrepareComputeShader();
    GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_psr_queue_args);
    prewarmGbufferDecalPrepareComputeShaders();
  }

  struct GbufferQueueLayout {
    uint32_t bandHeight;
    uint32_t pathCapacity;
    uint32_t commandsPerBand;
    uint32_t commandCount;
    VkDeviceSize words;

    GbufferQueueLayout(DxvkDevice* device, VkExtent3D extent, const RaytraceArgs& args) {
      static_assert(GBUFFER_PSR_QUEUE_ROW_WIDTH % 128 == 0);
      static_assert(GBUFFER_PSR_COMMAND_WORDS * sizeof(uint32_t) == sizeof(VkTraceRaysIndirectCommandKHR));
      const auto& limits = device->properties().core.properties.limits;
      if (!device->features().khrDeviceRayTracingPipelineFeatures.rayTracingPipelineTraceRaysIndirect)
        throw DxvkError("PSR work queues require indirect ray dispatch support");
      const VkDeviceSize linearLimit = std::min<VkDeviceSize>(
        VkDeviceSize(limits.maxComputeWorkGroupCount[0]) * limits.maxComputeWorkGroupSize[0],
        device->properties().khrDeviceRayTracingPipelineProperties.maxRayDispatchInvocationCount);
      // A band is also one WDDM submission when clouds require bounded path work.
      constexpr uint32_t groupHeight = 8;
      VkDeviceSize launchLimit = linearLimit;
      if (args.volumeArgs.clouds.enable) {
        launchLimit = std::min(launchLimit, std::max<VkDeviceSize>(GBUFFER_PSR_QUEUE_ROW_WIDTH,
          VkDeviceSize(extent.width) * groupHeight));
      }
      const VkDeviceSize pixels = VkDeviceSize(extent.width) * extent.height;
      const VkDeviceSize queueWidth = std::min<VkDeviceSize>(pixels, GBUFFER_PSR_QUEUE_ROW_WIDTH);
      if (util::ceilDivide(pixels, VkDeviceSize(GBUFFER_PSR_QUEUE_ROW_WIDTH)) > limits.maxComputeWorkGroupCount[1] ||
          util::ceilDivide(queueWidth, VkDeviceSize(128)) > limits.maxComputeWorkGroupCount[0])
        throw DxvkError("Primary queue dimensions exceed the device dispatch limit");
      bandHeight = extent.height;
      if (pixels > launchLimit) {
        bandHeight = uint32_t(launchLimit / extent.width / groupHeight) * groupHeight;
        if (!bandHeight) throw DxvkError("A G-buffer tile exceeds the ray dispatch width");
      }
      pathCapacity = extent.width * bandHeight;
      const uint32_t maxBounces = std::max(args.psrrMaxBounces, args.pstrMaxBounces);
      commandsPerBand = gbufferPsrCommandCount(maxBounces);
      const VkDeviceSize commands = VkDeviceSize(2) * util::ceilDivide(extent.height, bandHeight) * commandsPerBand;
      // Primary and PSR do not overlap. PSR needs two key lists for one band
      // and a disjoint indirect command for every band, lobe and continuation batch.
      words = std::max(pixels + GBUFFER_PRIMARY_QUEUE_HEADER_WORDS,
        2 * VkDeviceSize(pathCapacity) + commands * GBUFFER_PSR_COMMAND_WORDS);
      if (words > limits.maxStorageBufferRange / sizeof(uint32_t))
        throw DxvkError("G-buffer queues exceed the device storage-buffer range");
      commandCount = uint32_t(commands);
    }

    uint32_t firstKeys() const { return commandCount * GBUFFER_PSR_COMMAND_WORDS; }
  };

  void DxvkPathtracerGbuffer::logPsrDispatchWidths(RtxContext* ctx, VkExtent3D extent, const RaytraceArgs& args) const {
    if (!(args.enablePSRR || args.enablePSTR || args.enableRaytracedRenderTarget) || m_pathQueues == nullptr)
      return;
    const GbufferQueueLayout queues(device(), extent, args);
    const uint32_t bands = util::ceilDivide(extent.height, queues.bandHeight);
    const VkDeviceSize bytes = VkDeviceSize(queues.commandCount) * sizeof(VkTraceRaysIndirectCommandKHR);
    ctx->getCommonObjects()->metaExporter().copyBufferFromGPU(ctx, DxvkBufferSlice(m_pathQueues, 0, bytes),
      [frame = args.frameIdx, bands, batches = queues.commandsPerBand,
       lastBounce = 1u + std::max(args.psrrMaxBounces, args.pstrMaxBounces)](Rc<DxvkBuffer> buffer) {
        const auto* commands = static_cast<const VkTraceRaysIndirectCommandKHR*>(buffer->mapPtr(0));
        for (uint32_t lobe = 0; lobe < 2; ++lobe) {
          uint32_t bounce = 0;
          for (uint32_t batch = 0; batch < batches; ++batch) {
            uint64_t paths = 0;
            uint32_t activeBands = 0;
            for (uint32_t band = 0; band < bands; ++band) {
              const auto width = commands[(lobe * bands + band) * batches + batch].width;
              paths += width;
              activeBands += width != 0;
            }
            bounce = std::min(lastBounce, bounce + gbufferPsrBounceBudget(bounce));
            Logger::info(str::format("PSR continuations: frame=", frame, " transmission=", lobe,
              " afterBounce=", bounce, " paths=", paths, " activeBands=", activeBands, "/", bands));
          }
        }
      });
  }

  void DxvkPathtracerGbuffer::dispatchPrimaryTraversal(
    RtxContext* ctx, const VkExtent3D& rayDims, const VolumeArgs& volume) {
    ctx->setFramePassStage(RtxFramePassStage::GBufferPrimaryRays);
    ctx->bindCommonRayTracingResources();
    const VkExtent3D workgroups = util::computeBlockCount(rayDims, VkExtent3D { 16, 8, 1 });
    ensurePathStorage(rayDims, volume);
    ctx->bindResourceBuffer(GBUFFER_BINDING_PATH_STORAGE,
      DxvkBufferSlice(m_pathStorage, 0, m_pathStorage->info().size));
    ScopedGpuProfileZone(ctx, "Primary Traversal");
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferPrimaryTraceComputeShader());
    ctx->dispatch(workgroups.width, workgroups.height, workgroups.depth);
  }

  void DxvkPathtracerGbuffer::ensurePathBuffer(Rc<DxvkBuffer>& buffer, VkDeviceSize bytes, const char* name, bool indirect) {
    if (bytes > device()->properties().core.properties.limits.maxStorageBufferRange) {
      throw DxvkError(str::format(name, " exceeds the device storage-buffer range: ", bytes));
    }
    if (buffer != nullptr && buffer->info().size == bytes) return;
    DxvkBufferCreateInfo info = {};
    info.size = bytes;
    info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    info.stages = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_RAY_TRACING_SHADER_BIT_KHR | VK_PIPELINE_STAGE_TRANSFER_BIT;
    info.access = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
    if (indirect) {
      info.usage |= VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT | VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
      info.stages |= VK_PIPELINE_STAGE_DRAW_INDIRECT_BIT;
      info.access |= VK_ACCESS_INDIRECT_COMMAND_READ_BIT | VK_ACCESS_TRANSFER_READ_BIT;
    }
    buffer = device()->createBuffer(info, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
      DxvkMemoryStats::Category::RTXBuffer, name);
  }

  void DxvkPathtracerGbuffer::ensurePathStorage(const VkExtent3D& rayDims, const VolumeArgs& volume) {
    static_assert(GBUFFER_PRIMARY_INTERSECTION_WORDS == 5);
    static_assert(GBUFFER_PRIMARY_ATMOSPHERE_WORDS == 7);
    static_assert(GBUFFER_PRIMARY_TAIL_WORDS == 7);
    static_assert(GBUFFER_PSR_STATE_WORDS == 18);
    // At most one water column per pixel. The already allocated PSR fog queue
    // covers all primary continuations and their simultaneously live water columns.
    static_assert(GBUFFER_PRIMARY_INTERSECTION_WORDS + GBUFFER_PRIMARY_ATMOSPHERE_WORDS
      + GBUFFER_PRIMARY_TAIL_WORDS + GBUFFER_HAZE_QUERY_WORDS <= GBUFFER_PSR_STATE_WORDS + GBUFFER_PSR_FOG_QUERY_WORDS);
    const VkDeviceSize pixels = VkDeviceSize(rayDims.width) * rayDims.height;
    const uint32_t hazeStride = hazeColumnStride(volume);
    const VkDeviceSize hazeColumns = VkDeviceSize(util::ceilDivide(rayDims.width, hazeStride)) * util::ceilDivide(rayDims.height, hazeStride);
    const VkDeviceSize atmosphereWords = volume.enable || volume.clouds.enable || volume.air.enable
      ? hazeColumns * GBUFFER_HAZE_COLUMN_WORDS : 0;
    const VkDeviceSize primaryWords = pixels * (GBUFFER_PRIMARY_INTERSECTION_WORDS + GBUFFER_PRIMARY_ATMOSPHERE_WORDS)
      + std::max(pixels * GBUFFER_PRIMARY_TAIL_WORDS, atmosphereWords);
    const VkDeviceSize psrWords = pixels * (GBUFFER_PSR_STATE_WORDS
      + (volume.enable || volume.waterScatters ? GBUFFER_PSR_FOG_QUERY_WORDS : 0));
    ensurePathBuffer(m_pathStorage, std::max(psrWords, primaryWords) * sizeof(uint32_t),
      "GBuffer path storage", false);
  }

  void DxvkPathtracerGbuffer::dispatch(
    RtxContext* ctx, DispatchResources frame) {
    ScopedGpuCommandStreamZone(ctx, "Gbuffer Raytracing");
    ctx->setFramePassStage(RtxFramePassStage::GBufferPrimaryRays);
    const auto& args = frame.get<&RaytracingFrame::m_raytraceArgs>();

    // With sparse rendering, inactive pixels have no compacted slot,
    // so the PSR payload and the outputs that inactive pixels write in place of a GBuffer are dense.
    const bool compactedGBuffer = args.sparseRenderingArgs.mode != SparseRenderingMode::Off;

    // Bind resources

    ctx->bindCommonRayTracingResources();
    // Note: Clamp to edge used to avoid interpolation to black on the edges of the view.
    Rc<DxvkSampler> linearClampSampler = ctx->getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    Rc<DxvkSampler> linearWrapSampler = ctx->getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST,
      VK_SAMPLER_ADDRESS_MODE_REPEAT, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);

    ctx->bindResourceSampler(GBUFFER_BINDING_LINEAR_WRAP_SAMPLER, linearWrapSampler);
    ctx->bindResourceSampler(GBUFFER_BINDING_SKY_BACKGROUND_SAMPLER, ctx->getResourceManager().getSampler(
      VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_LINEAR, VK_SAMPLER_ADDRESS_MODE_REPEAT,
      VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, {}, 0.0f, true));
    const auto& water = ctx->getCommonObjects()->waterSimulation();
    const bool recordInterface = (args.waterOpticsMode & GBUFFER_WATER_OPTICS_INTERFACE) != 0;
    const bool recordHistory = (args.waterOpticsMode & GBUFFER_WATER_OPTICS_RECORD) != 0;
    const uint32_t frameId = ctx->getDevice()->getCurrentFrameId();
    const uint32_t currentWater = recordHistory ? frameId & 1u : 0u;
    if (recordInterface) {
      const auto& extent = frame.get<&RaytracingFrame::m_compositeOutputExtent>();
      Rc<DxvkContext> owner = ctx;
      const auto ensure = [&](Resources::Resource& image, VkFormat format, const char* name) {
        if (!image.isValid() || image.image->info().extent.width != extent.width ||
            image.image->info().extent.height != extent.height) {
          image = Resources::createImageResource(owner, name, extent, format);
        }
      };
      ensure(m_waterSurfaceId, VK_FORMAT_R32_UINT, "Water optical surface identity");
      ensure(m_waterOptics[currentWater].surface, VK_FORMAT_R32G32_UINT, "Water optical interface");
      if (recordHistory) {
        ensure(m_waterOptics[currentWater ^ 1u].surface, VK_FORMAT_R32G32_UINT, "Water optical interface");
        for (auto& history : m_waterOptics) {
          ensure(history.endpoints, VK_FORMAT_R32G32_UINT, "Water optical endpoints");
        }
      } else {
        m_waterOptics[1] = {};
        m_waterOptics[0].endpoints = {};
      }
    } else {
      m_waterOptics = {};
      m_waterSurfaceId = {};
    }
    m_waterOpticsFrame = recordHistory ? frameId : ~0u;
    ctx->bindResourceView(GBUFFER_BINDING_WATER_OPTICS_CURRENT,
      recordInterface ? m_waterOptics[currentWater].surface.view : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_WATER_OPTICS_PREVIOUS,
      recordHistory ? m_waterOptics[currentWater ^ 1u].surface.view : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_WATER_SURFACE_ID, m_waterSurfaceId.view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_WATER_ENDPOINT_CURRENT,
      recordHistory ? m_waterOptics[currentWater].endpoints.view : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_WATER_ENDPOINT_PREVIOUS,
      recordHistory ? m_waterOptics[currentWater ^ 1u].endpoints.view : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_RR_REFLECTION_GUIDE, frame.get<&RaytracingFrame::m_rayReconstructionReflectionGuide>().view, nullptr);
#define GBUFFER_BIND_WATER_IMAGE(binding, descriptor, type, name, view) ctx->bindResourceView(binding, water.view(), nullptr);
    GBUFFER_WATER_IMAGES(GBUFFER_BIND_WATER_IMAGE)
#undef GBUFFER_BIND_WATER_IMAGE
    if ((water.effects() & WATER_EFFECT_WIND) || water.ringView() != nullptr) {
      ctx->bindResourceSampler(GBUFFER_BINDING_WATER_TILE_SAMPLER, ctx->getResourceManager().getSampler(
        VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_LINEAR, VK_SAMPLER_ADDRESS_MODE_REPEAT, 0.0f, true));
    }

    if (water.effects() & (WATER_EFFECT_RIPPLES | WATER_EFFECT_IMPACTS)) {
      ctx->bindResourceSampler(GBUFFER_BINDING_WATER_CLIP_SAMPLER, ctx->getResourceManager().getSampler(
        VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_LINEAR, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, 0.0f, true));
    }

    const auto& rainGround = ctx->getSceneManager().rainGroundBuffer();
    ctx->bindResourceBuffer(GBUFFER_BINDING_RAIN_GROUND_COLUMNS,
      rainGround != nullptr ? DxvkBufferSlice(rainGround) : DxvkBufferSlice());

    // These resources give each pixel's slot in the compacted GBuffer. They are null when sparse rendering is inactive,
    // in which case DXVK substitutes a null descriptor.
    ctx->bindResourceView(GBUFFER_BINDING_COMPACTED_PIXEL_INDICES_INPUT, frame.get<&RaytracingFrame::m_sparseRenderingCompactedPixelIndices>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_TILE_ACTIVE_COUNTS_INPUT, frame.get<&RaytracingFrame::m_sparseRenderingTileActiveCounts>().view, nullptr);

    const RtxGlobalVolumetrics& globalVolumetrics = ctx->getCommonObjects()->metaGlobalVolumetrics();
    ctx->bindResourceView(GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT, globalVolumetrics.getFilteredRadiance().view, nullptr);
    ctx->bindResourceSampler(GBUFFER_BINDING_VOLUME_FILTERED_RADIANCE_INPUT, linearClampSampler);
    ctx->bindResourceView(VOLUME_FOG_SKY_MOMENTS_BINDING, globalVolumetrics.getSkySamples(), nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_SKYMATTE, ctx->getResourceManager().getSkyMatte(ctx).view, nullptr);
    ctx->bindResourceSampler(GBUFFER_BINDING_SKYMATTE, linearClampSampler);

    // Requires the probe too for PSRR/T miss
    ctx->bindResourceView(GBUFFER_BINDING_SKYPROBE, ctx->getResourceManager().getSkyProbe(ctx).view, nullptr);
    ctx->bindResourceSampler(GBUFFER_BINDING_SKYPROBE, linearClampSampler);

    // Output resources

    ctx->bindResourceView(GBUFFER_BINDING_SHARED_FLAGS_OUTPUT, frame.get<&RaytracingFrame::m_sharedFlags>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_RADIANCE_RG_OUTPUT, frame.get<&RaytracingFrame::m_sharedRadianceRG>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_RADIANCE_B_OUTPUT, frame.get<&RaytracingFrame::m_sharedRadianceB>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_INTEGRATION_SURFACE_PDF_OUTPUT, frame.get<&RaytracingFrame::m_sharedIntegrationSurfacePdf>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_MATERIAL_DATA0_OUTPUT, frame.get<&RaytracingFrame::m_sharedMaterialData0>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_MATERIAL_DATA1_OUTPUT, frame.get<&RaytracingFrame::m_sharedMaterialData1>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_MEDIUM_STATE_OUTPUT, frame.get<&RaytracingFrame::m_sharedMediumState>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_BIAS_CURRENT_COLOR_MASK_OUTPUT, frame.get<&RaytracingFrame::m_sharedBiasCurrentColorMask>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_TEXTURE_COORD_OUTPUT, frame.get<&RaytracingFrame::m_sharedTextureCoord>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_SURFACE_INDEX_OUTPUT, frame.get<&RaytracingFrame::m_sharedSurfaceIndex>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_SUBSURFACE_DATA_OUTPUT, frame.get<&RaytracingFrame::m_sharedSubsurfaceData>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_SUBSURFACE_DIFFUSION_PROFILE_DATA_OUTPUT, frame.get<&RaytracingFrame::m_sharedSubsurfaceDiffusionProfileData>().view, nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_ATTENUATION_OUTPUT, frame.get<&RaytracingFrame::m_primaryAttenuation>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_WORLD_SHADING_NORMAL_OUTPUT, frame.get<&RaytracingFrame::m_primaryWorldShadingNormal>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_PERCEPTUAL_ROUGHNESS_OUTPUT, frame.get<&RaytracingFrame::m_primaryPerceptualRoughness>().view, nullptr);
    // Temporarily holds the PSR continuation hit distance with the compacted GBuffer.
    // See geometryResolverStorePSRContinuation.
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_LINEAR_VIEW_Z_OUTPUT, frame.get<&RaytracingFrame::m_primaryLinearViewZ>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_ALBEDO_OUTPUT, frame.get<&RaytracingFrame::m_primaryAlbedo>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_BASE_REFLECTIVITY_OUTPUT, frame.get<&RaytracingFrame::m_primaryBaseReflectivity>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_VIRTUAL_MVEC_OUTPUT, frame.get<&RaytracingFrame::m_primaryVirtualMotionVector>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_SCREEN_SPACE_MOTION_OUTPUT, frame.get<&RaytracingFrame::m_primaryScreenSpaceMotionVector>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_FG_FOREGROUND_GUIDE, frame.get<&RaytracingFrame::m_fgForegroundGuide>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_VIRTUAL_WORLD_SHADING_NORMAL_OUTPUT, frame.get<&RaytracingFrame::m_primaryVirtualWorldShadingNormalPerceptualRoughness>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_VIRTUAL_WORLD_SHADING_NORMAL_DENOISING_OUTPUT,
      frame.get<&RaytracingFrame::m_primaryVirtualWorldShadingNormalPerceptualRoughnessDenoising>().empty()
        ? nullptr
        : frame.get<&RaytracingFrame::m_primaryVirtualWorldShadingNormalPerceptualRoughnessDenoising>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_HIT_DISTANCE_OUTPUT, frame.get<&RaytracingFrame::m_primaryHitDistance>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_VIEW_DIRECTION_OUTPUT, frame.get<&RaytracingFrame::m_primaryViewDirection>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_CONE_RADIUS_OUTPUT, frame.get<&RaytracingFrame::m_primaryConeRadius>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_POSITION_ERROR_OUTPUT, frame.get<&RaytracingFrame::m_primaryPositionError>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_SHADOW_TERMINATOR_FIX_OUTPUT, frame.get<&RaytracingFrame::getCurrentSharedTerminatorFix>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_SURFACE_FLAGS_OUTPUT, frame.get<&RaytracingFrame::m_primarySurfaceFlags>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_DISOCCLUSION_THRESHOLD_MIX_OUTPUT, frame.get<&RaytracingFrame::m_primaryDisocclusionThresholdMix>().view, nullptr);
    // Temporarily holds the PSR continuation cone radius with the compacted GBuffer.
    // See geometryResolverStorePSRContinuation.
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_DEPTH_OUTPUT, frame.get<&RaytracingFrame::m_primaryDepth>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_OBJECT_PICKING_OUTPUT, frame.get<&RaytracingFrame::m_primaryObjectPicking>().view, nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_RAW_OUTPUT, frame.get<&RaytracingFrame::m_primaryWorldPositionRaw>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_TEXCOORDS_RAW_OUTPUT,     frame.get<&RaytracingFrame::m_primaryTexcoordsRaw>().view,     nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_NORMAL_F32_OUTPUT,        frame.get<&RaytracingFrame::m_primaryNormalF32>().view,        nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_COVERAGE_OUTPUT,          frame.get<&RaytracingFrame::m_primaryCoverage>().view,         nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_ATTENUATION_OUTPUT, frame.get<&RaytracingFrame::m_secondaryAttenuation>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_WORLD_SHADING_NORMAL_OUTPUT, frame.get<&RaytracingFrame::m_secondaryWorldShadingNormal>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_PERCEPTUAL_ROUGHNESS_OUTPUT, frame.get<&RaytracingFrame::m_secondaryPerceptualRoughness>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_LINEAR_VIEW_Z_OUTPUT, frame.get<&RaytracingFrame::m_secondaryLinearViewZ>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_ALBEDO_OUTPUT, frame.get<&RaytracingFrame::m_secondaryAlbedo>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_BASE_REFLECTIVITY_OUTPUT, frame.get<&RaytracingFrame::m_secondaryBaseReflectivity>().view(Resources::AccessType::Write), nullptr);
    // The secondary motion vector is unbound when NRD will not read it,
    // because the compacted GBuffer then puts the dense copy of PSR slot 1 in its memory.
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_VIRTUAL_MVEC_OUTPUT,
      args.writeSecondaryDenoisingGuides
        ? frame.get<&RaytracingFrame::m_secondaryVirtualMotionVector>().view(Resources::AccessType::Write)
        : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_VIRTUAL_WORLD_SHADING_NORMAL_OUTPUT, frame.get<&RaytracingFrame::m_secondaryVirtualWorldShadingNormalPerceptualRoughness>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_VIRTUAL_WORLD_SHADING_NORMAL_DENOISING_OUTPUT, frame.get<&RaytracingFrame::m_secondaryVirtualWorldShadingNormalPerceptualRoughnessDenoising>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_HIT_DISTANCE_OUTPUT, frame.get<&RaytracingFrame::m_secondaryHitDistance>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_VIEW_DIRECTION_OUTPUT, frame.get<&RaytracingFrame::m_secondaryViewDirection>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_CONE_RADIUS_OUTPUT, frame.get<&RaytracingFrame::m_secondaryConeRadius>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_POSITION_ERROR_OUTPUT, frame.get<&RaytracingFrame::m_secondaryPositionError>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_SECONDARY_WORLD_POSITION_OUTPUT, frame.get<&RaytracingFrame::m_secondaryWorldPositionWorldTriangleNormal>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_ALPHA_BLEND_GBUFFER_OUTPUT, frame.get<&RaytracingFrame::m_alphaBlendGBuffer>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_ALPHA_BLEND_TRANSPORT, frame.get<&RaytracingFrame::m_alphaBlendTransport>().view, nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_0, frame.get<&RaytracingFrame::m_gbufferPSRData>()[0].view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_OUTPUT, frame.get<&RaytracingFrame::getCurrentPrimaryWorldPositionWorldTriangleNormal>().view(Resources::AccessType::Write), nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_1,
      compactedGBuffer
        ? frame.get<&RaytracingFrame::m_gbufferPSRData1Dense>().view(Resources::AccessType::Write)
        : frame.get<&RaytracingFrame::m_gbufferPSRData>()[1].view(Resources::AccessType::Write), nullptr);

    // Note: m_gbufferPSRData[1..2] are aliased with radiance textures that are used later as integrator outputs.
    ctx->bindResourceView(GBUFFER_BINDING_REFLECTION_PSR_DATA_STORAGE_2,
      compactedGBuffer
        ? frame.get<&RaytracingFrame::m_gbufferPSRData2Dense>().view(Resources::AccessType::Write)
        : frame.get<&RaytracingFrame::m_gbufferPSRData>()[2].view(Resources::AccessType::Write), nullptr);
    // The RTXDI reservoir buffer's scratch page, which is idle until RTXDI initial sampling.
    ctx->bindResourceBuffer(GBUFFER_BINDING_TRANSMISSION_PSR_DATA_STORAGE, frame.get<&RaytracingFrame::m_transmissionPSRData>().slice(Resources::AccessType::Write));

    // Bind necessary buffers for DLSS-RR. 
    // Note: RR uses different PSR rules compared to other uses, and its resolves are resolved in an another shader.
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_DEPTH_DLSSRR_OUTPUT, frame.get<&RaytracingFrame::m_primaryDepthDLSSRR>().view(Resources::AccessType::Write), nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_RR_SPECULAR_MOTION, frame.get<&RaytracingFrame::m_rayReconstructionSpecularMotion>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_NORMAL_DLSSRR_OUTPUT, frame.get<&RaytracingFrame::m_primaryWorldShadingNormalDLSSRR>().view(Resources::AccessType::Write), nullptr);

    // With sparse rendering, the GBuffer also writes the flags densely for the passes that read them by pixel.
    ctx->bindResourceView(GBUFFER_BINDING_SHARED_FLAGS_DENSE_OUTPUT,
      compactedGBuffer
        ? frame.get<&RaytracingFrame::m_sharedFlagsDense>().view(Resources::AccessType::Write)
        : nullptr, nullptr);

    // With sparse rendering, the GBuffer writes these dense guides at every pixel instead of the RR prepare pass.
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_ALBEDO_DLSSRR_OUTPUT, frame.get<&RaytracingFrame::m_primaryAlbedoDLSSRR>().view, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_SPECULAR_ALBEDO_DLSSRR_OUTPUT, frame.get<&RaytracingFrame::m_primarySpecularAlbedoDLSSRR>().view, nullptr);

    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_WORLD_POSITION_COMPACTED_OUTPUT,
      compactedGBuffer
        ? frame.get<&RaytracingFrame::m_primaryWorldPositionWorldTriangleNormalCompacted>().view(Resources::AccessType::Write)
        : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_PRIMARY_WORLD_SHADING_NORMAL_DENSE_OUTPUT,
      compactedGBuffer
        ? frame.get<&RaytracingFrame::m_primaryWorldShadingNormalDense>().view
        : nullptr, nullptr);
    ctx->bindResourceView(GBUFFER_BINDING_DLSS_NR_CONTROL_MASK_OUTPUT, frame.get<&RaytracingFrame::m_controlMask>().view, nullptr);

    // Bind necessary resources for Neural Radiance Cache
    NeuralRadianceCache& nrc = ctx->getCommonObjects()->metaNeuralRadianceCache();
    nrc.bindGBufferPathTracingResources(*ctx);

    // Bind necessary resources for Spatially Hashed Radiance Cache
    SpatiallyHashedRadianceCache& sharc = ctx->getCommonObjects()->metaSpatiallyHashedRadianceCache();
    sharc.bindGBufferPathTracingResources(*ctx);
  
    const VkExtent3D& rayDims = frame.get<&RaytracingFrame::m_compositeOutputExtent>();

    const bool nrcEnabled = nrc.isActive();
    const bool sharcEnabled = sharc.isActive();
    const bool serEnabled = RtxOptions::isShaderExecutionReorderingInPathtracerGbufferEnabled();
    const bool ommEnabled = RtxOptions::getEnableOpacityMicromap();
    const bool includePortals = RtxOptions::rayPortalModelTextureHashes().size() > 0 || args.numActiveRayPortals > 0;
    const bool psrEnabled = args.enablePSRR || args.enablePSTR;
    const bool debugViewEnabled = args.debugView != 0;
    const bool usePipelineDefaultFeatureVariant =
      args.enableRaytracedRenderTarget ||
      args.enableStochasticAlphaBlend;
    const uint32_t pipelineFeatureVariant = selectPsrFeatureVariant(
      debugViewEnabled,
      args.enableObjectPicking,
      args.enableDLSSRR,
      usePipelineDefaultFeatureVariant);
    const bool deferUnorderedDecals =
      args.enableSeparateUnorderedApproximations &&
      args.enableDecalMaterialBlending &&
      (args.unorderedTlasInstanceCount != 0 || debugViewEnabled);
    const uint32_t decalPrepareVariantKey = getGbufferDecalPrepareVariantKey(
      debugViewEnabled,
      args.enableObjectPicking);
    // Keep radiance cache updates on the original inline PSR sampling path. They depend
    // on knowing whether the current GBuffer hit is the final integrated
    // surface, which PSR prepare defers to a later pass.
    // The compacted GBuffer samples inline too, because PSR prepare reads the material back from the GBuffer,
    // which inactive pixels do not store. Its first hits then take their decals before sampling.
    // See geometryResolverResolvesDecalBeforePSR.
    const bool usePSRPrepare =
      psrEnabled &&
      !nrcEnabled &&
      !sharcEnabled &&
      !args.enableRaytracedRenderTarget &&
      args.sparseRenderingArgs.mode == SparseRenderingMode::Off;
    const uint32_t rayQueryFeatureVariant = selectGbufferRayQueryFeatureVariant(
      debugViewEnabled,
      args.enableObjectPicking,
      psrEnabled,
      usePSRPrepare,
      args.enableRaytracedRenderTarget,
      args.enableStochasticAlphaBlend);
    const VkExtent3D workgroups = util::computeBlockCount(rayDims, VkExtent3D { 16, 8, 1 });

    auto logPass = [&](const bool isPSRPass, const size_t shaderHash) {
      DxvkHashState state;
      state.add(shaderHash);
      state.add(rayDims.width);
      state.add(rayDims.height);
      state.add(rayDims.depth);
      state.add(usePSRPrepare);
      state.add(skipSERReorder());
      state.add(uint32_t(args.pomMode));
      state.add(args.pomMaxIterations);
      state.add(args.pathMaxBounces);
      state.add(uint32_t(args.sparseRenderingArgs.mode));
      if (m_loggedDispatchHash[isPSRPass] == size_t(state)) {
        return false;
      }
      m_loggedDispatchHash[isPSRPass] = state;
      Logger::info(str::format("Gbuffer dispatch: pass=", isPSRPass ? "PSR" : "Primary",
        " mode=", isPSRPass ? "Wavefront [RGS]" : "Ray Query [CS]",
        " extent=", rayDims.width, "x", rayDims.height, "x", rayDims.depth,
        " groups=", workgroups.width, "x", workgroups.height, "x", workgroups.depth,
        " features=", pipelineFeatureVariant, " queryFeatures=", rayQueryFeatureVariant,
        " SER=", isPSRPass && serEnabled, " skipReorder=", isPSRPass && skipSERReorder(), " OMM=", ommEnabled,
        " NRC=", nrcEnabled, " SHaRC=", sharcEnabled,
        " portals=", includePortals, " PSRPrepare=", usePSRPrepare,
        " PSRR=", args.enablePSRR, " PSTR=", args.enablePSTR,
        " POM=", uint32_t(args.pomMode), " POMIterations=", args.pomMaxIterations,
        " pathMaxBounces=", uint32_t(args.pathMaxBounces),
        " sparseMode=", uint32_t(args.sparseRenderingArgs.mode)));
      return true;
    };

    GbufferPushConstants pushArgs = {};
    pushArgs.usePSRPrepare = usePSRPrepare;
    pushArgs.skipSERReorder = skipSERReorder();
    pushArgs.writeFgForegroundGuide = frame.get<&RaytracingFrame::m_fgForegroundGuide>().isValid();
    ctx->setPushConstantBank(DxvkPushConstantBank::RTX);
    ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);

    // The main GBuffer pass now leaves some uncommon work for small follow-up
    // passes. This keeps the hot Primary Rays shader variants from carrying
    // PSR sampling or unordered decal blending when those features are inactive
    // or rare.
    auto dispatchPSRPrepare = [&]() {
      if (!usePSRPrepare) {
        return;
      }

      // Classify PSR candidate pixels and serialize the PSR payloads used by
      // the Reflection/Transmission PSR passes. This avoids running the
      // material-heavy PSR sampling path for every primary hit.
      ScopedGpuProfileZone(ctx, "PSR Prepare");
      pushArgs.usePSRPrepare = 0;
      ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferPSRPrepareComputeShader());
      ctx->dispatch(workgroups.width, workgroups.height, workgroups.depth);
    };

    auto dispatchDeferredDecals = [&]() {
      if (!deferUnorderedDecals) {
        return;
      }

      // Apply unordered decal material blending after the main GBuffer pass.
      // Decals are sparse, so keeping their sampling/blending out of Primary
      // Rays reduces register pressure in the common path.
      ScopedGpuProfileZone(ctx, "Unordered Decal Prepare");
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferDecalPrepareComputeShader(decalPrepareVariantKey));
      ctx->dispatch(workgroups.width, workgroups.height, workgroups.depth);
    };


    const auto& volume = args.volumeArgs;
    const GbufferQueueLayout queues(device(), rayDims, args);
    auto dispatchBands = [&](VkExtent3D extent, auto&& dispatchBand) {
      const uint32_t bandHeight = queues.bandHeight;
      for (uint32_t y = 0; y < extent.height; y += bandHeight) {
        pushArgs.dispatchOffsetY = y;
        dispatchBand(VkExtent3D { extent.width, std::min(bandHeight, extent.height - y), extent.depth });
        if (bandHeight < extent.height) {
          // A dispatch boundary alone can leave all the work in one WDDM submission.
          ctx->flushCommandList();
        }
      }
    };
    const uint32_t hazeStride = hazeColumnStride(volume);
    ensurePathStorage(rayDims, volume);
    ensurePathBuffer(m_pathQueues, queues.words * sizeof(uint32_t), "GBuffer path queues", true);
    ctx->bindResourceBuffer(GBUFFER_BINDING_PATH_STORAGE, DxvkBufferSlice(m_pathStorage, 0, m_pathStorage->info().size));
    if (needsPrimaryVolumePrepass(args)) {
      ScopedGpuCommandStreamZone(ctx, "Primary Atmosphere");
      const VkExtent3D columns = { util::ceilDivide(rayDims.width, hazeStride), util::ceilDivide(rayDims.height, hazeStride), 1 };
      const auto hazeGroups = util::computeBlockCount(columns, VkExtent3D { 8, 8, 1 });
      {
        ScopedGpuProfileZone(ctx, "Integrate Haze Columns");
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferHazeColumnsComputeShader());
        ctx->dispatch(hazeGroups.width, hazeGroups.height, hazeGroups.depth);
      }
      const bool cameraInAir = args.startInMediumMaterialIndex == SURFACE_INDEX_INVALID;
      if (!cameraInAir || volume.enable) {
        ScopedGpuProfileZone(ctx, "Resolve Haze Radiance");
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GbufferHazeRadianceShader::getShader());
        ctx->dispatch(hazeGroups.width, hazeGroups.height, hazeGroups.depth);
      }
      if (cameraInAir) {
        ScopedGpuCommandStreamZone(ctx, "Integrate Atmosphere Pixels");
        // RR reads the foreground response before reusing the same RG16F pixels for resolved motion.
        ctx->bindResourceView(GBUFFER_BINDING_CAMERA_FOG_GUIDE,
          usesCameraFogGuide(args) ? frame.get<&RaytracingFrame::m_rayReconstructionPrimaryMotion>().view : nullptr, nullptr);
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferPrimaryAtmosphereComputeShader());
        dispatchBands(rayDims, [&](VkExtent3D extent) {
          ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
          const auto groups = util::computeBlockCount(extent, VkExtent3D { 8, 8, 1 });
          ctx->dispatch(groups.width, groups.height, groups.depth);
        });
        pushArgs.dispatchOffsetY = 0;
        ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
      }
    }

    {
      ScopedGpuProfileZone(ctx, "Primary Queue Reset");
      ctx->clearBuffer(m_pathQueues, 0, sizeof(uint32_t), 0);
      ctx->bindResourceBuffer(GBUFFER_BINDING_PATH_QUEUE, DxvkBufferSlice(m_pathQueues));
    }

    {
      ScopedGpuProfileZone(ctx, "Primary Rays");
      auto shader = getGbufferRayQueryComputeShader(getGbufferRayQueryVariantKey(
        rayQueryFeatureVariant, nrcEnabled, sharcEnabled));
      if (logDispatch() && logPass(false, shader->getHash())) {
        Logger::info(str::format("Gbuffer shader: ", shader->debugName(), " ", shader->getShaderKey().toString()));
      }
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, shader);
      ctx->dispatch(workgroups.width, workgroups.height, workgroups.depth);
    }

    {
      ScopedGpuProfileZone(ctx, "Primary Continuations");
      {
        ScopedGpuProfileZone(ctx, "Schedule");
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT,
          GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_primary_queue_args));
        ctx->dispatch(1, 1, 1);
      }
      {
        ScopedGpuProfileZone(ctx, "Shade");
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, getGbufferRayQueryComputeShader(getGbufferRayQueryVariantKey(
          rayQueryFeatureVariant, nrcEnabled, sharcEnabled), true));
        ctx->bindDrawBuffers(DxvkBufferSlice(m_pathQueues, sizeof(uint32_t), sizeof(VkDispatchIndirectCommand)),
          DxvkBufferSlice());
        ctx->dispatchIndirect(0);
      }
    }

    dispatchDeferredDecals();
    dispatchPSRPrepare();

    if (!psrEnabled && !args.enableRaytracedRenderTarget) {
      return;
    }

    {
      ScopedGpuCommandStreamZone(ctx, "PSR");
      ctx->setFramePassStage(RtxFramePassStage::PSR);
      ctx->bindResourceBuffer(GBUFFER_BINDING_PATH_STORAGE, DxvkBufferSlice(m_pathStorage, 0, m_pathStorage->info().size));
      if (volume.enable || volume.waterScatters) {
        const VkDeviceSize pixels = VkDeviceSize(rayDims.width) * rayDims.height;
        // A zero total invalidates the payload. Unselected paths never read it.
        ctx->clearBuffer(m_pathStorage, pixels * GBUFFER_PSR_STATE_WORDS * sizeof(uint32_t),
          pixels * sizeof(uint32_t), 0);
      }

      {
        ScopedGpuProfileZone(ctx, "Initialize PSR Commands");
        pushArgs.psrOutputOffset = queues.firstKeys();
        ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT,
          GET_SHADER_VARIANT(VK_SHADER_STAGE_COMPUTE_BIT, GbufferRayGenShader, gbuffer_psr_queue_args));
        ctx->dispatch(util::ceilDivide(queues.commandCount, 64u), 1, 1);
      }
      const auto initialPipeline = getGbufferPSRQueuePipeline(
        pipelineFeatureVariant, nrcEnabled, sharcEnabled, serEnabled, true);
      const auto shadePipeline = getGbufferPSRQueuePipeline(
        pipelineFeatureVariant, nrcEnabled, sharcEnabled, serEnabled, false);
      const auto shadeShader = getGbufferPSRQueueShadeShader(pipelineFeatureVariant, nrcEnabled, sharcEnabled, serEnabled, false);
      if (logDispatch() && logPass(true, shadeShader->getHash())) {
        Logger::info(str::format("Gbuffer PSR wavefront: stateBytes=", m_pathStorage->info().size,
          " queueBytes=", m_pathQueues->info().size, " shader=", shadeShader->debugName(), " ", shadeShader->getShaderKey().toString()));
      }

      // Transmission starts with the radiance and random stream left by the complete reflection path.
      // Each band's continuations keep the same pixel keys and stay within its work bound.
      uint32_t command = 0;
      for (uint32_t lobe = 0; lobe < 2; ++lobe) {
        pushArgs.psrTransmission = lobe;
        dispatchBands(rayDims, [&](VkExtent3D extent) {
          pushArgs.psrInputOffset = queues.firstKeys() + queues.pathCapacity;
          pushArgs.psrOutputOffset = queues.firstKeys();
          pushArgs.psrCommandOffset = command;
          {
            ScopedGpuProfileZone(ctx, "First Bounce");
            ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
            ctx->bindRaytracingPipelineShaders(initialPipeline);
            ctx->traceRays(extent.width, extent.height, extent.depth);
          }
          ctx->bindRaytracingPipelineShaders(shadePipeline);
          for (uint32_t batch = 1; batch < queues.commandsPerBand; ++batch) {
            ScopedGpuProfileZone(ctx, "Shade");
            std::swap(pushArgs.psrInputOffset, pushArgs.psrOutputOffset);
            const VkDeviceSize indirect = VkDeviceSize(pushArgs.psrCommandOffset) * sizeof(uint32_t);
            pushArgs.psrCommandOffset += GBUFFER_PSR_COMMAND_WORDS;
            ctx->pushConstants(0, sizeof(pushArgs), &pushArgs);
            ctx->traceRaysIndirect(m_pathQueues, indirect);
          }
          command += queues.commandsPerBand * GBUFFER_PSR_COMMAND_WORDS;
        });
      }
      if (volume.enable || volume.waterScatters) {
        ScopedGpuProfileZone(ctx, "Resolve PSR Fog Radiance");
        globalVolumetrics.bindVolumeNrcQuery(ctx, GBUFFER_BINDING_VOLUME_NRC_WEIGHTS, GBUFFER_BINDING_VOLUME_NRC_ENCODING);
        ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GbufferPsrFogRadianceShader::getShader());
        const auto groups = util::computeBlockCount(rayDims, VkExtent3D { 8, 8, 1 });
        ctx->dispatch(groups.width, groups.height, groups.depth);
      }
    }
  }

}

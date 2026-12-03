// SPDX-FileCopyrightText: Copyright (c) 2021-2026 NVIDIA CORPORATION. All rights reserved.
// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors.
// SPDX-License-Identifier: MIT

/*
* Copyright (c) 2021-2026, NVIDIA CORPORATION. All rights reserved.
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

#include <fstream>
#include <iomanip>
#include <limits>
#include <locale>

#include "rtx_frame_pipeline.h"
#include "rtx_frame_schedule.h"
#include "rtx_context.h"
#include "dxvk_device.h"
#include "dxvk_scoped_annotation.h"
#include "rtx_ray_reconstruction.h"
#include "rtx_scene_manager.h"
#include "rtx/pass/gbuffer/gbuffer_binding_indices.h"
#include "rtx/pass/raytrace_args.h"
#include "rtx/pass/volumetrics/air_shadow.h"
#include "rtx/utility/debug_view_indices.h"
#include "../util/util_global_time.h"

namespace dxvk {
  namespace {
    void captureOpticalCamera(uint32_t frame, const RaytraceArgs& args) {
      std::string path = env::getEnvVar("DXVK_SCREENSHOT_PATH");
      if (path.empty()) {
        path = "./Screenshots/";
      } else if (path.back() != '/') {
        path += '/';
      }
      std::ofstream file(path + str::format("opticalCamera_frame", frame, ".json"));
      file.imbue(std::locale::classic());
      file << std::setprecision(std::numeric_limits<float>::max_digits10);
      const auto& camera = args.camera;
      file << "{\"nativeFrame\":" << frame << ",\"shaderFrameIdx\":" << args.frameIdx
           << ",\"waterOpticsMode\":" << args.waterOpticsMode << ",\"isZUp\":" << args.isZUp
           << ",\"pixelSamplingRate\":" << args.sparseRenderingArgs.pixelSamplingRate
           << ",\"compactedStorageSquaresPerRow\":" << args.sparseRenderingArgs.compactedStorageSquaresPerRow
           << ",\"compactedStorageCapacity\":" << args.sparseRenderingArgs.compactedStorageCapacity
           << ",\"attenuationEncoding\":\"" << (args.enableRaytracedRenderTarget ? "RGB9E5" : "R11G11B10_UNORM") << '"'
           << ",\"enableSeparatedDenoisers\":" << args.enableSeparatedDenoisers
           << ",\"enableRtxdi\":" << args.enableRtxdi << ",\"enableNrc\":" << args.enableNrc
           << ",\"nrcTerminationHeuristic\":" << args.nrcArgs.nrcConstants.enableTerminationHeuristic
           << ",\"nrcIncludesDirect\":" << args.nrcArgs.nrcConstants.radianceCacheDirect
           << ",\"enableDirectLighting\":" << args.enableDirectLighting << ",\"pomDirect\":" << args.pomEnableDirectLighting
           << ",\"offlineReferenceAccumulation\":" << args.offlineReferenceAccumulation
           << ",\"sunLayer\":0,\"worldToKilometers\":" << args.volumeArgs.air.worldToKilometers
           << ",\"projectionScale\":" << (args.volumeArgs.air.worldToKilometers > 0 ? AIR_SHADOW_PROJECTION_SCALE_KM / args.volumeArgs.air.worldToKilometers : 0.0f)
           << ",\"directionToLight\":[" << args.volumeArgs.air.lights[0].directionToLight.x << ',' << args.volumeArgs.air.lights[0].directionToLight.y << ',' << args.volumeArgs.air.lights[0].directionToLight.z << ']'
           << ",\"screenSpacePixelSpreadHalfAngle\":" << args.screenSpacePixelSpreadHalfAngle
           << ",\"resolution\":[" << camera.resolution.x << ',' << camera.resolution.y << ']'
           << ",\"eye\":[" << camera.viewToWorld.m[3].x << ',' << camera.viewToWorld.m[3].y << ',' << camera.viewToWorld.m[3].z << ']'
           << ",\"previousEye\":[" << camera.prevViewToWorld.m[3].x << ',' << camera.prevViewToWorld.m[3].y << ',' << camera.prevViewToWorld.m[3].z << ']'
           << ",\"matrixLayout\":\"columns; matrix[row][column] = columns[column][row]\"";
      const auto matrix = [&](const char* name, const mat4& m) {
        file << ",\"" << name << "\":[";
        for (unsigned i = 0; i < 4; ++i) {
          if (i) {
            file << ',';
          }
          const auto& v = m.m[i];
          file << '[' << v.x << ',' << v.y << ',' << v.z << ',' << v.w << ']';
        }
        file << ']';
      };
      matrix("viewToWorld", camera.viewToWorld);
      matrix("worldToView", camera.worldToView);
      matrix("viewToProjection", camera.viewToProjection);
      matrix("viewToProjectionJittered", camera.viewToProjectionJittered);
      matrix("projectionToView", camera.projectionToView);
      matrix("projectionToViewJittered", camera.projectionToViewJittered);
      matrix("prevViewToWorld", camera.prevViewToWorld);
      matrix("prevWorldToView", camera.prevWorldToView);
      matrix("prevWorldToProjection", camera.prevWorldToProjection);
      matrix("prevWorldToProjectionJittered", camera.prevWorldToProjectionJittered);
      matrix("prevProjectionToView", camera.prevProjectionToView);
      matrix("prevProjectionToViewJittered", camera.prevProjectionToViewJittered);
      file << '}';
      file.close();
      if (!file) {
        Logger::err(str::format("Failed to write optical camera capture for frame ", frame));
      }
    }
  }

  __forceinline void RtxFramePipeline::reconstructSceneImage(RtxContext& ctx, const Resources::RaytracingOutput& rtOutput, RtxFrameCapture capture) {
    using Reconstruction = frame::Schedule<recordUpscaling, rememberUpscaler, captureReconstruction>;
    static_assert(Reconstruction::orders<recordUpscaling, rememberUpscaler>);
    static_assert(Reconstruction::orders<rememberUpscaler, captureReconstruction>);
    Reconstruction::record(ctx, rtOutput, capture);
  }

  __forceinline void RtxFramePipeline::recordUpscaling(RtxContext& ctx, const FrameResources& rtOutput, RtxFrameCapture) {
    using Mode = RtxContext::InternalUpscaler;
    using DLSS = frame::Schedule<prepareReconstructionExposure, dispatchDLSS>;
    using RayReconstruction = frame::Schedule<prepareReconstructionExposure, dispatchRayReconstruction>;
    static_assert(DLSS::orders<prepareReconstructionExposure, dispatchDLSS>);
    static_assert(RayReconstruction::orders<prepareReconstructionExposure, dispatchRayReconstruction>);
    frame::choose<copySceneImage,
      frame::Choice<Mode::DLSS, DLSS>,
      frame::Choice<Mode::DLSS_RR, RayReconstruction>,
      frame::Choice<Mode::NIS, frame::Schedule<dispatchNIS>>,
      frame::Choice<Mode::TAAU, frame::Schedule<dispatchTemporalAA>>>(ctx.m_currentUpscaler, ctx, rtOutput);
  }

  __forceinline void RtxFramePipeline::rememberUpscaler(RtxContext& ctx, const FrameResources&, RtxFrameCapture) {
    ctx.m_previousUpscaler = ctx.m_currentUpscaler;
  }

  __forceinline void RtxFramePipeline::prepareReconstructionExposure(RtxContext& ctx, const FrameResources&) {
    // Reconstruction can consume exposure resources before auto-exposure runs.
    ctx.m_common->metaAutoExposure().createResources(&ctx);
  }

  __forceinline void RtxFramePipeline::copySceneImage(RtxContext& ctx, const FrameResources& rtOutput) {
    ctx.copyImage(
      rtOutput.m_finalOutput.resource(Resources::AccessType::Write).image,
      { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      { 0, 0, 0 },
      rtOutput.m_compositeOutput.image(Resources::AccessType::Read),
      { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      { 0, 0, 0 },
      rtOutput.m_compositeOutputExtent);
  }

  __forceinline void RtxFramePipeline::captureReconstruction(RtxContext& ctx, const FrameResources& rtOutput, RtxFrameCapture capture) {
    if (capture.screenImage && DxvkPathtracerGbuffer::logDispatch()) {
      ctx.m_common->metaPathtracerGbuffer().logPsrDispatchWidths(&ctx, rtOutput.m_compositeOutputExtent, rtOutput.m_raytraceArgs);
    }
    if (capture.capturesDebugImages()) {
      captureOpticalCamera(ctx.m_device->getCurrentFrameId(), rtOutput.m_raytraceArgs);
      ctx.takeScreenshot("rtxImagePostUpscaling", rtOutput.m_finalOutput.resource(Resources::AccessType::Read).image);
      if (ctx.m_currentUpscaler == RtxContext::InternalUpscaler::DLSS_RR) {
        const bool compacted = rtOutput.m_raytraceArgs.sparseRenderingArgs.mode != SparseRenderingMode::Off;
        ctx.takeScreenshot("rrDiffuseGuide", compacted ? rtOutput.m_primaryAlbedoDLSSRR.image : rtOutput.m_primaryAlbedo.image);
        ctx.takeScreenshot("rrSpecularGuide", compacted ? rtOutput.m_primarySpecularAlbedoDLSSRR.image : rtOutput.m_primarySpecularAlbedo.image(Resources::AccessType::Read));
        ctx.takeScreenshot("rrNormalGuide", rtOutput.m_primaryWorldShadingNormalDLSSRR.image(Resources::AccessType::Read));
        ctx.takeScreenshot("rrDepthGuide", rtOutput.m_primaryDepthDLSSRR.image(Resources::AccessType::Read));
        const bool optical = (rtOutput.m_raytraceArgs.waterOpticsMode & GBUFFER_WATER_OPTICS_RECORD) != 0;
        if (optical) {
          ctx.takeScreenshot("rrOpticalGuide", rtOutput.m_rayReconstructionReflectionGuide.image);
          if (env::getEnvVar("KAVORA_OPTICAL_HISTORY_CAPTURE") == "1") {
            const auto frame = ctx.m_device->getCurrentFrameId();
            if (const auto water = ctx.m_common->metaPathtracerGbuffer().waterOpticsCapture(frame)) {
              ctx.takeScreenshot("waterOpticsCurrent", water->current.surface.image);
              ctx.takeScreenshot("waterOpticsPrevious", water->previous.surface.image);
              ctx.takeScreenshot("waterEndpointCurrent", water->current.endpoints.image);
              ctx.takeScreenshot("waterEndpointPrevious", water->previous.endpoints.image);
              ctx.takeScreenshot("waterSurfaceId", water->surfaceId.image);
            }
          }
        }
        const auto& motion = optical ? rtOutput.m_rayReconstructionPrimaryMotion : rtOutput.m_primaryScreenSpaceMotionVector;
        ctx.takeScreenshot("rrMotionGuide", motion.image);
        ctx.takeScreenshot("rrDisocclusionMask", DxvkRayReconstruction::disocclusionGuide(
          DxvkRayReconstruction::DispatchResources(rtOutput), optical).image);
        ctx.takeScreenshot("rrSpecularMotionGuide", rtOutput.m_rayReconstructionSpecularMotion.image);
        ctx.takeScreenshot("rrRoughnessGuide", rtOutput.m_primaryPerceptualRoughness.image);
        ctx.takeScreenshot("primaryResolvedDepth", rtOutput.m_primaryDepth.image);
        ctx.takeScreenshot("primaryResolvedMotion", rtOutput.m_primaryScreenSpaceMotionVector.image);
        if (compacted) {
          ctx.takeScreenshot("compactedPixelIndices", rtOutput.m_sparseRenderingCompactedPixelIndices.image);
          ctx.takeScreenshot("tileActiveCounts", rtOutput.m_sparseRenderingTileActiveCounts.image);
        }
      }
    }
  }

  void RtxFramePipeline::dispatchDLSS(RtxContext& ctx, const Resources::RaytracingOutput& rtOutput) {
    DxvkDLSS& dlss = ctx.m_common->metaDLSS();
    dlss.dispatch(&ctx, ctx.m_execBarriers, DxvkDLSS::DLSSDispatchResources(rtOutput), ctx.m_resetHistory);
  }

  void RtxFramePipeline::dispatchRayReconstruction(RtxContext& ctx, const Resources::RaytracingOutput& rtOutput) {
    DxvkRayReconstruction& rayReconstruction = ctx.m_common->metaRayReconstruction();
    const auto& args = rtOutput.m_raytraceArgs;
    rayReconstruction.dispatch(&ctx, ctx.m_execBarriers, DxvkRayReconstruction::DispatchResources(rtOutput), {
      .compositeOutputExtent = rtOutput.m_compositeOutputExtent,
      .enableRaytracedRenderTarget = args.enableRaytracedRenderTarget,
      .debugView = args.debugView,
      .debugKnob = args.debugKnob,
      .frameIdx = args.frameIdx,
      .useOpticalGuides = (args.waterOpticsMode & GBUFFER_WATER_OPTICS_RECORD) != 0,
      .useCameraFogGuide = usesCameraFogGuide(args),
      .sparseRenderingArgs = args.sparseRenderingArgs,
    }, {
      .resetHistory = ctx.m_resetHistory,
      .frameTimeMilliseconds = GlobalTime::get().deltaTimeMs(),
    });
  }

  void RtxFramePipeline::dispatchNIS(RtxContext& ctx, const Resources::RaytracingOutput& rtOutput) {
    ScopedGpuProfileZone(&ctx, "NIS");
    ctx.setFramePassStage(RtxFramePassStage::NIS);
    ctx.getCommonObjects()->metaNIS().dispatch(&ctx, rtOutput.m_compositeOutput, rtOutput.m_finalOutput);
  }

  void RtxFramePipeline::dispatchTemporalAA(RtxContext& ctx, const Resources::RaytracingOutput& rtOutput) {
    ScopedGpuProfileZone(&ctx, "TAA");
    ctx.setFramePassStage(RtxFramePassStage::TAA);

    DxvkTemporalAA& taa = ctx.m_common->metaTAA();
    RtCamera& mainCamera = ctx.getSceneManager().getCamera();
    const bool isViewHistoryInvalidated = mainCamera.isViewHistoryInvalidated(ctx.m_device->getCurrentFrameId());

    if (taa.isActive() && !isViewHistoryInvalidated) {
      float jitterOffset[2];
      mainCamera.getJittering(jitterOffset);

      taa.dispatch(&ctx,
        ctx.getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE),
        mainCamera.getShaderConstants().resolution,
        jitterOffset,
        rtOutput.m_compositeOutput.resource(Resources::AccessType::Read),
        rtOutput.m_primaryScreenSpaceMotionVector,
        rtOutput.m_finalOutput.resource(Resources::AccessType::Write),
        true);
    }
  }
}

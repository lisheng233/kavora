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
#include <glm/gtc/packing.hpp>
#include <cstring>

#include "rtx_global_volumetrics.h"
#include "rtx/pass/cloud_noise.h"
#include "rtx_animation_time.h"
#include "dxvk_device.h"
#include "rtx_render/rtx_shader_manager.h"
#include "rtx_composite.h"
#include "../util/util_global_time.h"

#include "rtx/pass/common_binding_indices.h"
#include "rtx/pass/clouds/cloud_ambient_binding_indices.h"
#include "rtx/pass/clouds/cloud_lighting_binding_indices.h"
#include "rtx/pass/clouds/cloud_lighting_cache.h"
#include "rtx/pass/clouds/cloud_neural_model.h"
#include "rtx/pass/clouds/cloud_shadow.h"
#include "rtx/pass/clouds/cloud_sky_binding_indices.h"
#include "rtx/pass/volumetrics/volume_nrc.h"
#include "rtx/pass/volumetrics/volume_sky_sampling.h"
#include "rtx/pass/volumetrics/air_shadow.h"

#include <rtx_shaders/volume_nrc_train.h>
#include <rtx_shaders/volume_nrc_root.h>
#include <rtx_shaders/volume_nrc_trace.h>
#include <rtx_shaders/volume_nrc_apply.h>
#include <rtx_shaders/volume_nrc_encode.h>
#include <rtx_shaders/volume_nrc_predict.h>
#include <rtx_shaders/air_shadow.h>
#include <rtx_shaders/generate_cloud_ambient.h>
#include <rtx_shaders/generate_cloud_local_light.h>
#include <rtx_shaders/generate_cloud_neural_light.h>
#include <rtx_shaders/generate_cloud_shadow.h>
#include <rtx_shaders/generate_cloud_sky.h>
#include <rtx_shaders/volume_sky_cdf.h>
#include <rtx_shaders/volume_sky_moments.h>
#include <rtx_shaders/volume_sky_samples.h>

#include "dxvk_scoped_annotation.h"
#include "rtx_context.h"
#include "rtx_imgui.h"

namespace dxvk {

  // Defined within an unnamed namespace to ensure unique definition across binary
  namespace {
    class GenerateCloudShadowShader : public ManagedShader {
      SHADER_SOURCE(GenerateCloudShadowShader, VK_SHADER_STAGE_COMPUTE_BIT, generate_cloud_shadow)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_TEXTURE2DARRAY(CLOUD_LIGHTING_BINDING_OUTPUT)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GenerateCloudShadowShader);

    class GenerateCloudLocalLightShader : public ManagedShader {
      SHADER_SOURCE(GenerateCloudLocalLightShader, VK_SHADER_STAGE_COMPUTE_BIT, generate_cloud_local_light)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_TEXTURE3D(CLOUD_LIGHTING_BINDING_OUTPUT)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GenerateCloudLocalLightShader);

    class GenerateCloudNeuralLightShader : public ManagedShader {
      SHADER_SOURCE(GenerateCloudNeuralLightShader, VK_SHADER_STAGE_COMPUTE_BIT, generate_cloud_neural_light)
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_TEXTURE3D(CLOUD_NEURAL_OUTPUT_BINDING)
        STRUCTURED_BUFFER(CLOUD_NEURAL_WEIGHTS_BINDING)
      END_PARAMETER()
    };

    class GenerateCloudAmbientShader : public ManagedShader {
      SHADER_SOURCE(GenerateCloudAmbientShader, VK_SHADER_STAGE_COMPUTE_BIT, generate_cloud_ambient)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        SAMPLERCUBE(CLOUD_AMBIENT_BINDING_PROBE)
        SAMPLER(CLOUD_AMBIENT_BINDING_SAMPLER)
        RW_TEXTURE2D(CLOUD_AMBIENT_BINDING_OUTPUT)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GenerateCloudAmbientShader);

    class AirShadowShader : public ManagedShader {
      SHADER_SOURCE(AirShadowShader, VK_SHADER_STAGE_COMPUTE_BIT, air_shadow)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_TEXTURE2DARRAY(AIR_SHADOW_BUILD_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(AirShadowShader);

    class GenerateCloudSkyShader : public ManagedShader {
      SHADER_SOURCE(GenerateCloudSkyShader, VK_SHADER_STAGE_COMPUTE_BIT, generate_cloud_sky)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_TEXTURE2DARRAY(CLOUD_SKY_BINDING_OUTPUT)
        SAMPLERCUBE(CLOUD_SKY_BINDING_PROBE)
        SAMPLER(CLOUD_SKY_BINDING_AIR_SAMPLER)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(GenerateCloudSkyShader);

    class VolumeSkyCdfShader : public ManagedShader {
      SHADER_SOURCE(VolumeSkyCdfShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_sky_cdf)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        SAMPLERCUBE(VOLUME_SKY_PROBE_BINDING)
        SAMPLER(VOLUME_SKY_PROBE_SAMPLER_BINDING)
        RW_TEXTURE2D(VOLUME_SKY_CDF_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeSkyCdfShader);

    class VolumeSkySamplesShader : public ManagedShader {
      SHADER_SOURCE(VolumeSkySamplesShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_sky_samples)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        SAMPLERCUBE(VOLUME_SKY_PROBE_BINDING)
        SAMPLER(VOLUME_SKY_PROBE_SAMPLER_BINDING)
        TEXTURE2D(VOLUME_SKY_CDF_BINDING)
        RW_TEXTURE2D(VOLUME_SKY_SAMPLES_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeSkySamplesShader);

    class VolumeSkyMomentsShader : public ManagedShader {
      SHADER_SOURCE(VolumeSkyMomentsShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_sky_moments)
      BEGIN_PARAMETER()
        RW_TEXTURE2D(VOLUME_SKY_SAMPLES_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeSkyMomentsShader);

    class VolumeNrcRootShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcRootShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_root)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_STRUCTURED_BUFFER(VOLUME_NRC_SKY_STATS_BINDING)
        TEXTURE2D(VOLUME_NRC_SKY_SAMPLES_BINDING)
        RW_STRUCTURED_BUFFER(VOLUME_NRC_OBSERVATIONS_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcRootShader);

    class VolumeNrcTraceShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcTraceShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_trace)
      BINDLESS_ENABLED()
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        TEXTURE2D(VOLUME_NRC_SKY_SAMPLES_BINDING)
        { VOLUME_NRC_OBSERVATIONS_BINDING, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, VK_IMAGE_VIEW_TYPE_MAX_ENUM,
          VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT },
        RW_STRUCTURED_BUFFER(VOLUME_NRC_SURFACE_PARAMS_BINDING)
        RW_STRUCTURED_BUFFER(VOLUME_NRC_SURFACE_COUNTER_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_SURFACE_RADIANCE_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_WEIGHTS_BINDING)
        SAMPLER3D(VOLUME_NRC_ENCODING_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcTraceShader);

    class VolumeNrcTrainShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcTrainShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_train)
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        STRUCTURED_BUFFER(VOLUME_NRC_OBSERVATIONS_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_SURFACE_RADIANCE_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_FEATURES_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_PARAMETERS_BINDING)
        RW_STRUCTURED_BUFFER(VOLUME_NRC_GRADIENTS_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcTrainShader);

    class VolumeNrcApplyShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcApplyShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_apply)
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        RW_STRUCTURED_BUFFER(VOLUME_NRC_FEATURES_BINDING)
        RW_STRUCTURED_BUFFER(VOLUME_NRC_PARAMETERS_BINDING)
        STRUCTURED_BUFFER(VOLUME_NRC_GRADIENTS_BINDING)
        RW_STRUCTURED_BUFFER(VOLUME_NRC_WEIGHTS_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcApplyShader);

    class VolumeNrcEncodeShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcEncodeShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_encode)
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        STRUCTURED_BUFFER(VOLUME_NRC_FEATURES_BINDING)
        RW_TEXTURE3D(VOLUME_NRC_ENCODING_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcEncodeShader);

    class VolumeNrcPredictShader : public ManagedShader {
      SHADER_SOURCE(VolumeNrcPredictShader, VK_SHADER_STAGE_COMPUTE_BIT, volume_nrc_predict)
      BEGIN_PARAMETER()
        COMMON_RAYTRACING_BINDINGS
        STRUCTURED_BUFFER(VOLUME_NRC_WEIGHTS_BINDING)
        SAMPLER3D(VOLUME_NRC_ENCODING_BINDING)
        RW_TEXTURE3D(VOLUME_NRC_RADIANCE_BINDING)
      END_PARAMETER()
    };

    PREWARM_SHADER_PIPELINE(VolumeNrcPredictShader);
  }

  static const std::array<RtxGlobalVolumetrics::Preset, RtxGlobalVolumetrics::PresetCount> Presets = {
      RtxGlobalVolumetrics::Preset( // Default
          Vector3(0.999f, 0.999f, 0.999f),  // transmittanceColor
          200.0f,                         // transmittanceMeasurementDistance
          Vector3(0.999f, 0.999f, 0.999f),  // singleScatteringAlbedo
          0.0f                             // anisotropy
      ),
      RtxGlobalVolumetrics::Preset( // HeavyFog
          Vector3(0.85f, 0.85f, 0.85f),
          5.0f,
          Vector3(0.9f, 0.9f, 0.9f),
          -0.2f
      ),
      RtxGlobalVolumetrics::Preset( // LightFog
          Vector3(0.93f, 0.93f, 0.93f),
          15.0f,
          Vector3(0.95f, 0.95f, 0.95f),
          -0.1f
      ),
      RtxGlobalVolumetrics::Preset( // Mist
          Vector3(0.96f, 0.96f, 0.96f),
          50.0f,
          Vector3(0.98f, 0.98f, 0.98f),
          0.1f
      ),
      RtxGlobalVolumetrics::Preset( // Haze
          Vector3(0.9f, 0.85f, 0.75f),
          70.0f,
          Vector3(0.8f, 0.8f, 0.8f),
          0.2f
      ),
      RtxGlobalVolumetrics::Preset( // Dust
          Vector3(0.87f, 0.73f, 0.5f),
          60.0f,
          Vector3(0.85f, 0.75f, 0.65f),
          0.4f
      ),
      RtxGlobalVolumetrics::Preset( // Smoke
          Vector3(0.87f, 0.73f, 0.5f),
          20.0f,
          Vector3(0.85f, 0.75f, 0.65f),
          0.6f
      )
  };

  RtxGlobalVolumetrics::RtxGlobalVolumetrics(DxvkDevice* device) : CommonDeviceObject(device), RtxPass(device) {}


  void RtxGlobalVolumetrics::showImguiUserSettings() {
    RemixGui::Checkbox("Enable Volumetric Lighting", &enableObject());
  }

  void RtxGlobalVolumetrics::showImguiSettings() {

    if (RemixGui::CollapsingHeader("Volumetric Lighting", ImGuiTreeNodeFlags_DefaultOpen)) {
      ImGui::Indent();

      RemixGui::Checkbox("Enable Volumetric Lighting", &enableObject());
      {
        ImGui::Indent();
        ImGui::BeginDisabled(!enable());

        const char* volumericPresetName[] = {
          "-Select Preset and Hit Apply-",
          "Default",
          "Heavy Fog",
          "Light Fog",
          "Mist",
          "Haze",
          "Dust",
          "Smoke",
        };
        static_assert((sizeof(volumericPresetName) / sizeof(volumericPresetName[0]) - 1) == PresetType::PresetCount);

        ImGui::Text("Volumetric Visual Presets:");

        const float indent = 60.0f;
        static int itemIndex = 0;
        ImGui::PushItemWidth(ImMax(ImGui::GetContentRegionMax().x - indent, 1.0f));
        ImGui::PushID("volumetric visual preset");
        ImGui::ListBox("", &itemIndex, &volumericPresetName[0], (int) PresetType::PresetCount + 1, 3);
        ImGui::PopID();
        ImGui::PopItemWidth();

        if (ImGui::Button("Apply", ImVec2(ImMax(ImGui::GetContentRegionMax().x - indent, 1.0f), 0)) && itemIndex > 0) {
          setPreset((PresetType) (itemIndex - 1));
          itemIndex = 0;
        }

        RemixGui::Separator();

        static bool showAdvanced = false;
        RemixGui::Checkbox("Show Advanced Material Options", &showAdvanced);

        if (showAdvanced) {
          RemixGui::DragFloat3("Transmittance Color", &transmittanceColorObject(), 0.01f, 0.0f, MaxTransmittanceValue, "%.3f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Transmittance Measurement Distance", &transmittanceMeasurementDistanceMetersObject(), 0.25f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat3("Single Scattering Albedo", &singleScatteringAlbedoObject(), 0.01f, 0.0f, 1.0f, "%.3f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Anisotropy", &anisotropyObject(), 0.01f, -.99f, .99f, "%.3f", ImGuiSliderFlags_AlwaysClamp);

          RemixGui::Separator();

          RemixGui::Checkbox("Enable Heterogeneous Fog", &enableHeterogeneousFogObject());

          ImGui::BeginDisabled(!enableHeterogeneousFog());
          RemixGui::DragFloat("Noise Field Substep Size", &noiseFieldSubStepSizeMetersObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragInt("Noise Field Number of Octaves", &noiseFieldOctavesObject(), 0.05f, 1, 8, "%d", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Time Scale", &noiseFieldTimeScaleObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Density Scale", &noiseFieldDensityScaleObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Density Exponent", &noiseFieldDensityExponentObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Initial Frequency", &noiseFieldInitialFrequencyPerMeterObject(), 0.01f, 0.0f, FLT_MAX, "%.3f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Lacunarity", &noiseFieldLacunarityObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Noise Field Gain", &noiseFieldGainObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          ImGui::EndDisabled();
        }

        RemixGui::Separator();

        RemixGui::Checkbox("Atmosphere Enabled", &enableAtmosphereObject());
        ImGui::Indent();
        ImGui::BeginDisabled(!enableAtmosphere());
        {
          RemixGui::DragFloat("Planet Radius", &atmospherePlanetRadiusMetersObject(), 0.1f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::DragFloat("Height", &atmosphereHeightMetersObject(), 0.1f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          RemixGui::Checkbox("Inverted", &atmosphereInvertedObject());
          ImGui::EndDisabled();
        }
        ImGui::Unindent();

        RemixGui::Separator();
        RemixGui::Checkbox("Enable Legacy Fog Remapping", &enableFogRemapObject());
        RemixGui::Separator();

        ImGui::BeginDisabled(!enableFogRemap());
        {
          ImGui::Indent();

          RemixGui::Checkbox("Enable Fog Color Remapping", &enableFogColorRemapObject());

          RemixGui::Checkbox("Enable Fog Max Distance Remapping", &enableFogMaxDistanceRemapObject());

          ImGui::BeginDisabled(!enableFogMaxDistanceRemap());
          {
            // Use dynamic bounds to prevent min > max configurations
            RemixGui::DragFloat("Legacy Max Distance Min", &fogRemapMaxDistanceMinMetersObject(), 0.25f, 0.0f, fogRemapMaxDistanceMaxMeters(), "%.2f", ImGuiSliderFlags_AlwaysClamp);
            RemixGui::DragFloat("Legacy Max Distance Max", &fogRemapMaxDistanceMaxMetersObject(), 0.25f, fogRemapMaxDistanceMinMeters(), FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
            RemixGui::DragFloat("Remapped Transmittance Measurement Distance Min", &fogRemapTransmittanceMeasurementDistanceMinMetersObject(), 0.25f, 0.0f, fogRemapTransmittanceMeasurementDistanceMaxMeters(), "%.2f", ImGuiSliderFlags_AlwaysClamp);
            RemixGui::DragFloat("Remapped Transmittance Measurement Distance Max", &fogRemapTransmittanceMeasurementDistanceMaxMetersObject(), 0.25f, fogRemapTransmittanceMeasurementDistanceMinMeters(), FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);
          }
          ImGui::EndDisabled();

          RemixGui::DragFloat("Color Multiscattering Scale", &fogRemapColorMultiscatteringScaleObject(), 0.01f, 0.0f, FLT_MAX, "%.2f", ImGuiSliderFlags_AlwaysClamp);

          ImGui::Unindent();
        }
        ImGui::EndDisabled();

        ImGui::EndDisabled();
        ImGui::Unindent();
      }

      RemixGui::Separator();
      ImGui::Dummy({ 0, 4 });
      {
        ImGui::Indent();
        m_device->getCommon()->metaComposite().showDepthBasedFogImguiSettings();
        ImGui::Unindent();
      }

      ImGui::Unindent();
    }
  }


  void RtxGlobalVolumetrics::setPreset(const PresetType presetType) {
    const RtxGlobalVolumetrics::Preset& preset = Presets[presetType];

    // Set RTX options using the values from the preset
    transmittanceColor.setDeferred(preset.transmittanceColor);
    transmittanceMeasurementDistanceMeters.setDeferred(preset.transmittanceMeasurementDistance);
    singleScatteringAlbedo.setDeferred(preset.singleScatteringAlbedo);
    anisotropy.setDeferred(preset.anisotropy);
    enableFogRemap.setDeferred(false);
  }

  // This function checks the fog density to determine using physical fog or fix function fog.
  // When the fog density is over threshold, we will use fix function fog as call back.
  // A typical use for this function is checking if the player is in the water, which has high density and we want to use fix function fog.
  // Note: Fogs in Portal uses linear fix fog function, so the density can only be approximated
  bool shouldConvertToPhysicalFog(const FogState& fogState, const float fogDensityThrehold) {
    if (fogState.mode == D3DFOG_NONE || (fogState.mode == D3DFOG_LINEAR && fogState.end < 1e-7f)) {
      return true;
    }

    // Exponential fog function approximation with linear fog function:
    // Push the linear function start point (x = 0) towards exponential function,
    // then make the exp function as close as to the linear function when x=end (make the exp function curve convergence to the linear)
    // ExpFunc(0) = Linear(0) -> Move linear function to match exp function start point, we get a new linear function Linear'(x)
    // ExpFunc(end) ~ Linear'(end)
    // e^(-D * f) = (eps + (1 - (f - n) / f)
    // => D = ln(1 / (eps + (1 - (f - n) / f ) ) ) / f
    constexpr float epsilon = 0.001f;

    const float n = fogState.scale;
    const float invF = 1.0f / fogState.end;

    const float approximateExpFarPointValue = epsilon + n * invF; // eps + (1.0f - (f - n) / f) = esp + (1.0f - n / f)
    const float approximateDensity = std::log(1.0f / approximateExpFarPointValue) * invF;

    return approximateDensity < fogDensityThrehold;
  }

  VolumeArgs RtxGlobalVolumetrics::getVolumeArgs(const CameraManager& cameraManager, const FogState& fogState) {
    // Calculate the volumetric parameters from options and the fixed function fog state

    // Note: Volumetric transmittance color option is in gamma space, so must be converted to linear for usage in the volumetric system.
    Vector3 transmittanceColorLinear{ sRGBGammaToLinear(transmittanceColor()) };

    // Note: Fall back to usual default in cases such as the "none" D3D fog mode, no fog remapping specified, or invalid values in the fog mode derivation
    // (such as dividing by zero).
    float transmittanceMeasurementDistance = transmittanceMeasurementDistanceMeters() * RtxOptions::getMeterToWorldUnitScale();
    Vector3 multiScatteringEstimate = fogAmbientRadiance();

    // Check if fog density is below the configurable threshold to determine if physical volumetrics should be used.
    // This threshold was created specifically for Portal RTX's underwater fixed function fog.
    const bool canUsePhysicalFog = shouldConvertToPhysicalFog(fogState, waterFogDensityThreshold());

    if (
      enableFogRemap() &&
      // Note: Only consider remapping fog if any fixed function fog is actually enabled (not the "none" mode).
      fogState.mode != D3DFOG_NONE &&
      canUsePhysicalFog
    ) {
      // Handle Fog Color remapping
      // Note: This must happen first as max distance remapping will depend on the luminance derived from the color determined here.
      if (enableFogColorRemap()) {
        // Note: Legacy fixed function fog color is in gamma space as all the rendering in old games was typically in gamma space, same assumption we make
        // for textures/lights.
        transmittanceColorLinear = sRGBGammaToLinear(fogState.color);
      }

      // Clamp to avoid black color, which may cause NaN issue.
      transmittanceColorLinear = clamp(transmittanceColorLinear, Vector3(MinTransmittanceValue), Vector3(MaxTransmittanceValue));

      // Handle Fog Max Distance remapping

      if (enableFogMaxDistanceRemap()) {
        // Switch transmittance measurement distance derivation from D3D9 fog based on which fog mode is in use

        if (fogState.mode == D3DFOG_LINEAR) {
          float fogRemapMaxDistanceMin { fogRemapMaxDistanceMinMeters() * RtxOptions::getMeterToWorldUnitScale() };
          float fogRemapMaxDistanceMax { fogRemapMaxDistanceMaxMeters() * RtxOptions::getMeterToWorldUnitScale() };
          float fogRemapTransmittanceMeasurementDistanceMin { fogRemapTransmittanceMeasurementDistanceMinMeters() * RtxOptions::getMeterToWorldUnitScale() };
          float fogRemapTransmittanceMeasurementDistanceMax { fogRemapTransmittanceMeasurementDistanceMaxMeters() * RtxOptions::getMeterToWorldUnitScale() };

          // Note: Ensure the mins and maxes are consistent with each other (swap if inverted).
          if (fogRemapMaxDistanceMin > fogRemapMaxDistanceMax) {
            std::swap(fogRemapMaxDistanceMin, fogRemapMaxDistanceMax);
          }
          if (fogRemapTransmittanceMeasurementDistanceMin > fogRemapTransmittanceMeasurementDistanceMax) {
            std::swap(fogRemapTransmittanceMeasurementDistanceMin, fogRemapTransmittanceMeasurementDistanceMax);
          }

          float const maxDistanceRange { fogRemapMaxDistanceMax - fogRemapMaxDistanceMin };
          float const transmittanceMeasurementDistanceRange { fogRemapTransmittanceMeasurementDistanceMax - fogRemapTransmittanceMeasurementDistanceMin };
          
          // Handle zero range case (min == max) to avoid division by zero
          float normalizedRange = 0.0f;
          if (maxDistanceRange > 0.0f) {
            // Todo: Scene scale stuff ignored for now because scene scale stuff is not actually functioning properly. Add back in if it's ever fixed.
            // Note: Remap the end fog state distance into renderer units so that options can all be in renderer units (to be consistent with everything else).
            // normalizedRange = (fogState.end * sceneScale() - fogRemapMaxDistanceMin) / maxDistanceRange;
            normalizedRange = (fogState.end - fogRemapMaxDistanceMin) / maxDistanceRange;
          }

          transmittanceMeasurementDistance = normalizedRange * transmittanceMeasurementDistanceRange + fogRemapTransmittanceMeasurementDistanceMin;
        } else if (fogState.mode == D3DFOG_EXP || fogState.mode == D3DFOG_EXP2) {
          // Note: Derived using the following, doesn't take fog color into account but that is fine for a rough estimate:
          // density = -ln(color) / measurement_distance (For exp)
          // density^2 = -ln(color) / measurement_distance (For exp2)

          if (fogState.density != 0.0f) {
            float const transmittanceColorLuminance { sRGBLuminance(transmittanceColorLinear) };

            transmittanceMeasurementDistance = -log(transmittanceColorLuminance) / fogState.density;
            // Todo: Scene scale stuff ignored for now because scene scale stuff is not actually functioning properly. Add back in if it's ever fixed.
            // Note: Convert transmittance measurement distance into our engine's units (from game-specific world units due to being derived
            // from the D3D9 side of things). This in effect is the same as dividing the density by the scene scale.
            // transmittanceMeasurementDistance *= sceneScale();
          }
        }
      }

      // Add some "ambient" from the original fog as a constant term applied to fog during preintegration
      multiScatteringEstimate += sRGBGammaToLinear(fogState.color) * fogRemapColorMultiscatteringScale();
    }

    // Calculate scattering and attenuation coefficients for the volume

    Vector3 const volumetricAttenuationCoefficient{
      -log(transmittanceColorLinear.x) / transmittanceMeasurementDistance,
      -log(transmittanceColorLinear.y) / transmittanceMeasurementDistance,
      -log(transmittanceColorLinear.z) / transmittanceMeasurementDistance
    };
    Vector3 const volumetricScatteringCoefficient{ volumetricAttenuationCoefficient * singleScatteringAlbedo() };

    const RtCamera& mainCamera = cameraManager.getMainCamera();

    // Set Volumetric Arguments

    VolumeArgs volumeArgs = { };
    volumeArgs.air = m_device->getCommon()->getSceneManager().getLightManager().getAirArgs();
    const Vector3 airUp(volumeArgs.air.up.x, volumeArgs.air.up.y, volumeArgs.air.up.z);
    const Vector3 airReference = Vector3(volumeArgs.air.groundReference.x,
      volumeArgs.air.groundReference.y, volumeArgs.air.groundReference.z)
      + mainCamera.getPosition() - airUp * dot(mainCamera.getPosition(), airUp);
    volumeArgs.air.groundReference = airReference;

    const float cloudWorldScale = RtxOptions::getMeterToWorldUnitScale();
    auto& clouds = volumeArgs.clouds;
    clouds.enable = CloudOptions::sceneEnabled();
    clouds.referenceViewScattering = CloudOptions::referenceViewScattering();
    const auto renderExtent = m_device->getCommon()->getResources().getDownscaleDimensions();
    clouds.viewAngularFootprint = 2.0f * std::tan(mainCamera.getFov() * 0.5f) / float(std::max(renderExtent.height, 1u));
    clouds.up = RtxOptions::zUp() ? Vector3(0, 0, 1) : Vector3(0, 1, 0);
    const double time = double(CloudOptions::worldTimeSeconds()) * CloudOptions::windSpeed();
    constexpr double radiansPerDegree = 3.14159265358979323846 / 180.0;
    const double windX = std::cos(20.0 * radiansPerDegree) * 10.0 * time;
    const double windZ = std::sin(20.0 * radiansPerDegree) * 10.0 * time;
    const double windY = 5.0 * time;
    clouds.shapeScale = CloudOptions::shapeScaleMeters() * cloudWorldScale;
    const double metresToWorld = clouds.shapeScale / 1000.0;
    const Vector3 lowWind(float(windX * metresToWorld), float(windY * metresToWorld), float(windZ * metresToWorld));
    const Vector3 windOffset = RtxOptions::zUp() ? Vector3(lowWind.x, lowWind.z, lowWind.y) : lowWind;

    const uint32_t frame = m_device->getCurrentFrameId();
    const auto now = std::chrono::steady_clock::now();
    const bool continuous = m_cloudHistoryValid && m_previousCloudFrame + 1 == frame;
    const bool reprojectWind = continuous && !mainCamera.isCameraCut();
    clouds.previousWindDelta = reprojectWind
      ? m_previousCloudWindOffset - windOffset : Vector3(0.f);
    m_previousCloudWindOffset = windOffset;
    m_previousCloudFrame = frame;
    m_cloudHistoryValid = clouds.enable;
    clouds.baseHeight = (CloudOptions::worldBaseHeightMeters() + CloudOptions::altitudeOffsetMeters()) * cloudWorldScale;
    clouds.thickness = CloudOptions::thicknessMeters() * cloudWorldScale;
    const auto sceneOrigin = m_device->getCommon()->getSceneManager().getSceneOrigin();
    const double originX = sceneOrigin.x / metresToWorld;
    const double originZ = sceneOrigin.y / metresToWorld;
    // The 512 km weather modulation and the sheared 2 km noise share this repeat.
    constexpr double lowPeriod = 2560000.0;
    const float offsetX = float(std::remainder(windX - originX, lowPeriod) * metresToWorld);
    const float offsetZ = float(std::remainder(windZ - originZ, lowPeriod) * metresToWorld);
    const float offsetY = float(std::remainder(windY, 2000.0) * metresToWorld);
    clouds.windOffset = RtxOptions::zUp() ? Vector3(offsetX, offsetZ, offsetY) : Vector3(offsetX, offsetY, offsetZ);

    const double highWindX = std::cos(70.0 * radiansPerDegree) * 30.0 * time;
    const double highWindZ = std::sin(70.0 * radiansPerDegree) * 30.0 * time;
    const Vector3 highWind(float(1.5 * highWindX * metresToWorld), 0, float(1.5 * highWindZ * metresToWorld));
    const Vector3 highWindOffset = RtxOptions::zUp() ? Vector3(highWind.x, highWind.z, highWind.y) : highWind;
    clouds.previousHighWindDelta = reprojectWind ? m_previousHighCloudWindOffset - highWindOffset : Vector3(0.f);
    m_previousHighCloudWindOffset = highWindOffset;
    constexpr double highPeriod = 3144000.0; // Common period of the 786 km map and 24 km curl.
    clouds.highMapOrigin = Vector2(float(std::remainder(originX - highWindX, highPeriod)),
      float(std::remainder(originZ - highWindZ, highPeriod)));
    constexpr double goldenAngle = 2.39996322973;
    const double lookupX = (originX - 1.5 * highWindX) / 20000.0;
    const double lookupZ = (originZ - 1.5 * highWindZ) / 20000.0;
    const double c = std::cos(goldenAngle);
    const double s = std::sin(goldenAngle);
    clouds.highLookupOrigin = Vector2(float(std::remainder(c * lookupX - s * lookupZ, 1.0)),
      float(std::remainder(s * lookupX + c * lookupZ, 1.0)));
    clouds.extinction = CloudOptions::extinctionPerMeter() / cloudWorldScale;
    const float rain = std::clamp(CloudOptions::weather(), 0.0f, 1.0f);
    clouds.coverage = CloudOptions::coverage();
    const float elapsed = std::chrono::duration<float>(now - m_previousCloudTime).count();
    // Revelation declares a wetness and dryness half-life of 16 deciseconds.
    m_cloudWetness = continuous ? std::lerp(rain, m_cloudWetness, std::exp2(-elapsed / 1.6f)) : rain;
    m_previousCloudTime = now;
    clouds.wetness = m_cloudWetness;
    const Vector3 cameraPosition = mainCamera.getPosition();
    clouds.groundReference = RtxOptions::zUp()
      ? Vector3(cameraPosition.x, cameraPosition.y, 0)
      : Vector3(cameraPosition.x, 0, cameraPosition.z);
    clouds.planetRadius = volumeArgs.air.enable
      ? (volumeArgs.air.innerRadius + volumeArgs.air.lowerDepth) / volumeArgs.air.worldToKilometers
        - dot(airReference, airUp)
      : 6360000.0f * cloudWorldScale;
    clouds.maxDistance = CloudOptions::maxDistanceMeters() * cloudWorldScale;
    clouds.highBaseHeight = std::max(clouds.baseHeight + clouds.thickness + 1000.0f * cloudWorldScale,
      CloudOptions::highAltitudeMeters() * cloudWorldScale);
    clouds.highThickness = CloudOptions::highThicknessMeters() * cloudWorldScale;
    clouds.highExtinction = CloudOptions::highExtinctionPerMeter() / cloudWorldScale;
    clouds.highCoverage = CloudOptions::highCoverage();
    clouds.highMaxDistance = CloudOptions::highMaxDistanceMeters() * cloudWorldScale;
    // Keep the diffuse-light atlas wider than the detailed view integration.
    clouds.lightMaxDistance = 60000.0f * cloudWorldScale;
    // Water droplets have negligible absorption in the visible spectrum.
    clouds.albedo = 1.0f;
    clouds.steps = CloudOptions::steps();
    clouds.highSteps = CloudOptions::highSteps();
    clouds.lightSteps = CloudOptions::lightSteps();
    clouds.multipleScattering = CloudOptions::multipleScattering();
    clouds.meterToWorld = cloudWorldScale;
    clouds.groundAlbedo = CloudOptions::groundAlbedo();

    volumeArgs.attenuationCoefficient = volumetricAttenuationCoefficient;
    volumeArgs.scatteringCoefficient = volumetricScatteringCoefficient;
    volumeArgs.enable = enable() && canUsePhysicalFog;
    volumeArgs.fogLighting = uint16_t(fogLighting());
    volumeArgs.ambientRadiance = multiScatteringEstimate;
    volumeArgs.fogCacheMaxSamples = historyInputsChanging() ? 8 : 24;
    volumeArgs.volumetricFogAnisotropy = anisotropy();
    if (waterVolumeEnabled()) {
      const Vector3 t = clamp(sRGBGammaToLinear(waterTransmittanceColor()), Vector3(MinTransmittanceValue), Vector3(1.0f));
      const float distance = waterTransmittanceMeasurementDistanceMeters() * RtxOptions::getMeterToWorldUnitScale();
      const Vector3 extinction(-std::log(t.x) / distance, -std::log(t.y) / distance, -std::log(t.z) / distance);
      volumeArgs.waterExtinction = extinction;
      volumeArgs.waterAnisotropy = waterAnisotropy();
      if (waterScatteringEnabled()) {
        volumeArgs.waterScattering = extinction * clamp(waterSingleScatteringAlbedo(), Vector3(0.0f), Vector3(1.0f));
      }
    }
    volumeArgs.fogIntegrationMode = std::min(fogIntegrationMode(), 1u);
    volumeArgs.fogIntegrationPixelStride = std::clamp(fogIntegrationPixelStride(), 2u, 32u);

    volumeArgs.enableNoiseFieldDensity = hasLitFog(volumeArgs) && enableHeterogeneousFog();
    volumeArgs.noiseFieldSubStepSize = noiseFieldSubStepSizeMeters() * RtxOptions::getMeterToWorldUnitScale();
    volumeArgs.noiseFieldOctaves = noiseFieldOctaves();
    volumeArgs.noiseFieldTimeScale = noiseFieldTimeScale();
    volumeArgs.noiseFieldDensityScale = noiseFieldDensityScale();
    volumeArgs.noiseFieldDensityExponent = noiseFieldDensityExponent();
    volumeArgs.noiseFieldInitialFrequency = noiseFieldInitialFrequencyPerMeter() / RtxOptions::getMeterToWorldUnitScale();
    volumeArgs.noiseFieldLacunarity = noiseFieldLacunarity();
    volumeArgs.noiseFieldGain = noiseFieldGain();


    const float invertedWorld = atmosphereInverted() ? -1.f : 1.f;
    const Vector3 sceneUpDirection = RtxOptions::zUp() ? Vector3(0, 0, invertedWorld) : Vector3(0, invertedWorld, 0);

    const float atmosphereHeight = atmosphereHeightMeters() * RtxOptions::getMeterToWorldUnitScale();
    const float planetRadius = atmospherePlanetRadiusMeters() * RtxOptions::getMeterToWorldUnitScale();
    const Vector3 ground = project(mainCamera.getPosition(), Vector3(), sceneUpDirection);

    volumeArgs.enableAtmosphere = enableAtmosphere();
    volumeArgs.sceneUpDirection = sceneUpDirection;
    volumeArgs.weatherSphereTop = ground + sceneUpDirection * atmosphereHeight;
    volumeArgs.weatherSphereRadius = planetRadius + atmosphereHeight;
    volumeArgs.maxAttenuationDistanceForNoAtmosphere = transmittanceMeasurementDistance * 5;
    volumeArgs.heightFogBaseHeight = heightFogBaseHeightMeters() * RtxOptions::getMeterToWorldUnitScale();
    volumeArgs.heightFogFalloff = heightFogFalloffMeters() * RtxOptions::getMeterToWorldUnitScale();
    constexpr float kMaxHalfFloat = 65504.0f;
    volumeArgs.heightFogLowerFalloff = glm::packHalf1x16(std::min(
      heightFogLowerFalloffMeters() * RtxOptions::getMeterToWorldUnitScale(), kMaxHalfFloat));
    volumeArgs.densityTimeMS = static_cast<float>(RtxAnimationTime::milliseconds());
    volumeArgs.groundMistExtinction = hasLitFog(volumeArgs) ? groundMistExtinctionPerMeter() / RtxOptions::getMeterToWorldUnitScale() : 0.0f;
    volumeArgs.groundMistBaseHeight = groundMistBaseHeightMeters() * RtxOptions::getMeterToWorldUnitScale();
    volumeArgs.groundMistFalloff = groundMistFalloffMeters() * RtxOptions::getMeterToWorldUnitScale();
    volumeArgs.groundMistRegionSize = groundMistRegionSizeMeters() * RtxOptions::getMeterToWorldUnitScale();


    return volumeArgs;
  }

  void RtxGlobalVolumetrics::dispatchCloudLighting(RtxContext* ctx, const CloudArgs& clouds) {
    const bool lowClouds = clouds.extinction > 0 && clouds.thickness > 0;
    const bool highClouds = clouds.highExtinction > 0 && clouds.highThickness > 0 && clouds.highCoverage > 0;
    if (!clouds.enable || (!lowClouds && !highClouds)) {
      m_cloudShadow.reset();
      m_cloudLocalLight.reset();
      m_cloudNeuralLight.reset();
      m_cloudLightingArgsValid = false;
      return;
    }

    // Cloud optical depth is deterministic for unchanged lighting inputs and
    // generated density textures. World time advances on simulation ticks,
    // not render frames, so consecutive frames often share identical inputs.
    // Exclude wind reprojection and view integration parameters from the lighting key.
    CloudArgs lightingKey = clouds;
    lightingKey.previousWindDelta = Vector3(0.f);
    lightingKey.previousHighWindDelta = Vector3(0.f);
    lightingKey.viewAngularFootprint = 0.f;
    lightingKey.steps = 0;
    lightingKey.highSteps = 0;
    lightingKey.referenceViewScattering = 0;
    // A byte-exact comparison is conservative for the remaining inputs: any
    // changed density, light direction, or cache extent still triggers a rebuild.
    const bool needsCloudShadow = clouds.shadowBeams[0].w >= 0 || clouds.shadowBeams[1].w >= 0;
    const bool cacheResourcesReady = m_cloudLocalLight.isValid() && m_cloudNeuralLight.isValid()
      && (!needsCloudShadow || m_cloudShadow.isValid());
    if (m_cloudLightingArgsValid && cacheResourcesReady
      && std::memcmp(&lightingKey, &m_previousCloudLightingArgs, sizeof(CloudArgs)) == 0) {
      return;
    }
    Rc<DxvkContext> resourceContext = ctx;
    ctx->bindCommonRayTracingResources();
    ctx->bindResourceView(BINDING_CLOUD_LOCAL_LIGHT_INPUT, nullptr, nullptr);
    ctx->bindResourceView(BINDING_CLOUD_NEURAL_LIGHT_INPUT, nullptr, nullptr);
    ctx->bindResourceView(BINDING_CLOUD_SHADOW_SAMPLER, nullptr, nullptr);
    if (needsCloudShadow) {
      ScopedGpuProfileZone(ctx, "Cloud Shadow Map");
      constexpr VkExtent3D extent { CLOUD_SHADOW_RESOLUTION, CLOUD_SHADOW_RESOLUTION, 1 };
      if (!m_cloudShadow.isValid()) {
        m_cloudShadow.create(ctx, "Celestial cloud transmission", extent.width, VK_FORMAT_R16G16B16A16_SFLOAT, 2);
      }
      ctx->bindResourceView(CLOUD_LIGHTING_BINDING_OUTPUT, m_cloudShadow.baseLevel, nullptr);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GenerateCloudShadowShader::getShader());
      ctx->dispatch(extent.width / 8, extent.height / 8, 2);
      m_cloudShadow.filter(ctx);
    } else {
      m_cloudShadow.reset();
    }
    {
      ScopedGpuProfileZone(ctx, "Cloud Local Lighting");
      constexpr VkExtent3D localExtent { CLOUD_LOCAL_LIGHT_RESOLUTION, CLOUD_LOCAL_LIGHT_PACKED_HEIGHT,
        CLOUD_LOCAL_LIGHT_RESOLUTION };
      if (!m_cloudLocalLight.isValid()) {
        m_cloudLocalLight = Resources::createImageResource(resourceContext, "cloud vertical optical depth", localExtent,
          VK_FORMAT_R16G16_SFLOAT, 1, VK_IMAGE_TYPE_3D, VK_IMAGE_VIEW_TYPE_3D);
      }
      ctx->bindResourceView(CLOUD_LIGHTING_BINDING_OUTPUT, m_cloudLocalLight.view, nullptr);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GenerateCloudLocalLightShader::getShader());
      ctx->dispatch(localExtent.width / 8, localExtent.depth / 8, highClouds ? 2 : 1);
    }
    ctx->bindResourceView(BINDING_CLOUD_LOCAL_LIGHT_INPUT, m_cloudLocalLight.view, nullptr);
    {
      constexpr VkExtent3D extent { CLOUD_NEURAL_ATLAS_WIDTH, CLOUD_NEURAL_TOTAL_BANDS * CLOUD_NEURAL_COLUMN_HEIGHT, CLOUD_NEURAL_ATLAS_DEPTH };
      if (!m_cloudNeuralLight.isValid()) {
        m_cloudNeuralLight = Resources::createImageResource(resourceContext, "cloud neural scattering", extent,
          VK_FORMAT_R16G16B16A16_SFLOAT, 1, VK_IMAGE_TYPE_3D, VK_IMAGE_VIEW_TYPE_3D);
      }
      ctx->bindResourceView(CLOUD_NEURAL_OUTPUT_BINDING, m_cloudNeuralLight.view, nullptr);
      ctx->bindResourceBuffer(CLOUD_NEURAL_WEIGHTS_BINDING, DxvkBufferSlice(m_cloudNeuralModel.weights(*ctx)));
      ScopedGpuProfileZone(ctx, "Cloud Neural Tensor");
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GenerateCloudNeuralLightShader::getShader());
      static_assert(CLOUD_NEURAL_PLANE_CELLS % CLOUD_NEURAL_BEAM_BATCH == 0);
      static_assert(CLOUD_NEURAL_PLANE_CELLS % CLOUD_NEURAL_SKY_BATCH == 0);
      ctx->dispatch(CLOUD_NEURAL_SKY_CHANNEL * CLOUD_NEURAL_BEAM_GROUPS + CLOUD_NEURAL_SKY_GROUPS,
        CLOUD_NEURAL_COLUMN_HEIGHT, 1);
    }
    m_previousCloudLightingArgs = lightingKey;
    m_cloudLightingArgsValid = true;
  }

  void RtxGlobalVolumetrics::dispatchAirShadows(RtxContext* ctx, const AirArgs& air) {
    if (!air.enable) {
      m_airShadowDepth.reset();
      return;
    }
    ScopedGpuProfileZone(ctx, "Air shadow depth");
    constexpr VkExtent3D extent { AIR_SHADOW_RESOLUTION, AIR_SHADOW_RESOLUTION + AIR_SHADOW_BOUND_ROWS, 1 };
    if (!m_airShadowDepth.isValid()) {
      Rc<DxvkContext> resourceContext = ctx;
      m_airShadowDepth = Resources::createImageResource(resourceContext, "Air shadow depth", extent,
        VK_FORMAT_R32G32_SFLOAT, 2, VK_IMAGE_TYPE_2D, VK_IMAGE_VIEW_TYPE_2D_ARRAY);
    }
    ctx->bindCommonRayTracingResources();
    ctx->bindResourceView(AIR_SHADOW_BUILD_BINDING, m_airShadowDepth.view, nullptr);
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, AirShadowShader::getShader());
    ctx->dispatch(AIR_SHADOW_TILE_COUNT, AIR_SHADOW_TILE_COUNT, 2);
  }

  void RtxGlobalVolumetrics::dispatchCloudSky(RtxContext* ctx, const VolumeArgs& volume) {
    dispatchAirShadows(ctx, volume.air);
    const auto& clouds = volume.clouds;
    dispatchCloudLighting(ctx, clouds);
    if (!clouds.enable && !volume.air.enable) {
      m_cloudAmbient.reset();
      m_cloudSky.reset();
      return;
    }
    const auto clampSampler = ctx->getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    const auto wrapSampler = ctx->getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST,
      VK_SAMPLER_ADDRESS_MODE_REPEAT, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    {
      ScopedGpuProfileZone(ctx, "Cloud Ambient Integration");
      if (!m_cloudAmbient.isValid()) {
        Rc<DxvkContext> resourceContext = ctx;
        m_cloudAmbient = Resources::createImageResource(resourceContext, "cloud and exterior ambient radiance", { 2, 1, 1 },
          VK_FORMAT_R32G32B32A32_SFLOAT, 1, VK_IMAGE_TYPE_2D, VK_IMAGE_VIEW_TYPE_2D);
      }
      ctx->bindCommonRayTracingResources();
      ctx->bindResourceView(BINDING_CLOUD_AMBIENT_INPUT, nullptr, nullptr);
      ctx->bindResourceView(CLOUD_AMBIENT_BINDING_PROBE, ctx->getResourceManager().getSkyProbe(ctx).view, nullptr);
      ctx->bindResourceSampler(CLOUD_AMBIENT_BINDING_PROBE, clampSampler);
      ctx->bindResourceSampler(CLOUD_AMBIENT_BINDING_SAMPLER, wrapSampler);
      ctx->bindResourceView(CLOUD_AMBIENT_BINDING_OUTPUT, m_cloudAmbient.view, nullptr);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GenerateCloudAmbientShader::getShader());
      ctx->dispatch(uint32_t(clouds.enable != 0) + uint32_t(volume.air.enable != 0), 1, 1);
      ctx->bindResourceView(BINDING_CLOUD_AMBIENT_INPUT, m_cloudAmbient.view, nullptr);
    }
    ScopedGpuProfileZone(ctx, "Cloud Sky Generation");
    constexpr VkExtent3D extent { CLOUD_SKY_RESOLUTION * 2, CLOUD_SKY_RESOLUTION, 1 };
    if (!m_cloudSky.isValid()) {
      Rc<DxvkContext> resourceContext = ctx;
      m_cloudSky = Resources::createImageResource(resourceContext, "cloud sky radiance and transmittance", extent,
        VK_FORMAT_R16G16B16A16_SFLOAT, CLOUD_SKY_LAYER_COUNT, VK_IMAGE_TYPE_2D, VK_IMAGE_VIEW_TYPE_2D_ARRAY);
    }
    ctx->bindCommonRayTracingResources();
    ctx->bindResourceView(CLOUD_SKY_BINDING_OUTPUT, m_cloudSky.view, nullptr);
    ctx->bindResourceView(CLOUD_SKY_BINDING_PROBE, ctx->getResourceManager().getSkyProbe(ctx).view, nullptr);
    ctx->bindResourceSampler(CLOUD_SKY_BINDING_PROBE, clampSampler);
    ctx->bindResourceSampler(CLOUD_SKY_BINDING_AIR_SAMPLER, wrapSampler);
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, GenerateCloudSkyShader::getShader());
    ctx->dispatch((extent.width + 7) / 8, (extent.height + 7) / 8, 1);
  }

  void RtxGlobalVolumetrics::dispatchVolumeSkySamples(RtxContext* ctx, bool needsMoments) {
    ScopedGpuProfileZone(ctx, "Sky Importance Sampling");
    if (!m_volumeSkyCdf.isValid()) {
      Rc<DxvkContext> resourceContext = ctx;
      m_volumeSkyCdf = Resources::createImageResource(resourceContext, "Volume sky luminance CDF",
        { CLOUD_SKY_RESOLUTION * 2, CLOUD_SKY_RESOLUTION, 1 }, VK_FORMAT_R32_SFLOAT,
        1, VK_IMAGE_TYPE_2D, VK_IMAGE_VIEW_TYPE_2D);
      m_volumeSkySamples = Resources::createImageResource(resourceContext, "Weighted volume sky samples",
        { VOLUME_SKY_SAMPLE_COUNT, VOLUME_SKY_MOMENTS_ROW + 1, 1 }, VK_FORMAT_R32G32B32A32_SFLOAT,
        1, VK_IMAGE_TYPE_2D, VK_IMAGE_VIEW_TYPE_2D);
    }
    auto& resources = ctx->getResourceManager();
    const auto linearSampler = resources.getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST,
      VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    const auto wrapSampler = resources.getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST,
      VK_SAMPLER_ADDRESS_MODE_REPEAT, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    ctx->bindCommonRayTracingResources();
    ctx->bindResourceView(VOLUME_SKY_PROBE_BINDING, resources.getSkyProbe(ctx).view, nullptr);
    ctx->bindResourceSampler(VOLUME_SKY_PROBE_BINDING, linearSampler);
    ctx->bindResourceSampler(VOLUME_SKY_PROBE_SAMPLER_BINDING, wrapSampler);
    ctx->bindResourceView(VOLUME_SKY_CDF_BINDING, m_volumeSkyCdf.view, nullptr);
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeSkyCdfShader::getShader());
    ctx->dispatch(CLOUD_SKY_RESOLUTION, 1, 1);

    ctx->bindResourceView(VOLUME_SKY_SAMPLES_BINDING, m_volumeSkySamples.view, nullptr);
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeSkySamplesShader::getShader());
    ctx->dispatch(VOLUME_SKY_SAMPLE_COUNT / VOLUME_SKY_GROUP_SIZE, 1, 1);

    if (needsMoments) {
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeSkyMomentsShader::getShader());
      ctx->dispatch(1, 1, 1);
    }
  }

  void RtxGlobalVolumetrics::releaseVolumeNrc() {
    if (m_volumeNrcParameters == nullptr) {
      return;
    }
    m_volumeNrcSkyStats = nullptr;
    m_volumeNrcFeatures = nullptr;
    m_volumeNrcParameters = nullptr;
    m_volumeNrcGradients = nullptr;
    m_volumeNrcObservations = nullptr;
    m_volumeNrcWeights = nullptr;
    m_volumeNrcEncoding.reset();
    m_filteredRadiance.reset();
  }

  void RtxGlobalVolumetrics::dispatch(RtxContext* ctx, const VolumeArgs& volume) {
    const bool needsNrc = usesVolumeNrc(volume);
    dispatchVolumeSkySamples(ctx, needsNrc);
    if (!needsNrc) {
      releaseVolumeNrc();
      return;
    }
    allocateVolumeNrcImages(ctx);
    const bool initialize = m_volumeNrcParameters == nullptr;
    if (initialize) {
      const auto createBuffer = [&](VkDeviceSize size, const char* name) {
        DxvkBufferCreateInfo info;
        info.size = size;
        info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        info.stages = VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT;
        info.access = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_TRANSFER_WRITE_BIT;
        return m_device->createBuffer(info, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
          DxvkMemoryStats::Category::RTXBuffer, name);
      };
      m_volumeNrcSkyStats = createBuffer(VOLUME_NRC_FEATURE_COUNT * VOLUME_NRC_SKY_STATS_WORDS * sizeof(uint32_t),
        "Volume NRC sky visibility means");
      m_volumeNrcFeatures = createBuffer(VOLUME_NRC_FEATURE_COUNT * VOLUME_NRC_FEATURE_WORDS * sizeof(uint32_t),
        "Volume NRC multiscale features");
      m_volumeNrcParameters = createBuffer(VOLUME_NRC_PARAMETER_COUNT * 4 * sizeof(float), "Volume NRC optimizer state");
      m_volumeNrcGradients = createBuffer(VOLUME_NRC_GRADIENT_COUNT * sizeof(int32_t), "Volume NRC batch gradients");
      m_volumeNrcObservations = createBuffer(VOLUME_NRC_FEATURE_COUNT * VOLUME_NRC_OBSERVATION_WORDS * sizeof(uint32_t),
        "Volume NRC path observations");
      m_volumeNrcWeights = createBuffer(VOLUME_NRC_TENSOR_BYTES, "Volume NRC shared inference weights");
    }
    if (initialize || m_volumeNrcReset) {
      for (const auto& buffer : { m_volumeNrcSkyStats, m_volumeNrcFeatures, m_volumeNrcParameters, m_volumeNrcWeights }) {
        ctx->clearBuffer(buffer, 0, buffer->info().size, 0);
      }
      m_volumeNrcReset = false;
    }

    ctx->bindResourceBuffer(VOLUME_NRC_FEATURES_BINDING, DxvkBufferSlice(m_volumeNrcFeatures));
    {
      ScopedGpuProfileZone(ctx, "Volume NRC Publish Encoding");
      ctx->bindResourceView(VOLUME_NRC_ENCODING_BINDING, m_volumeNrcEncoding.view, nullptr);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcEncodeShader::getShader());
      ctx->dispatch(VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS / 8, VOLUME_NRC_BRICKS_Y / 4, VOLUME_NRC_BRICKS_Z / 2);
    }
    {
      ScopedGpuProfileZone(ctx, "Volume NRC Batch Inference");
      bindVolumeNrcQuery(ctx, VOLUME_NRC_WEIGHTS_BINDING, VOLUME_NRC_ENCODING_BINDING);
      ctx->bindResourceView(VOLUME_NRC_RADIANCE_BINDING, m_filteredRadiance.view, nullptr);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcPredictShader::getShader());
      ctx->dispatch(VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS * VOLUME_NRC_SAMPLES_PER_AXIS / 8,
        VOLUME_NRC_BRICKS_Y * VOLUME_NRC_SAMPLES_PER_AXIS / 4, VOLUME_NRC_BRICKS_Z * VOLUME_NRC_SAMPLES_PER_AXIS / 2);
    }
  }

  void RtxGlobalVolumetrics::traceVolumeNrcTargets(RtxContext* ctx, const DxvkBufferSlice& parameters,
    const DxvkBufferSlice& counters, const DxvkBufferSlice& radiance) {
    ScopedGpuProfileZone(ctx, "Volume NRC Trace Targets");
    ctx->bindCommonRayTracingResources();
    ctx->bindResourceBuffer(VOLUME_NRC_OBSERVATIONS_BINDING, DxvkBufferSlice(m_volumeNrcObservations));
    ctx->bindResourceView(VOLUME_NRC_SKY_SAMPLES_BINDING, m_volumeSkySamples.view, nullptr);
    {
      ScopedGpuProfileZone(ctx, "Volume NRC Root Direct Lighting");
      ctx->bindResourceBuffer(VOLUME_NRC_SKY_STATS_BINDING, DxvkBufferSlice(m_volumeNrcSkyStats));
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcRootShader::getShader());
      ctx->dispatch(VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS / 8, VOLUME_NRC_BRICKS_Y / 4, VOLUME_NRC_BRICKS_Z / 2);
    }
    {
      ScopedGpuProfileZone(ctx, "Volume NRC Trace Continuation");
      ctx->bindResourceBuffer(VOLUME_NRC_SURFACE_PARAMS_BINDING, parameters);
      ctx->bindResourceBuffer(VOLUME_NRC_SURFACE_COUNTER_BINDING, counters);
      ctx->bindResourceBuffer(VOLUME_NRC_SURFACE_RADIANCE_BINDING, radiance);
      bindVolumeNrcQuery(ctx, VOLUME_NRC_WEIGHTS_BINDING, VOLUME_NRC_ENCODING_BINDING);
      ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcTraceShader::getShader());
      ctx->dispatch(VOLUME_NRC_FEATURE_COUNT / 64, 1, 1);
    }
  }

  void RtxGlobalVolumetrics::updateVolumeNrc(RtxContext* ctx, const DxvkBufferSlice& radiance) {
    ScopedGpuProfileZone(ctx, "Volume NRC Train");
    ctx->clearBuffer(m_volumeNrcGradients, 0, m_volumeNrcGradients->info().size, 0);
    ctx->bindResourceBuffer(VOLUME_NRC_OBSERVATIONS_BINDING, DxvkBufferSlice(m_volumeNrcObservations));
    ctx->bindResourceBuffer(VOLUME_NRC_SURFACE_RADIANCE_BINDING, radiance);
    ctx->bindResourceBuffer(VOLUME_NRC_FEATURES_BINDING, DxvkBufferSlice(m_volumeNrcFeatures));
    ctx->bindResourceBuffer(VOLUME_NRC_PARAMETERS_BINDING, DxvkBufferSlice(m_volumeNrcParameters));
    ctx->bindResourceBuffer(VOLUME_NRC_GRADIENTS_BINDING, DxvkBufferSlice(m_volumeNrcGradients));
    ctx->bindResourceBuffer(VOLUME_NRC_WEIGHTS_BINDING, DxvkBufferSlice(m_volumeNrcWeights));
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcTrainShader::getShader());
    ctx->dispatch(VOLUME_NRC_FEATURE_COUNT / 64, 1, 1);
    ctx->bindShader(VK_SHADER_STAGE_COMPUTE_BIT, VolumeNrcApplyShader::getShader());
    ctx->dispatch(VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS / 8, VOLUME_NRC_BRICKS_Y / 4, VOLUME_NRC_BRICKS_Z / 2);
  }

  void RtxGlobalVolumetrics::bindVolumeNrcQuery(RtxContext* ctx, uint32_t weightsBinding, uint32_t encodingBinding) const {
    const auto sampler = ctx->getResourceManager().getSampler(VK_FILTER_LINEAR, VK_SAMPLER_MIPMAP_MODE_NEAREST,
      VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    ctx->bindResourceBuffer(weightsBinding, DxvkBufferSlice(m_volumeNrcWeights));
    ctx->bindResourceView(encodingBinding, m_volumeNrcEncoding.view, nullptr);
    ctx->bindResourceSampler(encodingBinding, sampler);
  }

  void RtxGlobalVolumetrics::allocateVolumeNrcImages(RtxContext* ctx) {
    Rc<DxvkContext> resourceContext = ctx;

    constexpr VkExtent3D radianceExtent {
      VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS * VOLUME_NRC_SAMPLES_PER_AXIS,
      VOLUME_NRC_BRICKS_Y * VOLUME_NRC_SAMPLES_PER_AXIS,
      3 * VOLUME_NRC_BRICKS_Z * VOLUME_NRC_SAMPLES_PER_AXIS
    };
    if (!m_filteredRadiance.isValid()) {
      m_volumeNrcEncoding = Resources::createImageResource(resourceContext, "Volume NRC latent features",
        { VOLUME_NRC_BRICKS_X * VOLUME_NRC_LEVELS, VOLUME_NRC_BRICKS_Y, VOLUME_NRC_BRICKS_Z },
        VK_FORMAT_R16G16_SFLOAT, 1, VK_IMAGE_TYPE_3D, VK_IMAGE_VIEW_TYPE_3D);
      m_filteredRadiance = Resources::createImageResource(resourceContext, "Volume NRC RGB radiance moments", radianceExtent,
        VK_FORMAT_R16G16B16A16_SFLOAT, 1, VK_IMAGE_TYPE_3D, VK_IMAGE_VIEW_TYPE_3D);
    }
  }

  bool RtxGlobalVolumetrics::isEnabled() const {
    return true;
  }
}

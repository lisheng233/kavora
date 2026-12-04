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
#pragma once

#include <chrono>

#include "rtx_types.h"
#include "rtx/pass/volume_args.h"
#include "rtx/utility/shader_types.h"
#include "rtx_resources.h"
#include "rtx_mipmap.h"
#include "rtx_frame_resources.h"
#include "rtx_camera_manager.h"
#include "clouds/rtx_cloud_neural_model.h"

namespace dxvk {

  struct CloudOptions {
    RTX_OPTION_FLAG("rtx.clouds", bool, referenceViewScattering, false, RtxOptionFlags::NoSave,
      "Evaluates full camera cloud scattering for comparison while retaining Ray Reconstruction.");
    RTX_OPTION_FLAG("rtx.clouds", bool, sceneEnabled, false, RtxOptionFlags::NoSave,
      "Whether the host world's current sky and cloud style allow volumetric clouds.");
    RTX_OPTION_FLAG("rtx.clouds", float, worldTimeSeconds, 0.0f, RtxOptionFlags::NoSave,
      "Synchronized world time used to advect the cloud density field.");
    RTX_OPTION_FLAG("rtx.clouds", float, worldBaseHeightMeters, 192.0f, RtxOptionFlags::NoSave,
      "World cloud-layer base height supplied by the host.");
    RTX_OPTION_FLAG("rtx.clouds", float, weather, 0.0f, RtxOptionFlags::NoSave,
      "World rain strength supplied by the host.");
    RTX_OPTION_ARGS("rtx.clouds", float, coverage, 0.5f, "Coverage of fair-weather cumulus formations. Wetness increases coverage.",
      args.minValue = 0.0f, args.maxValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, windSpeed, 1.0f, "Multiplier on world-synchronized cloud advection.",
      args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, multipleScattering, 1.0f, "Fraction of the predicted higher-order cloud scattering to retain.",
      args.minValue = 0.0f, args.maxValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, groundAlbedo, 0.18f,
      "Mean Lambertian terrain reflectance used by the local cloud illumination approximation. Surface path tracing still uses each material's actual albedo.",
      args.minValue = 0.0f, args.maxValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, altitudeOffsetMeters, 1052.0f, "Cumulus condensation height relative to the host cloud height.",
      args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, thicknessMeters, 2000.0f, "Maximum cumulus thickness. Local weather determines the height of each formation.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, shapeScaleMeters, 1000.0f, "Metres per unit of the Revelation density field.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, extinctionPerMeter, 0.06f, "Cloud extinction at unit density, per meter.",
      args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, maxDistanceMeters, 24000.0f, "Cloud visibility distance, including the fade to the background sky.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, highAltitudeMeters, 7744.0f, "High-cloud base height. Kept at least 1000 meters above the cumulus top.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, highThicknessMeters, 1000.0f, "Thickness of the high-cloud layer.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, highExtinctionPerMeter, 0.02f, "High-cloud extinction at unit density, per meter.",
      args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, highCoverage, 0.5f, "Coverage of cirrus, cirrostratus and cirrocumulus. Zero disables this layer.",
      args.minValue = 0.0f, args.maxValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", float, highMaxDistanceMeters, 24000.0f, "High-cloud visibility distance, including its fade to the background sky.",
      args.minValue = 1.0f);
    RTX_OPTION_ARGS("rtx.clouds", uint32_t, steps, 64u, "Maximum view integration cells per cumulus interval. The view angle sets the actual budget.",
      args.minValue = 8u, args.maxValue = 512u);
    RTX_OPTION_ARGS("rtx.clouds", uint32_t, highSteps, 20u, "Maximum view integration cells per high-cloud interval. The view angle and projected texture footprint set the actual budget.",
      args.minValue = 1u, args.maxValue = 160u);
    RTX_OPTION_ARGS("rtx.clouds", uint32_t, lightSteps, 16u, "Cloud lighting quality. Controls vertical diffuse samples and up to six direct low-cloud samples.",
      args.minValue = 1u, args.maxValue = 16u);
  };

  class RtxGlobalVolumetrics : public CommonDeviceObject, public RtxPass {

  public:


    // We'll be taking the log of transmittance, and so must protect against log(1) == 0, since this will be used in a division.  
    // Care must also be taken to not end up with a number that will break FP16 assumptions internal to volumetrics system. 
    // This number was found empirically.
    static constexpr float MaxTransmittanceValue = 1.f - 1.f / 255.f;

    // Minimum transmittance value to avoid log(0)
    static constexpr float MinTransmittanceValue = 1.f / 255.f;

    enum PresetType : uint32_t {
      Default,
      HeavyFog,
      LightFog,
      Mist,
      Haze,
      Dust,
      Smoke,
      PresetCount
    };

    struct Preset {
      Vector3 transmittanceColor;
      float transmittanceMeasurementDistance;
      Vector3 singleScatteringAlbedo;
      float anisotropy;

      // Constructor for easier initialization
      Preset(Vector3 transmittanceColor, float transmittanceDistance,
        Vector3 scatteringAlbedo, float aniso)
        : transmittanceColor(transmittanceColor),
        transmittanceMeasurementDistance(transmittanceDistance),
        singleScatteringAlbedo(scatteringAlbedo),
        anisotropy(aniso) { }
    };


    RTX_OPTION_ARGS("rtx.volumetrics", uint32_t, fogIntegrationMode, 0,
      "Primary fog and clear air sampling: 0 uses two-pixel columns, 1 uses the configured column width. Both resolve at scene depth.",
      args.minValue = 0u, args.maxValue = 1u);
    RTX_OPTION_ARGS("rtx.volumetrics", uint32_t, fogIntegrationPixelStride, 8,
      "Pixel width of a configurable fog and clear air column. Smaller spacing preserves narrower light beams at additional cost.",
      args.minValue = 2u, args.maxValue = 32u);
    RTX_OPTION_ARGS("rtx.volumetrics", uint32_t, fogLighting, kFogLightingRayTraced,
      "Volumetric lighting: 0 uses full scene lighting, 1 uses it for the primary view, 2 uses distance haze.",
      args.minValue = kFogLightingRayTraced, args.maxValue = kFogLightingDistance);

    RTX_OPTION_FLAG("rtx.volumetrics", bool, historyInputsChanging, false, RtxOptionFlags::NoSave,
      "Whether dynamic illumination warrants a shorter online radiance training window.");
    RTX_OPTION_ARGS("rtx.volumetrics", bool, enable, true,
               "Evaluate the participating medium along view and light paths.",
               args.flags = RtxOptionFlags::UserSetting);
    RTX_OPTION_ARGS("rtx.volumetrics", Vector3, transmittanceColor, Vector3(0.999f, 0.999f, 0.999f),
               "The color to use for calculating transmittance measured at a specific distance.\n"
               "Note that this color is assumed to be in sRGB space and gamma encoded as it will be converted to linear for use in volumetrics.",
               args.minValue = Vector3(0.0f, 0.0f, 0.0f), args.maxValue = Vector3(1.0f, 1.0f, 1.0f));
    RTX_OPTION_ARGS("rtx.volumetrics", float, transmittanceMeasurementDistanceMeters, 200.0f, "The distance the specified transmittance color was measured at. Lower distances indicate a denser medium.  The unit of measurement is meters, respects scene scale.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", Vector3, singleScatteringAlbedo, Vector3(0.999f, 0.999f, 0.999f),
               "The single scattering albedo (otherwise known as the particle albedo) representing the ratio of scattering to absorption.\n"
               "While color-like in many ways this value is assumed to be more of a mathematical albedo (unlike material albedo which is treated more as a color), and is therefore treated as linearly encoded data (not gamma).",
               args.minValue = Vector3(0.0f, 0.0f, 0.0f), args.maxValue = Vector3(1.0f, 1.0f, 1.0f));
    RTX_OPTION_ARGS("rtx.volumetrics", Vector3, fogAmbientRadiance, Vector3(),
               "Scene-linear ambient light scattered by the fog.",
               args.minValue = Vector3());
    RTX_OPTION_ARGS("rtx.volumetrics", float, anisotropy, 0.0f, "The anisotropy of the scattering phase function (-1 being backscattering, 0 being isotropic, 1 being forward scattering).",
                    args.minValue = -1.0f, args.maxValue = 1.0f);
    RTX_OPTION("rtx.volumetrics", bool, enableHeterogeneousFog, false, "Enables a noise-driven heterogeneous fog approximation.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldSubStepSizeMeters, 10.0f, "Maximum substep size in world space for sampling the heterogeneous fog noise volume. Units are meters, respects scene scale.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldTimeScale, 0.5f,
               "A scale factor to apply to the time parameter of the noise field to use for heterogenous fog.\n"
               "Higher values cause the field to modulate faster, whereas lower values cause the field to modulate slower. Setting this scale to 0 will stop temporal noise modulation entierly.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldDensityScale, 1.0f, "A scale factor to apply to the noise field when mapping noise values to heterogeneous fog volume density. Higher values will make the fog more dense on average, whereas lower values will make the fog thinner on average.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldDensityExponent, 2.0f, "A exponent factor to apply to the noise field when mapping noise values to heterogeneous fog volume density. A value of 1 will result in a linear mapping whereas higher exponents will make the noise field more contrastey by reducing the influence of lower noise values.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", uint32_t, noiseFieldOctaves, 2.0f,
               "Controls spatial detail in the heterogeneous fog density field.\n"
               "Values must be in the range [1, 8]. Higher values will become significantly costly and have diminishing returns in terms of visual fidelity.",
               args.minValue = static_cast<uint32_t>(1), args.maxValue = static_cast<uint32_t>(8));
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldInitialFrequencyPerMeter, 8.0f, "Visual Parameter: The initial frequency at which to sample the heterogeneous fog noise volume in terms of noise coordinate units per meter, respecting scene scale.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldLacunarity, 2.0f, "Visual Parameter: A scale factor in the range (0, infinity) to apply to the noise frequency with each noise octave. Values above 1 increase the frequency with each octave and thus \"narrow\" the noise faster, whereas values below 1 reduce the frequency each octave.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, noiseFieldGain, 0.5f, "Visual Parameter: A scale factor in the range (0, infinity) to apply to the noise amplitude with each noise octave. Larger values typically make the noise field more jagged whereas lower values make the noise field smoother.",
                    args.minValue = 0.0f);
    RTX_OPTION("rtx.volumetrics", bool, enableAtmosphere, false,
               "Enables a finite atmosphere in the volumetrics system.\n"
               "When false, the volumetric volume is assumed to reach to infinity in every direction, when true the volumetric volume will be limited to that a finite atmosphere controlled by parameters describing atmosphere height and its curvature via a planetary radius.\n"
               "This option should generally be enabled if volumetrics are used in outdoor settings as without a finite atmosphere infinite light sources such as the skybox and distant lights will not function properly.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, atmospherePlanetRadiusMeters, 10000.f, "Radius of the planet in meters, respects scene scale.",
                    args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, atmosphereHeightMeters, 30.0f, "Height of the atmosphere in meters, respects scene scale.",
                    args.minValue = 0.0f);
    RTX_OPTION("rtx.volumetrics", float, heightFogBaseHeightMeters, 64.0f,
               "Peak density height in meters along the scene up direction.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, heightFogFalloffMeters, 0.0f,
               "Fog density e-folding distance above its peak, in meters. Zero keeps density constant above the peak.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, heightFogLowerFalloffMeters, 0.0f,
               "Fog density e-folding distance below its peak, in meters. Zero keeps density constant below the peak.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, groundMistExtinctionPerMeter, 0.0f,
               "Additional ground-mist extinction per meter at unit density. Conf-layer strength blends optical density linearly.",
               args.minValue = 0.0f);
    RTX_OPTION("rtx.volumetrics", float, groundMistBaseHeightMeters, 64.0f,
               "World height below which ground mist reaches its full height density.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, groundMistFalloffMeters, 12.0f,
               "Ground-mist density e-folding height above its base, in meters.",
               args.minValue = 0.1f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, groundMistRegionSizeMeters, 128.0f,
               "Horizontal scale of world-space ground-mist patches, in meters.",
               args.minValue = 1.0f);
    RTX_OPTION("rtx.volumetrics", bool, atmosphereInverted, false,
               "A flag to invert the rendering of the volumetric atmosphere if rtx.volumetrics.enableAtmosphere is enabled.\n"
               "Some games render the world upside down and that cannot be detected automatically, this setting can be used to correct that inversion for the volumetric atmosphere.");
    RTX_OPTION_FLAG("rtx.volumetrics", bool, debugDisableRadianceScaling, false, RtxOptionFlags::NoSave,
               "Disables the volumetric radiance scaling feature, this effectively sets the per light radiance scaling to 1.f.  Useful when debugging issues when this feature is suspected.\n"
               "Do not ship your mod with this in the rtx.conf.");

    // Note: Options for remapping legacy D3D9 fixed function fog parameters to volumetric lighting parameters and overwriting the global volumetric parameters when fixed function fog is enabled.
    // Useful for cases where dynamic fog parameters are used throughout a game (or very per-level) that cannot be captrued merely in a global set of volumetric parameters. To see remapped results
    // volumetric lighting in general must be enabled otherwise these settings will have no effect.
    RTX_OPTION("rtx.volumetrics", bool, enableFogRemap, false,
               "A flag to enable or disable fixed function fog remapping. Only takes effect when volumetrics are enabled.\n"
               "Typically many old games used fixed function fog for various effects and while sometimes this fog can be replaced with proper volumetrics globally, other times require some amount of dynamic behavior controlled by the game.\n"
               "When enabled this option allows for remapping of fixed function fog parameters from the game to volumetric parameters to accomodate this dynamic need.");
    RTX_OPTION("rtx.volumetrics", bool, enableFogColorRemap, false,
               "A flag to enable or disable remapping fixed function fox's color. Only takes effect when fog remapping in general is enabled.\n"
               "Enables or disables remapping functionality relating to the color parameter of fixed function fog with the exception of the multiscattering scale (as this scale can be set to 0 to disable it).\n"
               "This allows dynamic changes to the game's fog color to be reflected somewhat in the volumetrics system. Overrides the specified volumetric transmittance color.");
    RTX_OPTION("rtx.volumetrics", bool, enableFogMaxDistanceRemap, true,
               "A flag to enable or disable remapping fixed function fox's max distance. Only takes effect when fog remapping in general is enabled.\n"
               "Enables or disables remapping functionality relating to the max distance parameter of fixed function fog.\n"
               "This allows dynamic changes to the game's fog max distance to be reflected somewhat in the volumetrics system. Overrides the specified volumetric transmittance measurement distance.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, waterFogDensityThreshold, 0.065f,
               "The fog density threshold for determining when to use physical volumetrics vs fixed function fog.\n"
               "Values below this threshold will use physical volumetrics, while values above will fall back to fixed function fog.\n"
               "This threshold was created specifically for Portal RTX's underwater fixed function fog.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, fogRemapMaxDistanceMinMeters, 1.0f,
               "A value controlling the \"max distance\" fixed function fog parameter's minimum remapping bound.\n"
               "Note that fog remapping and fog max distance remapping must be enabled for this setting to have any effect.  In meters.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, fogRemapMaxDistanceMaxMeters, 40.0f,
               "A value controlling the \"max distance\" fixed function fog parameter's maximum remapping bound.\n"
               "Note that fog remapping and fog max distance remapping must be enabled for this setting to have any effect.  In meters.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, fogRemapTransmittanceMeasurementDistanceMinMeters, 20.0f,
               "A value representing the transmittance measurement distance's minimum remapping bound.\n"
               "When the fixed function fog's \"max distance\" parameter is at or below its specified minimum the volumetric system's transmittance measurement distance will be set to this value and interpolated upwards.\n"
               "Note that fog remapping and fog max distance remapping must be enabled for this setting to have any effect.  In meters.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, fogRemapTransmittanceMeasurementDistanceMaxMeters, 100.0f,
               "A value representing the transmittance measurement distance's maximum remapping bound.\n"
               "When the fixed function fog's \"max distance\" parameter is at or above its specified maximum the volumetric system's transmittance measurement distance will be set to this value and interpolated upwards.\n"
               "Note that fog remapping and fog max distance remapping must be enabled for this setting to have any effect.  In meters.",
               args.minValue = 0.0f);
    RTX_OPTION_ARGS("rtx.volumetrics", float, fogRemapColorMultiscatteringScale, 0.1f,
               "A value representing the scale of the fixed function fog's color in the multiscattering approximation.\n"
               "This scaling factor is applied to the fixed function fog's color and becomes a multiscattering approximation in the volumetrics system.\n"
               "Sometimes useful but this multiscattering approximation is very basic (just a simple ambient term for now essentially) and may not look very good depending on various conditions.",
               args.minValue = 0.0f);

    enum class RaytraceMode {
      RayQuery = 0,
      RayQueryRayGen,
      TraceRay,
      Count
    };

    RtxGlobalVolumetrics(DxvkDevice* device);
    ~RtxGlobalVolumetrics() = default;

    RTX_OPTION("rtx.volumetrics", bool, waterVolumeEnabled, true,
               "Enable scattering and its associated extinction inside water boundaries.");
    RTX_OPTION("rtx.volumetrics", bool, waterScatteringEnabled, true,
               "Evaluate in-scattered light inside water. Water extinction is independent.");
    RTX_OPTION("rtx.volumetrics", Vector3, waterTransmittanceColor, Vector3(0.6f, 0.9f, 0.89f),
               "Water volume transmittance in sRGB at the specified distance.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, waterTransmittanceMeasurementDistanceMeters, 20.0f,
               "Measurement distance of water volume transmittance.",
               args.minValue = 1.0f);
    RTX_OPTION("rtx.volumetrics", Vector3, waterSingleScatteringAlbedo, Vector3(0.206f, 0.999f, 0.903f),
               "Fraction of water volume extinction that scatters light.");
    RTX_OPTION_ARGS("rtx.volumetrics", float, waterAnisotropy, 0.4f,
               "Henyey-Greenstein asymmetry of water volume scattering.",
               args.minValue = -0.95f, args.maxValue = 0.95f);

    VolumeArgs getVolumeArgs(const CameraManager& cameraManager, const FogState& fogState);
    void invalidateVolumeField() { m_volumeNrcReset = true; }

    void dispatch(class RtxContext* ctx, const VolumeArgs& volume);
    void bindVolumeNrcQuery(class RtxContext* ctx, uint32_t weightsBinding, uint32_t encodingBinding) const;
    void traceVolumeNrcTargets(class RtxContext* ctx, const DxvkBufferSlice& parameters,
      const DxvkBufferSlice& counters, const DxvkBufferSlice& radiance);
    void updateVolumeNrc(class RtxContext* ctx, const DxvkBufferSlice& radiance);
    // Prepares shared cloud lighting and publishes sky radiance, transmittance and opacity moments.
    void dispatchCloudSky(class RtxContext* ctx, const VolumeArgs& volume);
    Rc<DxvkImageView> getCloudLocalLight() const { return m_cloudLocalLight.view; }
    Rc<DxvkImageView> getCloudNeuralLight() const { return m_cloudNeuralLight.view; }
    Rc<DxvkImageView> getCloudAmbient() const { return m_cloudAmbient.view; }
    Rc<DxvkImageView> getCloudSky() const { return m_cloudSky.view; }
    Rc<DxvkImageView> getCloudShadow() const { return m_cloudShadow.view; }
    Rc<DxvkImageView> getAirShadowDepth() const { return m_airShadowDepth.view; }
    Rc<DxvkImageView> getSkyLuminanceCdf() const { return m_volumeSkyCdf.view; }
    Rc<DxvkImageView> getSkySamples() const { return m_volumeSkySamples.view; }
    
    const Resources::Resource& getFilteredRadiance() const { return m_filteredRadiance; }

    void showImguiUserSettings();
    void showImguiSettings();

    void setPreset(const PresetType desiredPreset);


  private:
    void dispatchCloudLighting(class RtxContext* ctx, const CloudArgs& clouds);
    void dispatchAirShadows(class RtxContext* ctx, const AirArgs& air);
    void dispatchVolumeSkySamples(class RtxContext* ctx, bool needsMoments);
    void allocateVolumeNrcImages(class RtxContext* ctx);
    void releaseVolumeNrc();

    Resources::Resource m_cloudLocalLight;
    Resources::Resource m_cloudNeuralLight;
    CloudNeuralModel m_cloudNeuralModel;
    Resources::Resource m_cloudAmbient;
    Resources::Resource m_cloudSky;
    Resources::Resource m_volumeSkyCdf;
    Resources::Resource m_volumeSkySamples;
    LinearMipChain m_cloudShadow;
    Resources::Resource m_airShadowDepth;
    CloudArgs m_previousCloudLightingArgs{};
    bool m_cloudLightingArgsValid = false;
    Vector3 m_previousCloudWindOffset = Vector3(0.f);
    Vector3 m_previousHighCloudWindOffset = Vector3(0.f);
    uint32_t m_previousCloudFrame = 0;
    std::chrono::steady_clock::time_point m_previousCloudTime;
    float m_cloudWetness = 0;
    bool m_cloudHistoryValid = false;

    Rc<DxvkBuffer> m_volumeNrcSkyStats;
    Rc<DxvkBuffer> m_volumeNrcFeatures;
    Rc<DxvkBuffer> m_volumeNrcParameters;
    Rc<DxvkBuffer> m_volumeNrcGradients;
    Rc<DxvkBuffer> m_volumeNrcObservations;
    Rc<DxvkBuffer> m_volumeNrcWeights;
    Resources::Resource m_volumeNrcEncoding;
    Resources::Resource m_filteredRadiance;
    bool m_volumeNrcReset = true;

    virtual bool isEnabled() const override;
  };
}

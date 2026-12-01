// SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
// SPDX-License-Identifier: MIT
#pragma once

#include <array>
#include <cmath>

#include "rtx_options.h"
#include "rtx_resources.h"
#include "rtx/pass/water_sim/water_sim_args.h"
#include "rtx/pass/water_sim/water_surface_args.h"

namespace dxvk {
  class RtxContext;

  // Owns the water simulation resources on the runtime command thread.
  class RtxWaterSimulation {
  public:
    void translateSceneOrigin(const Vector3& offset);
    explicit RtxWaterSimulation(DxvkDevice*) {}

    RTX_OPTION("rtx.waterSim", bool, enable, false, "Simulate water disturbances in a camera-centred clipmap.");
    RTX_OPTION("rtx.waterSim", bool, windEnabled, false, "Enable FFT wind waves on simulated water.");
    RTX_OPTION("rtx.waterSim", bool, ringsEnabled, false, "Enable droplet rings from rain and splash spray.");
    RTX_OPTION("rtx.waterSim", bool, sludgeEnabled, false, "Open and heal holes in marked floating sludge.");
    RTX_OPTION("rtx.waterSim", float, rippleStrength, 1.0f, "Scale the slopes of nearby splash ripples.");
    RTX_OPTION("rtx.waterSim", float, windStrength, 1.0f, "Scale the slopes of FFT wind waves.");
    RTX_OPTION("rtx.waterSim", float, ringStrength, 1.0f, "Scale the slopes of rain and spray rings.");

    void addImpulses(const WaterSimImpulse* impulses, uint32_t count, bool reset);
    void setRain(float amount) { m_shaderArgs.rain = amount; }
    void setSceneTime(int64_t timeUs) { m_sceneTimeUs = timeUs; }
    void prepare(RtxContext* ctx, bool hasWater, bool hasSludge, bool rainGroundRings);
    __forceinline WaterSurfaceArgs shaderArgs(int32_t originX, int32_t originZ) const {
      auto args = m_shaderArgs;
      // Both FFT cascades and the rain tiles repeat at this interval.
      args.tileOrigin = vec2(float(originX % 672), float(originZ % 672));
      args.gustPhase = float(std::remainder(
        double(originX) * double(0.058f) + double(originZ) * double(0.041f) + m_gustAngle, 6.2831853071795864769));
      return args;
    }
    uint32_t effects() const { return m_shaderArgs.effects; }
    const Rc<DxvkImageView>& view() const { return m_state[m_current].view; }
    const Rc<DxvkImageView>& windView() const { return m_wind.view; }
    const Rc<DxvkImageView>& ringView() const { return m_rings.view; }
    const Rc<DxvkImageView>& impactView() const { return m_impacts[m_currentImpact].view; }

  private:
    void resetLocalWaves();
    void prepareRipples(RtxContext* ctx, ivec2 origin, float delta, float strength);
    void prepareWind(RtxContext* ctx, float time, float strength);
    void prepareRings(RtxContext* ctx, float time, float strength);
    void prepareImpacts(RtxContext* ctx, ivec2 origin, float delta, uint32_t effects);

    struct WaveTexture : Resources::Resource {
      Rc<DxvkImageView> baseLevel;
      void create(RtxContext* ctx, const char* name, uint32_t resolution, VkFormat format,
                  uint32_t layers = 1);
      void filter(RtxContext* ctx) const;
    };

    std::array<WaveTexture, 2> m_state;
    std::array<WaveTexture, 2> m_impacts;
    WaveTexture m_wind;
    WaveTexture m_rings;
    std::array<WaterSimImpulse, kWaterSimMaxImpulses> m_impulses{};
    WaterSurfaceArgs m_shaderArgs{};
    Rc<DxvkBuffer> m_impulseBuffer;
    Rc<DxvkBuffer> m_windSeed;
    Rc<DxvkBuffer> m_windScratch;
    int32_t m_originX = 0;
    int32_t m_originZ = 0;
    ivec2 m_impactOrigin{ 0, 0 };
    uint32_t m_count = 0;
    uint32_t m_current = 0;
    uint32_t m_currentImpact = 0;
    uint32_t m_appliedImpactImpulses = 0;
    float m_accumulatedTime = 0.0f;
    float m_activity = 0.0f;
    int64_t m_sceneTimeUs = -1;
    int64_t m_previousSceneTimeUs = -1;
    double m_gustAngle = 0.0;
    bool m_reset = true;
    bool m_resetImpacts = true;
  };
}

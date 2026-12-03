/* SPDX-License-Identifier: MIT */
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <span>

#include "../shaders/rtx/utility/sobol.h"

namespace dxvk {
  inline uint32_t sparseOpticalShift(uint32_t sweep) {
    // Higher sweep bits also vary the leading optical strata at a fixed camera phase.
    return Sobol::secondCoordinateBits(sweep) ^ 0x0d73e62bu;
  }

  struct SparseRankInterval {
    uint32_t start;
    uint32_t sweep;
  };

  class SparseRankSequence {
  public:
    SparseRankInterval next(uint32_t rankCount) {
      const SparseRankInterval interval = { (m_firstRank + m_covered) & 255u, m_sweep };
      m_covered += rankCount;
      if (m_covered >= 256u) {
        // Rotate complete sweeps independently of the frame-indexed Halton and Sobol streams.
        m_covered = 0;
        m_firstRank = firstRank(++m_sweep);
      }
      return interval;
    }

  private:
    static constexpr uint32_t firstRank(uint32_t sweep) {
      // PCG RXS-M-XS permutes sweep indices. Each spatial rank is equally likely at a sweep boundary.
      const uint32_t state = sweep * 747796405u + 2891336453u;
      const uint32_t word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
      return ((word >> 22) ^ word) >> 24;
    }

    uint32_t m_sweep = 0;
    uint32_t m_firstRank = firstRank(0);
    uint32_t m_covered = 0;
  };

  // Only the edge tiles depend on the viewport dimensions. Count their multiplicity once,
  // then take the largest cyclic interval to size the compacted GBuffer exactly.
  inline uint32_t maxBlueNoiseActivePixels(std::span<const uint8_t, 128 * 128> ranks,
                                           uint32_t width, uint32_t height, uint32_t activeRankCount) {
    std::array<uint32_t, 256> counts = {};
    for (uint32_t y = 0; y < 128; ++y) {
      const uint32_t rows = height / 128 + (y < height % 128);
      for (uint32_t x = 0; x < 128; ++x) {
        const uint32_t columns = width / 128 + (x < width % 128);
        counts[ranks[y * 128 + x]] += rows * columns;
      }
    }

    uint32_t active = 0;
    for (uint32_t rank = 0; rank < activeRankCount; ++rank)
      active += counts[rank];

    uint32_t maximum = active;
    for (uint32_t start = 0; start < 255; ++start) {
      active -= counts[start];
      active += counts[(start + activeRankCount) & 255u];
      maximum = std::max(maximum, active);
    }
    return maximum;
  }
}

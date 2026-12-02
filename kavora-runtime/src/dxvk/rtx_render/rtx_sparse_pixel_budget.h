/* SPDX-License-Identifier: MIT */
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <span>

namespace dxvk {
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

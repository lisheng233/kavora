/* SPDX-License-Identifier: MIT */
#include "../../../src/dxvk/shaders/rtx/utility/shader_types.h"
#include "../../../src/dxvk/shaders/rtx/pass/sparse_rendering/sparse_rendering.h"
#include "../../../src/dxvk/rtx_render/rtx_sparse_pixel_budget.h"
#include "../../../src/util/util_blueNoise_128x128x64.h"

#include <cstdio>

int main() {
  const std::span<const uint8_t, 128 * 128> ranks(
    reinterpret_cast<const uint8_t*>(blueNoise_128x128x64[0]), 128 * 128);

  // Count directly on a non-aligned viewport. A fixed 0.003 capacity margin underallocates
  // one 64x64 storage square here, though blue-noise selection is deterministic.
  constexpr uint32_t width = 65, height = 626, count = 25;
  uint32_t largest = 0;
  for (uint32_t start = 0; start < 256; ++start) {
    uint32_t selected = 0;
    for (uint32_t y = 0; y < height; ++y)
      for (uint32_t x = 0; x < width; ++x)
        selected += sparseRankIsActive(ranks[(y % 128) * 128 + x % 128], start, count);
    largest = std::max(largest, selected);
  }
  if (largest != dxvk::maxBlueNoiseActivePixels(ranks, width, height, count) ||
      dxvk::maxBlueNoiseActivePixels(ranks, width, height, 256) != width * height) {
    std::fprintf(stderr, "Active rank capacity disagrees with the rendered viewport\n");
    return 1;
  }

  for (uint32_t rank = 0; rank < 256; ++rank) {
    uint32_t total = 0, visits = 0;
    for (uint32_t frame = 0; frame < 1024; ++frame) {
      // Include fixed and changing budgets and cross the rank wrap repeatedly.
      const uint32_t k = frame < 256 ? 25 : (frame * 31) % 256 + 1;
      visits += sparseRankIsActive(rank, total & 255u, k);
      total += k;
      if (visits < total / 256 || visits > (total + 255) / 256) {
        std::fprintf(stderr, "Unbalanced coverage at frame %u, rank %u\n", frame, rank);
        return 1;
      }
    }
  }
  return 0;
}

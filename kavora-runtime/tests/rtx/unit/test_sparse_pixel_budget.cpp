/* SPDX-License-Identifier: MIT */
#include "../../../src/dxvk/shaders/rtx/utility/shader_types.h"
#include "../../../src/dxvk/shaders/rtx/pass/sparse_rendering/sparse_rendering.h"
#include "../../../src/dxvk/rtx_render/rtx_sparse_pixel_budget.h"
#include "../../../src/util/util_blueNoise_128x128x64.h"

#include <bitset>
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

  dxvk::SparseRankSequence variable;
  std::bitset<256> visited;
  uint32_t covered = 0;
  for (uint32_t frame = 0; frame < 1024; ++frame) {
    const uint32_t k = (frame * 31) % 256 + 1;
    const uint32_t start = variable.next(k);
    for (uint32_t i = 0; i < k; ++i)
      visited.set((start + i) & 255u);
    covered += k;
    if (covered >= 256) {
      if (!visited.all()) {
        std::fprintf(stderr, "Incomplete rank sweep at frame %u\n", frame);
        return 1;
      }
      covered = 0;
      visited.reset();
    }
  }

  // A fixed pixel must observe all camera phases and all 8-bit strata of the
  // first Sobol dimension. Its Owen scramble permutes the same 256 strata.
  for (uint32_t k : { 25u, 29u, 64u, 128u }) {
    dxvk::SparseRankSequence sequence;
    std::array<std::bitset<256>, 256> frameStrata = {};
    for (uint32_t frame = 0; frame < 65536; ++frame) {
      const uint32_t start = sequence.next(k);
      for (uint32_t i = 0; i < k; ++i)
        frameStrata[(start + i) & 255u].set(frame & 255u);
    }
    for (const auto& strata : frameStrata) {
      if (!strata.all()) {
        std::fprintf(stderr, "Sparse budget %u excludes Sobol or jitter phases\n", k);
        return 1;
      }
    }
  }
  return 0;
}

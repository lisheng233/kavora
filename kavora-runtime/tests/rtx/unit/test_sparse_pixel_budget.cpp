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
  uint32_t sweeps = 0;
  for (uint32_t frame = 0; frame < 1024; ++frame) {
    const uint32_t k = (frame * 31) % 256 + 1;
    const auto interval = variable.next(k);
    if (interval.sweep != sweeps) {
      std::fprintf(stderr, "Rank sweep numbering changed at frame %u\n", frame);
      return 1;
    }
    const uint32_t start = interval.start;
    for (uint32_t i = 0; i < k; ++i)
      visited.set((start + i) & 255u);
    covered += k;
    if (covered >= 256) {
      if (!visited.all()) {
        std::fprintf(stderr, "Incomplete rank sweep at frame %u\n", frame);
        return 1;
      }
      covered = 0;
      ++sweeps;
      visited.reset();
    }
  }

  // Sparse scheduling must visit all frame phases at every pixel.
  for (uint32_t k : { 25u, 29u, 64u, 128u }) {
    dxvk::SparseRankSequence sequence;
    std::array<std::bitset<256>, 256> frameStrata = {};
    for (uint32_t frame = 0; frame < 65536; ++frame) {
      const uint32_t start = sequence.next(k).start;
      for (uint32_t i = 0; i < k; ++i)
        frameStrata[(start + i) & 255u].set(frame & 255u);
    }
    for (const auto& strata : frameStrata) {
      if (!strata.all()) {
        std::fprintf(stderr, "Sparse budget %u excludes frame phases\n", k);
        return 1;
      }
    }
  }

  // Every dyadic spatial stratum has floor or ceil(K / bins) active ranks, including
  // intervals that wrap and budgets that do not divide the rank tile.
  for (uint32_t k : { 1u, 17u, 25u, 29u, 34u, 64u, 128u, 171u, 255u, 256u }) {
    for (uint32_t start = 0; start < 256; ++start) {
      const uint32_t opticalShift = dxvk::sparseOpticalShift(0xe0000000u + start * 71u);
      std::array<uint32_t, 256> counts = {};
      for (uint32_t relativeRank = 0; relativeRank < k; ++relativeRank) {
        const uint32_t rank = (start + relativeRank) & 255u;
        const float q = sparseOpticalQuantile(rank, rank * 747796405u, opticalShift);
        if (!(q >= 0.0f && q < 1.0f)) {
          std::fprintf(stderr, "Sparse optical quantile is outside [0, 1)\n");
          return 1;
        }
        ++counts[uint32_t(q * 256.0f)];
      }
      for (uint32_t bins = 256; bins >= 2; bins /= 2) {
        for (uint32_t bin = 0; bin < bins; ++bin) {
          if (counts[bin] < k / bins || counts[bin] > (k + bins - 1) / bins) {
            std::fprintf(stderr, "Sparse budget %u is unbalanced in %u optical strata\n", k, bins);
            return 1;
          }
        }
        for (uint32_t bin = 0; bin < bins / 2; ++bin)
          counts[bin] = counts[bin * 2] + counts[bin * 2 + 1];
      }
    }
  }

  // The actual activity scheduler visits each stratum for every pixel in aligned sweep
  // blocks. A wrapped final interval may repeat a visit, but does not advance its phase.
  for (uint32_t budget : { 0u, 25u, 29u, 34u, 64u, 255u, 256u }) {
    for (uint32_t strata : { 2u, 4u, 8u, 16u, 32u, 256u }) {
      dxvk::SparseRankSequence sequence;
      std::array<std::bitset<256>, 256> sampled = {};
      uint32_t coveredRanks = 0;
      for (uint32_t frame = 0; ; ++frame) {
        const uint32_t k = budget ? budget : (frame * 31) % 256 + 1;
        const auto interval = sequence.next(k);
        const uint32_t opticalShift = dxvk::sparseOpticalShift(interval.sweep);
        for (uint32_t r = 0; r < k; ++r) {
          const uint32_t rank = (interval.start + r) & 255u;
          const float q = sparseOpticalQuantile(rank, rank * 2891336453u, opticalShift);
          sampled[rank].set(uint32_t(q * float(strata)));
        }
        coveredRanks += k;
        if (coveredRanks < 256)
          continue;

        coveredRanks = 0;
        if ((interval.sweep + 1) % strata == 0) {
          for (auto& visits : sampled) {
            if (visits.count() != strata) {
              std::fprintf(stderr, "Sparse budget %u missed a temporal optical stratum in %u sweeps\n", budget, strata);
              return 1;
            }
            visits.reset();
          }
          if (interval.sweep >= 511)
            break;
        }
      }
    }
  }

  // At each phase of the camera's 64-frame Halton cycle, every active rank
  // must reach all eight optical strata selected by the three leading bits.
  constexpr uint32_t kCameraPhases = 64;
  constexpr uint32_t kOpticalStrata = 8;
  for (uint32_t k : { 34u, 32u, 64u, 256u }) {
    dxvk::SparseRankSequence sequence;
    std::array<std::array<std::bitset<kOpticalStrata>, kCameraPhases>, 256> sampled = {};
    for (uint32_t frame = 0; frame < 65536; ++frame) {
      const auto interval = sequence.next(k);
      const uint32_t opticalShift = dxvk::sparseOpticalShift(interval.sweep);
      for (uint32_t i = 0; i < k; ++i) {
        const uint32_t rank = (interval.start + i) & 255u;
        const float q = sparseOpticalQuantile(rank, rank * 2891336453u, opticalShift);
        sampled[rank][frame % kCameraPhases].set(uint32_t(q * kOpticalStrata));
      }
    }
    for (uint32_t rank = 0; rank < sampled.size(); ++rank) {
      for (uint32_t phase = 0; phase < kCameraPhases; ++phase) {
        const auto& visits = sampled[rank][phase];
        if (!visits.all()) {
          std::fprintf(stderr, "Sparse budget %u, rank %u, camera phase %u covered %zu of %u optical strata\n",
            k, rank, phase, visits.count(), kOpticalStrata);
          return 1;
        }
      }
    }
  }

  // The largest integer mantissa still converts to a value strictly below one.
  if (sparseOpticalQuantile(255, ~0u, 0) != 0.9999999403953552f ||
      sparseOpticalQuantile(0, 0, 0) != 0.0f) {
    std::fprintf(stderr, "Sparse optical conversion rounded out of the half-open interval\n");
    return 1;
  }
  return 0;
}

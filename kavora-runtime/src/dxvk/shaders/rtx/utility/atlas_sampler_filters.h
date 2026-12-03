// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
#pragma once

#ifdef __cplusplus
#include <cstdint>
#endif

// The descriptor count and the shader's sampler classifications share one limit.
static const uint32_t kBindlessSamplerLimit = 2048;
static const uint32_t kAtlasLinear = 0, kAtlasNearest = 1, kAtlasHardwareAnisotropic = 2;

struct AtlasSamplerFilters {
#ifdef __cplusplus
  uint32_t words[kBindlessSamplerLimit / 64][4];

  void set(uint32_t index, uint32_t kind) {
    auto& word = words[index / 64][index / 16 % 4];
    const uint32_t shift = 2 * (index % 16);
    word = (word & ~(3u << shift)) | (kind << shift);
  }
#else
  uint4 words[kBindlessSamplerLimit / 64];
#endif
};

#ifdef __cplusplus
static_assert(sizeof(AtlasSamplerFilters) * 4 == kBindlessSamplerLimit);
#endif

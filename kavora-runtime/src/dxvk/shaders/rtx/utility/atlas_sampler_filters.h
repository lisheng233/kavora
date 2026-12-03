// SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
// SPDX-License-Identifier: MIT
#pragma once

#ifdef __cplusplus
#include <cstdint>
#endif

// The descriptor count and the shader's sampler classifications share one limit.
static const uint32_t kBindlessSamplerLimit = 2048;

struct AtlasSamplerFilters {
#ifdef __cplusplus
  uint32_t nearest[kBindlessSamplerLimit / 128][4];

  void setNearest(uint32_t index) {
    nearest[index / 128][index / 32 % 4] |= 1u << (index % 32);
  }
#else
  uint4 nearest[kBindlessSamplerLimit / 128];
#endif
};

#ifdef __cplusplus
static_assert(sizeof(AtlasSamplerFilters) * 8 == kBindlessSamplerLimit);
#endif

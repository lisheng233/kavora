/* SPDX-License-Identifier: MIT */
#pragma once
#include "rtx_remix_texture_data.h"

namespace dxvk::remixapiTexture {
  struct Upload {
    uint32_t mip;
    Rect rect;
    uint32_t rowPitch;
    std::vector<uint8_t> pixels;
    bool alphaOnly = false;
  };

  inline Upload snapshotPatch(uint32_t mip, Rect rect, uint32_t format, const uint8_t* pPixels, uint32_t sourcePitch) {
    const uint32_t pitch = uint32_t(rowBytes(format, rect.right - rect.left));
    const uint32_t rows = blockCount(format, rect.bottom - rect.top);
    Upload upload { mip, rect, pitch, std::vector<uint8_t>(size_t(pitch) * rows) };
    for (uint32_t y = 0; y < rows; y++) {
      memcpy(upload.pixels.data() + size_t(y) * pitch, pPixels + size_t(y) * sourcePitch, pitch);
    }
    return upload;
  }

  inline std::vector<Upload> initialUploads(const TextureInfo& info, uint32_t sourceFormat, const uint8_t* pPixels) {
    std::vector<Upload> uploads;
    const uint32_t count = info.authored ? uint32_t(info.levels.size()) : 1;
    for (uint32_t mip = 0; mip < count; mip++) {
      const auto size = info.levels[mip];
      const Rect rect { 0, 0, size.width, size.height };
      if (info.purpose == 2 || info.purpose == 3) {
        Upload upload { mip, rect, size.width * 2, std::vector<uint8_t>(size_t(size.width) * size.height * 2) };
        for (size_t pixel = 0; pixel < size_t(size.width) * size.height; pixel++) {
          auto value = readPixel(pPixels + pixel * pixelSize(sourceFormat), sourceFormat, false);
          if (sourceFormat == 2 || sourceFormat == 3) {
            std::swap(value[0], value[2]);
          }
          const float nx = value[0] * 2.f - 1.f;
          const float ny = (value[1] * 2.f - 1.f) * (info.purpose == 3 ? -1.f : 1.f);
          const float nz = channels(sourceFormat) > 2 ? value[2] * 2.f - 1.f : std::sqrt(std::max(0.f, 1.f - nx * nx - ny * ny));
          encodeNormal(upload.pixels.data() + pixel * 2, nx, ny, nz);
        }
        uploads.push_back(std::move(upload));
      } else {
        uploads.push_back(snapshotPatch(mip, rect, info.format, pPixels, uint32_t(rowBytes(info.format, size.width))));
      }
      pPixels += mipBytes(sourceFormat, size.width, size.height);
    }
    return uploads;
  }

  constexpr uint32_t kMipTileSize = 8;
  struct MipTile {
    uint32_t x, y;
    uint32_t maskLo, maskHi;
    uint32_t alphaOffset = UINT32_MAX;
  };
  static_assert(sizeof(MipTile) == 5 * sizeof(uint32_t));
  struct MipDispatch { uint32_t mip; uint32_t firstTile; uint32_t tileCount; };
  struct MipPlan {
    std::vector<MipTile> tiles;
    std::vector<MipDispatch> dispatches;
    // Two 16-bit entries per word. Zero leaves the generated alpha intact.
    std::vector<uint32_t> alpha;
  };

  template<typename Visitor>
  void visitMipTiles(Rect rect, Visitor visit) {
    for (uint32_t y = rect.top / kMipTileSize * kMipTileSize; y < rect.bottom; y += kMipTileSize) {
      for (uint32_t x = rect.left / kMipTileSize * kMipTileSize; x < rect.right; x += kMipTileSize) {
        visit(x, y, Rect { std::max(rect.left, x), std::max(rect.top, y),
          std::min(rect.right, x + kMipTileSize), std::min(rect.bottom, y + kMipTileSize) });
      }
    }
  }

  // The inverse of the shader's source footprint on each axis, including odd sizes.
  inline uint32_t mipCeil(uint32_t coordinate, uint32_t sourceSize, uint32_t targetSize) {
    return uint32_t((uint64_t(coordinate) * targetSize + sourceSize - 1) / sourceSize);
  }

  inline MipPlan planMips(const TextureInfo& info, std::vector<Rect> dirty, const std::vector<Upload>& uploads = {}) {
    MipPlan plan;
    if (info.authored) {
      return plan;
    }
    std::vector<std::vector<const Upload*>> alphaByMip;
    for (const auto& upload : uploads) {
      if (!upload.alphaOnly) continue;
      if (alphaByMip.empty()) alphaByMip.resize(info.levels.size());
      alphaByMip[upload.mip].push_back(&upload);
    }
    if (dirty.empty() && alphaByMip.empty()) return plan;

    for (uint32_t mip = 1; mip < info.levels.size(); mip++) {
      const auto source = info.levels[mip - 1];
      const auto target = info.levels[mip];
      const uint32_t columns = (target.width + kMipTileSize - 1) / kMipTileSize;
      for (auto& rect : dirty) {
        rect = { mipCeil(rect.left + 1, source.width, target.width) - 1,
          mipCeil(rect.top + 1, source.height, target.height) - 1,
          mipCeil(rect.right, source.width, target.width), mipCeil(rect.bottom, source.height, target.height) };
      }
      if (!alphaByMip.empty()) {
        for (const Upload* upload : alphaByMip[mip]) dirty.push_back(upload->rect);
      }
      if (dirty.empty()) continue;

      const auto tileIndex = [columns](uint32_t x, uint32_t y) {
        return y / kMipTileSize * columns + x / kMipTileSize;
      };
      const uint32_t firstTile = uint32_t(plan.tiles.size());
      for (const Rect rect : dirty) {
        visitMipTiles(rect, [&](uint32_t x, uint32_t y, Rect intersection) {
          uint64_t mask = 0;
          const uint32_t row = ((1u << (intersection.right - intersection.left)) - 1) << (intersection.left - x);
          for (uint32_t r = intersection.top; r < intersection.bottom; r++) {
            mask |= uint64_t(row) << ((r - y) * kMipTileSize);
          }
          plan.tiles.push_back({ tileIndex(x, y), 0, uint32_t(mask), uint32_t(mask >> 32) });
        });
      }
      const auto compareIndex = [](const MipTile& a, const MipTile& b) { return a.x < b.x; };
      auto first = plan.tiles.begin() + firstTile;
      std::sort(first, plan.tiles.end(), compareIndex);
      auto end = first;
      for (auto tile = first; tile != plan.tiles.end(); ++tile) {
        if (end == first || (end - 1)->x != tile->x) {
          *end++ = *tile;
        } else {
          (end - 1)->maskLo |= tile->maskLo;
          (end - 1)->maskHi |= tile->maskHi;
        }
      }
      plan.tiles.erase(end, plan.tiles.end());
      const auto last = plan.tiles.end();
      if (!alphaByMip.empty()) {
        for (const Upload* upload : alphaByMip[mip]) {
          visitMipTiles(upload->rect, [&](uint32_t x, uint32_t y, Rect intersection) {
            auto tile = std::lower_bound(first, last, MipTile { tileIndex(x, y), 0, 0, 0 }, compareIndex);
            if (tile->alphaOffset == UINT32_MAX) {
              tile->alphaOffset = uint32_t(plan.alpha.size());
              plan.alpha.resize(plan.alpha.size() + kMipTileSize * kMipTileSize / 2);
            }
            for (uint32_t row = intersection.top; row < intersection.bottom; row++) {
              for (uint32_t col = intersection.left; col < intersection.right; col++) {
                const uint32_t pixel = (row - y) * kMipTileSize + col - x;
                const uint32_t shift = (pixel % 2) * 16;
                const uint32_t alpha = upload->pixels[(row - upload->rect.top) * upload->rowPitch + col - upload->rect.left] + 1u;
                auto& word = plan.alpha[tile->alphaOffset + pixel / 2];
                word = (word & ~(0xffffu << shift)) | (alpha << shift);
              }
            }
          });
        }
      }
      plan.dispatches.push_back({ mip, firstTile, uint32_t(last - first) });
      for (auto tile = first; tile != last; ++tile) {
        tile->y = (tile->x / columns) * kMipTileSize;
        tile->x = (tile->x % columns) * kMipTileSize;
      }
    }
    return plan;
  }
}

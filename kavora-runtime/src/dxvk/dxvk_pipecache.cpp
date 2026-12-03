#include "dxvk_pipecache.h"

#include <algorithm>
#include <array>
#include <cstring>
#include <fstream>
#include <vector>

#include "../util/xxHash/xxhash.h"

namespace dxvk {

  namespace {
    // One replaceable driver cache per instance. Bound the disk file and the
    // temporary host allocation, including when opening an interrupted file.
    constexpr size_t maxCacheBytes = 256u * 1024u * 1024u;
    constexpr std::array<char, 8> cacheTag = { 'K','V','R','P','S','O',1,0 };
    struct DiskHeader {
      std::array<char, 8> tag;
      uint32_t driverVersion;
      uint32_t dataBytes;
      uint64_t hash;
    };
    static_assert(sizeof(DiskHeader) == 24);

    std::filesystem::path pipelineCachePath() {
      const std::string configured = env::getEnvVar("DXVK_STATE_CACHE_PATH");
      const std::filesystem::path directory = configured.empty()
        ? std::filesystem::path("rtx-remix") / "cache"
        : std::filesystem::path(str::tows(configured.c_str()));
      return directory / "kavora.pipeline-cache";
    }

    std::vector<char> readPipelineCache(const std::filesystem::path& path,
      const VkPhysicalDeviceProperties& device, uint64_t& hash) {
      std::ifstream file(path, std::ios::binary | std::ios::ate);
      if (!file)
        return {};
      const std::streamoff length = file.tellg();
      DiskHeader disk{};
      file.seekg(0);
      if (!file.read(reinterpret_cast<char*>(&disk), sizeof(disk)) || disk.tag != cacheTag ||
          disk.driverVersion != device.driverVersion || disk.dataBytes <= sizeof(VkPipelineCacheHeaderVersionOne) ||
          disk.dataBytes > maxCacheBytes || length != std::streamoff(sizeof(disk) + disk.dataBytes))
        return {};

      std::vector<char> bytes(disk.dataBytes);
      if (!file.read(bytes.data(), bytes.size()) || XXH3_64bits(bytes.data(), bytes.size()) != disk.hash)
        return {};
      VkPipelineCacheHeaderVersionOne header{};
      std::memcpy(&header, bytes.data(), sizeof(header));
      if (header.headerVersion != VK_PIPELINE_CACHE_HEADER_VERSION_ONE ||
          header.headerSize < sizeof(header) || header.headerSize > bytes.size() ||
          header.vendorID != device.vendorID || header.deviceID != device.deviceID ||
          std::memcmp(header.pipelineCacheUUID, device.pipelineCacheUUID, VK_UUID_SIZE) != 0)
        return {};
      hash = disk.hash;
      return bytes;
    }
  }

  DxvkPipelineCache::DxvkPipelineCache(
    const Rc<vk::DeviceFn>& vkd, const VkPhysicalDeviceProperties& properties, bool persistent)
  : m_vkd(vkd), m_driverVersion(properties.driverVersion) {
    std::vector<char> initial;
    if (persistent) {
      try {
        m_path = pipelineCachePath();
        initial = readPipelineCache(m_path, properties, m_loadedHash);
      } catch (const std::exception& e) {
        Logger::warn(str::format("DXVK: Cannot load Vulkan pipeline cache: ", e.what()));
      }
    }
    VkPipelineCacheCreateInfo info{VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO};
    if (!initial.empty()) {
      info.initialDataSize = initial.size();
      info.pInitialData = initial.data();
      if (m_vkd->vkCreatePipelineCache(m_vkd->device(), &info, nullptr, &m_handle) == VK_SUCCESS) {
        Logger::info(str::format("DXVK: Loaded Vulkan pipeline cache (", initial.size(), " bytes)"));
        return;
      }
      m_loadedHash = 0;
      info.initialDataSize = 0;
      info.pInitialData = nullptr;
    }
    if (m_vkd->vkCreatePipelineCache(m_vkd->device(), &info, nullptr, &m_handle) != VK_SUCCESS)
      throw DxvkError("DxvkPipelineCache: Failed to create cache");
  }

  void DxvkPipelineCache::saveOnShutdown() {
    if (m_path.empty())
      return;
    std::call_once(m_saved, [this] {
      std::filesystem::path temporary;
      try {
        size_t size = 0;
        if (m_vkd->vkGetPipelineCacheData(m_vkd->device(), m_handle, &size, nullptr) != VK_SUCCESS ||
            size <= sizeof(VkPipelineCacheHeaderVersionOne))
          return;
        size = std::min(size, maxCacheBytes);
        std::vector<char> bytes(size);
        const VkResult status = m_vkd->vkGetPipelineCacheData(m_vkd->device(), m_handle, &size, bytes.data());
        // Vulkan guarantees even a partial (VK_INCOMPLETE) snapshot is valid initial data.
        if ((status != VK_SUCCESS && status != VK_INCOMPLETE) || size <= sizeof(VkPipelineCacheHeaderVersionOne))
          return;
        const uint64_t hash = XXH3_64bits(bytes.data(), size);
        if (hash == m_loadedHash)
          return;
        const DiskHeader header{cacheTag, m_driverVersion, uint32_t(size), hash};
        std::filesystem::create_directories(m_path.parent_path());
        temporary = m_path;
        temporary += str::format(".", ::GetCurrentProcessId(), ".tmp");
        std::ofstream file(temporary, std::ios::binary | std::ios::trunc);
        file.exceptions(std::ios::badbit | std::ios::failbit);
        file.write(reinterpret_cast<const char*>(&header), sizeof(header));
        file.write(bytes.data(), size);
        file.close();
        std::filesystem::rename(temporary, m_path);
        Logger::info(str::format("DXVK: Saved Vulkan pipeline cache (", size, " bytes)"));
      } catch (const std::exception& e) {
        Logger::warn(str::format("DXVK: Cannot save Vulkan pipeline cache: ", e.what()));
        std::error_code ignored;
        if (!temporary.empty())
          std::filesystem::remove(temporary, ignored);
      }
    });
  }

  DxvkPipelineCache::~DxvkPipelineCache() {
    saveOnShutdown();
    m_vkd->vkDestroyPipelineCache(
      m_vkd->device(), m_handle, nullptr);
  }
  
}

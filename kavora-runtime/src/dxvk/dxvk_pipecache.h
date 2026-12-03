#pragma once

#include <filesystem>
#include <mutex>

#include "dxvk_include.h"

namespace dxvk {
  
  /**
   * \brief Pipeline cache
   * 
   * Allows the Vulkan implementation to
   * re-use previously compiled pipelines.
   */
  class DxvkPipelineCache : public RcObject {
    
  public:
    
    DxvkPipelineCache(const Rc<vk::DeviceFn>& vkd,
      const VkPhysicalDeviceProperties& properties, bool persistent);
    ~DxvkPipelineCache();

    void saveOnShutdown();
    
    /**
     * \brief Pipeline cache handle
     * \returns Pipeline cache handle
     */
    VkPipelineCache handle() const {
      return m_handle;
    }
    
  private:
    
    Rc<vk::DeviceFn>        m_vkd;
    VkPipelineCache         m_handle;
    std::filesystem::path   m_path;
    uint32_t                m_driverVersion;
    uint64_t                m_loadedHash = 0;
    std::once_flag          m_saved;

  };
  
}

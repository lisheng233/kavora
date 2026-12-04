// SPDX-License-Identifier: MIT
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>
#include <string_view>
#include <vector>

#include "../../../src/dxvk/dxvk_buffer.h"
#include "../../../src/dxvk/rtx_render/rtx_gpu_crash_recorder.h"
#include "../../../src/util/log/log.h"
#include "../../../src/util/util_env.h"

dxvk::Logger dxvk::Logger::s_instance("test_gpu_crash_recorder.log");

int main() {
  namespace fs = std::filesystem;
  const auto unique = std::chrono::steady_clock::now().time_since_epoch().count();
  const auto output = fs::temp_directory_path() / ("kavora-test-gpu-crash-recorder-" + std::to_string(unique));
  if (!fs::create_directory(output) || !dxvk::env::setEnvVar("DXVK_AFTERMATH_DUMP_PATH", output.string().c_str())) {
    std::cerr << "Could not prepare the crash recorder output directory.\n";
    return 1;
  }

  dxvk::RtxGpuCrashRecorder recorder(true, false);
  VkAccelerationStructureGeometryKHR geometry { VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR };
  geometry.geometryType = VK_GEOMETRY_TYPE_INSTANCES_KHR;
  VkAccelerationStructureBuildGeometryInfoKHR build { VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR };
  build.type = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
  build.geometryCount = 1;
  build.pGeometries = &geometry;
  const VkAccelerationStructureBuildRangeInfoKHR range { 1, 0, 0, 0 };
  const std::vector<VkAccelerationStructureInstanceKHR> instances(1);
  recorder.recordTlasBuild(1, 0, build, range, instances, 0, 0x1000, 0, nullptr);
  for (uint32_t frame = 2; frame <= 8; ++frame) {
    recorder.recordTlasReuse(frame);
  }
  recorder.dump("TLAS reuse test");

  std::string report;
  uintmax_t binarySize = 0;
  for (const auto& entry : fs::directory_iterator(output)) {
    if (entry.path().extension() == ".log") {
      std::ifstream file(entry.path());
      report.assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
    } else if (entry.path().extension() == ".bin") {
      binarySize = entry.file_size();
    }
    fs::remove(entry.path());
  }
  fs::remove(output);

  for (uint32_t frame = 5; frame <= 8; ++frame) {
    const auto start = report.find("[frame] id=" + std::to_string(frame) + " ");
    const auto end = report.find("[/frame]", start);
    const auto record = end == std::string::npos ? std::string_view() : std::string_view(report).substr(start, end - start);
    if (record.find("tlasBuildFrame=1 ") == std::string_view::npos
        || record.find("instanceBufferAddress=0x1000") == std::string_view::npos
        || record.find("cpuInstanceBinaryOffset=0 ") == std::string_view::npos) {
      std::cerr << "Missing reused TLAS build metadata or CPU instance data for frame " << frame << ".\n";
      return 1;
    }
  }
  if (report.find("[frame] id=1 ") != std::string::npos || binarySize != sizeof(VkAccelerationStructureInstanceKHR)) {
    std::cerr << "The reused TLAS must retain a single binary payload after its build frame is evicted.\n";
    return 1;
  }
}

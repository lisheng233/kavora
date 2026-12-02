/*
* Copyright (c) 2026, NVIDIA CORPORATION. All rights reserved.
*
* Permission is hereby granted, free of charge, to any person obtaining a
* copy of this software and associated documentation files (the "Software"),
* to deal in the Software without restriction, including without limitation
* the rights to use, copy, modify, merge, publish, distribute, sublicense,
* and/or sell copies of the Software, and to permit persons to whom the
* Software is furnished to do so, subject to the following conditions:
*
* The above copyright notice and this permission notice shall be included in
* all copies or substantial portions of the Software.
*
* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
* IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
* FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
* THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
* LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
* FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
* DEALINGS IN THE SOFTWARE.
*/
#include "rtx/pass/common_bindings.slangh"
#include "rtx/pass/sparse_rendering/select_cache_update_pixels_binding_indices.h"
#include "rtx/pass/sparse_rendering/compact_active_pixels.slangh"
#include "rtx/pass/sparse_rendering/per_pixel_rate.slangh"
#include "rtx/pass/nrc/nrc_utilities.slangh"
#include "rtx/pass/sharc/sharc_update_grid.slangh"

layout(binding = CACHE_UPDATE_PIXELS_BINDING_ACTIVE_PIXEL_COUNT_INPUT)
StructuredBuffer<uint> ActivePixelCount;
layout(binding = CACHE_UPDATE_PIXELS_BINDING_ACTIVE_PIXEL_COORDS_INPUT)
StructuredBuffer<uint> ActivePixelCoords;

layout(r32ui, binding = CACHE_UPDATE_PIXELS_BINDING_QUERY_RESERVOIR_INPUT_OUTPUT)
RWTexture2D<uint> RadianceCacheUpdateQueryReservoir;

[shader("compute")]
[numthreads(COMPACT_ACTIVE_PIXELS_CONSUMER_GROUP_SIZE, 1, 1)]
void main(uint listIndex : SV_DispatchThreadID)
{
  if (listIndex >= ActivePixelCount[COMPACT_ACTIVE_PIXELS_COUNT_SLOT_ACTIVE_PIXELS])
  {
    return;
  }

  const uint packedPixel = ActivePixelCoords[listIndex];
  const uint2 pixelCoordinate = unpackActivePixelCoordinate(packedPixel);
  if (cb.sparseRenderingArgs.resampledNrcTrainingPaths)
  {
    const uvec2 trainingPixelCoordinate = Nrc::calculateTrainingPixelCoordinate(pixelCoordinate, cb.nrcArgs);
    if (all(trainingPixelCoordinate < uvec2(cb.nrcArgs.activeTrainingDimensions)))
    {
      const uvec2 cellOrigin =
        Nrc::calculateTrainingCellOriginInQuerySpace(trainingPixelCoordinate, cb.nrcArgs);
      const uvec2 queryPixelOffsetInCell = pixelCoordinate - cellOrigin;

      // Only enter candidates the offset field can address. Storing a wrapped offset would hand the cell's training
      // path to a different pixel, which may not even be active this frame.
      if (Nrc::isNrcTrainingQueryPixelOffsetRepresentable(queryPixelOffsetInCell))
      {
        const uint key = cacheUpdatePixelKey(packedPixel, cb.frameIdx, Nrc::kNrcTrainingQueryKeyShift);

        InterlockedMax(RadianceCacheUpdateQueryReservoir[trainingPixelCoordinate],
          Nrc::packNrcTrainingQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }
  else
  {
    const uvec2 updatePixelCoordinate = Sharc::calculateUpdatePixelCoordinate(pixelCoordinate, cb.sharcArgs);
    if (all(updatePixelCoordinate < uvec2(cb.sharcArgs.activeUpdateDimensions)))
    {
      const uvec2 cellOrigin = Sharc::calculateUpdateCellOriginInQuerySpace(updatePixelCoordinate, cb.sharcArgs);
      const uvec2 queryPixelOffsetInCell = pixelCoordinate - cellOrigin;

      // Being unsigned, the offset also fails this when the separately rounded scales put the cell origin past the pixel.
      if (isCacheUpdateQueryPixelOffsetRepresentable(queryPixelOffsetInCell))
      {
        const uint key = cacheUpdatePixelKey(packedPixel, cb.frameIdx, kCacheUpdateQueryKeyShift);
        InterlockedMax(RadianceCacheUpdateQueryReservoir[updatePixelCoordinate],
          packCacheUpdateQueryReservoirEntry(key, queryPixelOffsetInCell));
      }
    }
  }
}

// SPDX-License-Identifier: MIT
#include "rtx/utility/shader_types.slangh"
#include "rtx/pass/gbuffer/gbuffer_queue.slangh"

RWStructuredBuffer<uint> Queue;
uint Count;
uint CommandOffset;
uint KeysOffset;

[shader("compute")]
[numthreads(64, 1, 1)]
void initCommands(uint index : SV_DispatchThreadID)
{
  initializeGBufferIndirectCommand(Queue, index, KeysOffset);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void appendKeys(uint index : SV_DispatchThreadID)
{
  if (index < Count && index % 3 != 1)
    enqueueGBufferPixel(Queue, index, CommandOffset, KeysOffset);
}

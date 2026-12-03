# SPDX-License-Identifier: MIT
"""Check production light and BSDF samples conditional on a fixed camera phase."""
from pathlib import Path

import numpy as np
import slangpy as spy


def test_camera_phase_coverage():
    shaders = Path(__file__).resolve().parents[3] / "src/dxvk/shaders"
    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options={"include_paths": [str(shaders)]})
    module = device.load_module_from_source("directional_sampling", """
        #include "rtx/utility/shared_constants.h"
        Texture2DArray<float4> BlueNoise;
        #include "rtx/utility/noise.slangh"
        RWStructuredBuffer<float4> samples;
        [shader("compute")]
        [numthreads(64, 1, 1)]
        void main(uint frame : SV_DispatchThreadID) {
            RNG rng = createRNG(uint2(841, 587), frame);
            samples[frame] = float4(sampleBsdfDirection(rng, true, 0),
                                    sampleSobol2D(rng, DirectionSampleStream::AreaLight));
        }
    """)
    count = 16384
    output = device.create_buffer(element_count=count, struct_size=16, usage=spy.BufferUsage.unordered_access)
    program = device.link_program([module], [module.entry_point("main")])
    device.create_compute_kernel(program).dispatch(thread_count=[count, 1, 1], vars={"samples": output})
    data = output.to_numpy().view(np.float32).reshape(count, 4)
    assert np.all((data >= 0) & (data < 1))
    for pair in (data[:, :2], data[:, 2:]):
        # Each aligned block keeps the original two-dimensional digital net.
        cells = (pair * 8).astype(int)
        encoded = cells[:, 0] + 8 * cells[:, 1]
        np.testing.assert_array_equal(np.sort(encoded.reshape(-1, 64), axis=1),
                                      np.tile(np.arange(64), (count // 64, 1)))
        # A stationary subpixel can see a leaf at one jitter phase and sky at another.
        # The direction domain must remain covered for either endpoint on its own.
        cells = (pair * 4).astype(int)
        encoded = cells[:, 0] + 4 * cells[:, 1]
        for phase in range(64):
            assert np.unique(encoded[phase::64]).size == 16


if __name__ == "__main__":
    test_camera_phase_coverage()
    print("PASS: stratified BSDF and light directions cover the hemisphere at every camera phase")

# SPDX-License-Identifier: MIT
"""Validate indirect trace dimensions and compacted keys with the production Vulkan shaders."""
from pathlib import Path

import numpy as np
import slangpy as spy

HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def main():
    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options={"include_paths": [str(HERE), str(SHADERS)]})
    source = "gbuffer_queue_contracts.comp.slang"
    init = device.create_compute_kernel(device.load_program(source, ["initCommands"]))
    append = device.create_compute_kernel(device.load_program(source, ["appendKeys"]))
    commands, capacity = 67, 129
    first_keys = commands * 3
    guard = 0xbeefbeef
    queue = device.create_buffer(data=np.full(first_keys + 2 * capacity + 1, guard, dtype=np.uint32),
                                 usage=spy.BufferUsage.unordered_access)
    init.dispatch(thread_count=[commands, 1, 1], vars={"Queue": queue, "KeysOffset": first_keys})
    expected = np.tile([0, 1, 1], (commands, 1))
    for command, count, keys in ((0, 129, first_keys), (66, 34, first_keys + capacity)):
        append.dispatch(thread_count=[count, 1, 1], vars={
            "Queue": queue, "Count": count, "CommandOffset": command * 3, "KeysOffset": keys})
        selected = [i for i in range(count) if i % 3 != 1]
        expected[command, 0] = len(selected)
        data = queue.to_numpy().view(np.uint32).ravel()
        np.testing.assert_array_equal(np.sort(data[keys:keys + len(selected)]), selected)
        np.testing.assert_array_equal(data[keys + len(selected):keys + capacity], guard)
    np.testing.assert_array_equal(data[:first_keys].reshape(commands, 3), expected)
    assert data[-1] == guard
    schedules = device.create_compute_kernel(device.load_program(source, ["checkBounceSchedules"]))
    counts = device.create_buffer(size=510 * 4, usage=spy.BufferUsage.unordered_access)
    schedules.dispatch(thread_count=[255, 1, 1], vars={"Queue": counts})
    measured, allocated = counts.to_numpy().view(np.uint32).reshape(2, 255)
    np.testing.assert_array_equal(measured, allocated)
    np.testing.assert_array_equal(allocated[[0, 1, 2, 5, 6, 10, 254]], [1, 2, 3, 3, 4, 5, 66])
    print("PASS exact indirect widths, divergent keys and terminal hit coverage for every optical bounce limit on Vulkan")


if __name__ == "__main__":
    main()

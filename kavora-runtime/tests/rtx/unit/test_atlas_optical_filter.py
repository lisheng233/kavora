# SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
# SPDX-License-Identifier: MIT
"""Run the production Slang atlas optical filter on CPU. Requires NumPy and SlangPy."""
from pathlib import Path

import numpy as np
import slangpy as spy


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def rotation(angle):
    c, s = np.cos(angle), np.sin(angle)
    return np.array(((c, -s), (s, c)))


def dispatch(cases):
    inputs = np.zeros((len(cases), 2, 4), dtype=np.float32)
    for index, (jacobian, minimum) in enumerate(cases):
        inputs[index, 0] = np.array(jacobian).T.flatten()
        inputs[index, 1, 0] = minimum
    device = spy.Device(type=spy.DeviceType.cpu, compiler_options={"include_paths": [str(HERE), str(SHADERS)]})
    shader = device.load_program("atlas_optical_filter.comp.slang", ["atlasOpticalFilter"])
    kernel = device.create_compute_kernel(shader)
    source = device.create_buffer(data=inputs, struct_size=16, usage=spy.BufferUsage.shader_resource)
    result = device.create_buffer(element_count=3 * len(cases), struct_size=16, usage=spy.BufferUsage.unordered_access)
    kernel.dispatch(thread_count=[len(cases), 1, 1], vars={"Inputs": source, "Results": result})
    data = result.to_numpy().view(np.float32).reshape(-1, 3, 4)
    np.testing.assert_array_equal(data[:, 0, 2], 7.25)
    assert np.isfinite(data).all()
    return [(float(row[0, 1]), row[1:].reshape(4, 2)[:int(row[0, 0])]) for row in data]


def check():
    epsilon = 1e-4
    diagonal = [(0., 0., 1.), (2., 2., 1.), (6., 1., 8.), (1. - epsilon, .5, 1.),
                (1. + epsilon, .5, 1.), (2. - epsilon, .5, 1.), (2., .5, 1.),
                (2. + epsilon, .5, 1.), (10., 0., 1.), (10., 1., 4.), (10., 6., 1.)]
    cases = [(np.diag((major, minor)), minimum) for major, minor, minimum in diagonal]
    # Rotate both the texture-space axes and the screen-space differential basis.
    # Neither the tap distances nor the short singular value depends on the latter.
    cases += [(rotation(theta) @ np.diag((10., 3.)) @ rotation(phi), 1.)
              for theta in (.31, .9, 1.8, -.9) for phi in (0., .71)]
    cases += [(np.diag((1e20, 1e19)), 1.), (np.diag((1e-20, 1e-21)), 1e-22)]
    invalid = [(np.array([[np.nan, 0], [0, 1]]), 1.), (np.diag((np.inf, 1)), 1.),
               (np.diag((4, 1)), np.inf), (np.diag((4, 1)), np.nan)]

    results = dispatch(cases + invalid)
    for (jacobian, minimum), (width, offsets) in zip(cases, results):
        axes, (major, minor), _ = np.linalg.svd(jacobian.astype(np.float32).astype(np.float64))
        expected_width = max(minor, major / 4, np.float32(minimum))
        np.testing.assert_allclose(width, expected_width, rtol=2e-6, atol=0)
        if major <= expected_width:
            expected = [0.]
        elif major <= 2 * expected_width:
            expected = [-(major - expected_width) / 2, (major - expected_width) / 2]
        else:
            expected = [center + sign * (major / 2 - expected_width) / 2
                        for center in (-major / 4, major / 4) for sign in (-1, 1)]
        assert len(offsets) == len(expected), (jacobian, minimum, offsets)
        np.testing.assert_allclose(np.sort(offsets @ axes[:, 0]), np.sort(expected),
                                   rtol=2e-5, atol=1e-7 * major)
        np.testing.assert_allclose(offsets @ axes[:, 1], 0, atol=1e-7 * major)
        np.testing.assert_allclose(offsets.mean(axis=0), 0, atol=1e-7 * major)

    np.testing.assert_allclose(results[4][1], 0, atol=epsilon)
    coarse_pair = np.sort(results[6][1][:, 0])
    for result in (results[5][1], results[7][1]):
        nearest_pair = np.abs(result[:, 0, None] - coarse_pair).min(axis=1)
        assert nearest_pair.max() < epsilon
    np.testing.assert_allclose(np.diff(np.sort(results[8][1][:, 0])), 2.5)

    for width, offsets in results[len(cases):]:
        assert width == 1
        np.testing.assert_array_equal(offsets, [[0, 0]])


if __name__ == "__main__":
    check()
    print("PASS atlas optical filter: rotated Jacobians, finite bounds, conserved constants and continuous taps")

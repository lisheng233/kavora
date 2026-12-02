# SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
# SPDX-License-Identifier: MIT
"""Read back a single fog estimate through two cloud boundaries and a clipped NRC slab."""
from pathlib import Path

import numpy as np


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"
EXTINCTION = np.array([[.19, .04, .012], [.021, .11, .048], [.065, .018, .12]])
SCATTERING = np.array([[.13, .035, .008], [.018, .06, .035], [.04, .013, .096]])
EXTERIOR = np.array([.2, .4, .7])


def lighting(t, local):
    direct = .08 + .03 * np.cos(.11 * t[:, None] + [0, .7, 1.6])
    field = [.8, .46, 1.25] + t[:, None] * [.013, .025, .009]
    return direct + local[:, None] * field


def reference(slab, receiver, clouds):
    nodes, weights = np.polynomial.legendre.leggauss(32)
    mass, moment, exterior, incident = np.zeros((4, 3))
    transmission = np.ones(3)
    for i, (start, end) in enumerate(zip([0., 6., 16.], [6., 16., 30.])):
        end = min(end, receiver)
        if end <= start:
            break
        cuts = sorted({start, end, *np.clip(slab, start, end)})
        for a, b in zip(cuts, cuts[1:]):
            t = a + .5 * (b - a) * (nodes + 1.)
            measure = (.5 * (b - a) * transmission * SCATTERING[i] * weights[:, None]
                       * np.exp(-(t[:, None] - start) * EXTINCTION[i]))
            local = (t >= slab[0]) & (t < slab[1])
            mass += measure[local].sum(axis=0)
            moment += t[local] @ measure[local]
            exterior += EXTERIOR * measure[~local].sum(axis=0)
            incident += (measure * lighting(t, local)).sum(axis=0)
        transmission *= np.exp(-(end - start) * EXTINCTION[i])
        if i < 2:
            transmission *= clouds[i]
    return mass, np.divide(moment, mass, out=np.zeros(3), where=mass > 0), exterior, incident


def check(dispatch):
    count = 65536
    cases = np.zeros((count, 2, 4), dtype=np.float32)
    cases[:, 0, 3] = (np.arange(count) + .5) / count
    for slab, end, clouds in [
        ((0, 30), 30, (1, 1)), ((3.25, 20.5), 30, (.31, .63)),
        ((6, 16), 24, (.19, .8)), ((7, 9.25), 15, (.63, .2)),
        ((4.25, 20), 5, (1, 1)), ((16, 25), 30, (0, 1)), ((33, 40), 30, (.45, .7)),
        ((0, 1), .0625, (1, 1)),
    ]:
        cases[:, 0, :3] = [*slab, end]
        cases[:, 1, :2] = clouds
        output = dispatch(cases)
        mass, centroid, exterior, incident = reference(slab, end, clouds)
        for idx, expected in [(0, mass), (1, centroid), (4, exterior)]:
            values = output[:, idx, :3]
            np.testing.assert_array_equal(values.max(axis=0), values.min(axis=0))
            np.testing.assert_allclose(values[0], expected, rtol=3e-5, atol=3e-7)
        t = output[:, 0, 3].astype(np.float64)
        if end == .0625:
            # A single optically thin cell uses the original uniform proposal quantile.
            assert EXTINCTION[0].min() * end < .01
            np.testing.assert_allclose(t, cases[:, 0, 3] * end, rtol=3e-6, atol=1e-7)
        local = (t >= slab[0]) & (t < slab[1])
        np.testing.assert_array_equal(local, output[:, 1, 3] != 0)
        assert np.all((0 <= t) & (t <= end))
        weight = output[:, 2, :3].astype(np.float64)
        correction = output[:, 3, :3].astype(np.float64)
        ordinary = weight * lighting(t, local)
        corrected = ordinary + correction
        np.testing.assert_allclose(corrected.mean(axis=0), incident, rtol=1e-3, atol=1e-4)
        mean_error = np.abs(correction.mean(axis=0))
        assert np.all(mean_error <= 3 * correction.std(axis=0) / np.sqrt(count) + 1e-6)
        if slab == (0, 30) or slab == (3.25, 20.5):
            assert np.linalg.norm(corrected.std(axis=0)) < .4 * np.linalg.norm(ordinary.std(axis=0))
        word = int(output[0, 4, 3:].view(np.uint32)[0])
        proxy = np.array([word & 511, (word >> 9) & 511, (word >> 18) & 511]) * 2.**((word >> 27) - 24)
        flat = correction + weight * (local[:, None] * proxy)
        np.testing.assert_allclose(flat.max(axis=0) - flat.min(axis=0), 0, atol=3e-7)


def main():
    import slangpy as spy

    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options={
        "include_paths": [str(HERE), str(SHADERS)], "defines": {"__SLANG__": "1"}})
    program = device.load_program("psr_air_scattering.comp.slang", ["main"])
    kernel = device.create_compute_kernel(program)
    air = device.create_texture(type=spy.TextureType.texture_2d, format=spy.Format.rgba32_float, width=1, height=1,
                                usage=spy.TextureUsage.shader_resource)
    sampler = device.create_sampler()

    def dispatch(cases):
        source = device.create_buffer(data=cases, struct_size=32, usage=spy.BufferUsage.shader_resource)
        result = device.create_buffer(element_count=5 * len(cases), struct_size=16, usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[len(cases), 1, 1],
                        vars={"Cases": source, "Results": result, "AirTable": air, "AirSampler": sampler})
        return result.to_numpy().view(np.float32).reshape(-1, 5, 4)

    check(dispatch)
    print("PASS cloud-prefixed fog sample, clipped RGB centroids, exterior sky and signed proxy expectation")


if __name__ == "__main__":
    main()

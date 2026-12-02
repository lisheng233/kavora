# SPDX-License-Identifier: MIT
"""Read back the PSR water integral and the two-word reservoir weight on Vulkan."""
from pathlib import Path

import numpy as np


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def check(dispatch):
    def probe(extinction, scattering, length, incident, throughput, count=8192):
        cases = np.zeros((count, 4, 4), dtype=np.float32)
        cases[:, 0] = [*extinction, length]
        cases[:, 1, :3] = scattering
        cases[:, 1, 3] = (np.arange(count) + .5) / count
        cases[:, 2, :3] = incident
        cases[:, 3, :3] = throughput
        return dispatch(cases).astype(np.float64)

    extinction = np.array([.085, .034, .009])
    scattering = np.array([.05, .018, .006])
    throughput = np.array([.91, .43, .12])
    for light in ([6, 1.75, .25], [6.321, 1.7121, .25169], [3400, .01, 203.2]):
        result = probe(extinction, scattering, 80, light, throughput)
        corrected, ordinary = result[:, 2, :3], result[:, 3, :3]
        mass = scattering * -np.expm1(-extinction * 80) / extinction
        np.testing.assert_allclose(corrected.mean(axis=0), throughput * mass * light, rtol=2e-4)
        assert np.linalg.norm(corrected.std(axis=0)) < .005 * np.linalg.norm(ordinary.std(axis=0))
        if light == [6, 1.75, .25]:
            np.testing.assert_array_equal(corrected.max(axis=0), corrected.min(axis=0))

    for direction in ([1, .375, .75], [.375, 1, .75], [.375, .75, 1], [1, 1, .5], [-0., 0., 1]):
        result = probe([.1] * 3, [.1] * 3, 8, [1] * 3, direction, 1)
        np.testing.assert_array_equal(result[0, 4, :3], direction)

    for length in (0., .3, 40., float(np.finfo(np.float32).max)):
        ext = np.array([2., .08, .015])
        scatter = np.array([.5, .02, 0.])
        result = probe(ext, scatter, length, [1] * 3, [1] * 3, 1)[0]
        tau = ext * length
        mass = scatter * -np.expm1(-tau) / ext
        centroid = np.empty(3)
        for c, depth in enumerate(tau):
            if depth < .01:
                centroid[c] = length * (.5 - depth / 12 + depth**3 / 720)
            elif depth > 250:
                centroid[c] = 1 / ext[c]
            else:
                centroid[c] = 1 / ext[c] - length / np.expm1(depth)
        np.testing.assert_allclose(result[0, :3], mass, atol=1e-7, rtol=3e-6)
        np.testing.assert_allclose(result[1, :3], centroid, atol=2e-6, rtol=2e-5)

    # The camera's learned field begins after a finite entry prefix.
    entry, end = 7., 35.
    result = probe(extinction, scattering, end - entry, [1] * 3, [1] * 3, 1)[0]
    nodes, weights = np.polynomial.legendre.leggauss(64)
    depths = entry + .5 * (end - entry) * (nodes + 1)
    measure = .5 * (end - entry) * weights[:, None] * scattering * np.exp(-depths[:, None] * extinction)
    np.testing.assert_allclose(np.exp(-entry * extinction) * result[0, :3], measure.sum(axis=0), rtol=3e-6)
    np.testing.assert_allclose(entry + result[1, :3], (depths @ measure) / measure.sum(axis=0), rtol=2e-5)

    # Smooth direct light continues beyond the learned field. Average both
    # possible reservoir winners at each quantile and compare to a line integral.
    def incident(distance):
        direct = np.cos(.015 * distance[:, None])**2 * [.75, .8, .95] + [.05, .1, .12]
        return direct + np.maximum(0, 1 - distance[:, None] / 42) * [.4, .3, .15]

    def leaf(ext, scatter, length, proxy, prefix):
        result = probe(ext, scatter, length, proxy, prefix, 16384)
        key = result[:, 4, 3:]
        difference = incident(result[:, 0, 3]) - result[:, 5, :3]
        baseline = prefix * result[0, 0, :3] * result[0, 5, :3]
        nodes, weights = np.polynomial.legendre.leggauss(64)
        reference = np.zeros(3)
        for left, right in ((0, 42), (42, length)):
            x = left + .5 * (right - left) * (nodes + 1)
            reference += .5 * (right - left) * (weights @ (np.exp(-x[:, None] * ext) * incident(x))) * scatter * prefix
        return key, result[:, 4, :3] * difference, baseline, reference

    a = leaf(extinction, scattering, 80, [.34, .22, .13], throughput)
    b = leaf(np.array([.019, .055, .08]), np.array([.012, .04, .07]), 65,
             [.41, .25, .12], np.array([.13, .46, .81]))
    total = a[0] + b[0]
    expectation = sum(base + (key / total) * (total * residual) for key, residual, base, _ in (a, b))
    np.testing.assert_allclose(expectation.mean(axis=0), a[3] + b[3], rtol=1e-5, atol=5e-7)


def main():
    import slangpy as spy

    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options={
        "include_paths": [str(HERE), str(SHADERS)], "defines": {"__SLANG__": "1"}})
    program = device.load_program("psr_water_scattering.comp.slang", ["main"])
    kernel = device.create_compute_kernel(program)

    def dispatch(cases):
        source = device.create_buffer(data=cases, struct_size=64, usage=spy.BufferUsage.shader_resource)
        result = device.create_buffer(element_count=6 * len(cases), struct_size=16, usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[len(cases), 1, 1], vars={"Cases": source, "Results": result})
        return result.to_numpy().view(np.float32).reshape(-1, 6, 4)

    check(dispatch)
    print("PASS Beer mass, RGB centroids, reservoir packing, homogeneous variance and two-lobe expectation")


if __name__ == "__main__":
    main()

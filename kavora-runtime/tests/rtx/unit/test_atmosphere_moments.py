# SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
# SPDX-License-Identifier: MIT
"""Read back production atmospheric motion moments and shared sky geometry.

Requires numpy and slangpy. Software Vulkan is sufficient; this test does not
validate game presentation or temporal reconstruction quality.
"""
import argparse
from pathlib import Path

import numpy as np
import slangpy as spy


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"
MAX_DISTANCE = 96000.0


def run(device, entry, inputs, directions=None, camera_height=0.0):
    inputs = np.asarray(inputs, dtype=np.float32).reshape(-1, 4)
    program = device.load_program("atmosphere_moment_contracts.comp.slang", [entry])
    kernel = device.create_compute_kernel(program)
    output = device.create_buffer(element_count=len(inputs), struct_size=16,
                                  usage=spy.BufferUsage.unordered_access)
    input_buffer = device.create_buffer(data=inputs, usage=spy.BufferUsage.shader_resource)
    bindings = {"Inputs": input_buffer, "Directions": input_buffer, "Results": output,
                "Count": len(inputs), "MaxDistance": MAX_DISTANCE, "CameraHeight": camera_height}
    if directions is not None:
        bindings["Directions"] = device.create_buffer(data=np.asarray(directions, dtype=np.float32),
                                                     usage=spy.BufferUsage.shader_resource)
    kernel.dispatch(thread_count=[len(inputs), 1, 1], vars=bindings)
    return output.to_numpy().view(np.float32).reshape(-1, 4)


def reference(cells):
    # Independent Gaussian quadrature in optical-depth coordinates. Beyond 40
    # optical depths the omitted probability is less than 5e-18.
    nodes, weights = np.polynomial.legendre.leggauss(64)
    expected = []
    for extinction, begin, length, _ in cells:
        tau = float(extinction) * float(length)
        if tau == 0:
            expected.append([0, 0])
            continue
        bound = min(tau, 40.0)
        depth = (nodes + 1) * bound * 0.5
        probability = weights * bound * 0.5 * np.exp(-depth)
        opacity = probability.sum()
        first = (probability * (float(begin) + depth / float(extinction))).sum()
        expected.append([first / MAX_DISTANCE, opacity])
    return np.asarray(expected)


def sphere_exit(altitude, elevation, shell_height):
    # Double-precision positive root in a spherical atmosphere with metre units.
    radial = 6360000 + altitude
    b = radial * np.sin(elevation)
    c = (altitude - shell_height) * (2 * 6360000 + altitude + shell_height)
    return -b + np.sqrt(b * b - c)


def check_camera_cloud_phase(device):
    # The visible texture is a projected rectangle. Its corners can be many times wider
    # than the analytic illuminant. Include bilinear panorama support and a whole pixel.
    shear = np.array([[.15, .04, 0], [0, .08, 0], [.01, -.02, 1.]])
    corners = np.array([(x, y, 1.) for x in (-1, 1) for y in (-1, 1)]) @ shear.T
    corners /= np.linalg.norm(corners, axis=1, keepdims=True)
    center = np.array([0., 0., 1.])
    texel, pixel = 2 * np.pi / 4096 + np.pi / 2048, .0013
    radius = np.max(np.linalg.norm(corners - center, axis=1)) + texel
    chords = radius + pixel * np.array([0., .99, 1.25, 1.50, 1.75, 2.01])
    directions = np.column_stack([chords * np.sqrt(1. - .25 * chords**2), np.zeros(len(chords)), 1. - .5 * chords**2])
    dirs = np.vstack([corners, directions])
    weights = run(device, "cameraCloudPhase", np.column_stack([dirs, np.zeros(len(dirs))]),
                  [[radius, pixel, 1151, 0]] * len(dirs))[:, 0]
    np.testing.assert_array_equal(weights[:6], 0)
    assert weights[-1] == 1 and np.all(np.diff(weights[5:]) > 0)

    phase = np.arange(12) / 12
    for stride in (1, 2, 4, 8):
        frames = np.arange(256) * stride
        inputs = [[0, 1, 0, frame] for row in phase for frame in frames]
        args = [[radius, pixel, 1151, row] for row in phase for _ in frames]
        out = run(device, "cameraCloudPhase", inputs, args, 1).reshape(len(phase), len(frames), 4)
        np.testing.assert_allclose(out[:, :, 0].mean(axis=1), .5, atol=.012)
        np.testing.assert_allclose(out[:, :, 2:], 0, atol=3e-7)
        np.testing.assert_allclose(out[:, :, 1], 1, atol=2e-6)
    # A 10,000-radiance textured emitter retains the deterministic midpoint transmission
    # and its depth even in the outermost corner, including sparse frames.
    inside = [[*corners[0], frame] for frame in frames]
    fixed = run(device, "cameraCloudPhase", inside, [[radius, pixel, 1151, 0]] * len(frames))
    assert np.ptp(10000 * np.exp(-fixed[:, 1])) == 0
    np.testing.assert_allclose(fixed[:, 1], .7, atol=2e-6)
    np.testing.assert_allclose(fixed[:, 2:], 0, atol=3e-7)
    print("PASS primary cloud phases: aliased strata, sparse time, projected HDR corners, transmission and depth splits")


def check_sky_tail(device):
    check_camera_cloud_phase(device)
    camera_height, water_height = 68.0, 64.0
    angles = np.radians(np.arange(2, 90, 2))
    d = np.column_stack((np.cos(angles), np.sin(angles), 0 * angles, 0 * angles))
    origins = np.column_stack(((camera_height - water_height) / np.tan(angles),
                               np.full_like(angles, water_height), 0 * angles, np.full_like(angles, 5)))
    rows = run(device, "skyTailGeometry", origins, d, camera_height)
    shared = rows[:, 3] == 1
    assert shared[angles >= np.radians(20)].all() and not shared[0]
    begin, camera_split, fog_end = rows[shared, :3].T
    camera = np.array([0, camera_height, 0])
    point = origins[shared, :3] - camera + begin[:, None] * d[shared, :3]
    depth = np.linalg.norm(point, axis=1)
    assert np.all(begin >= fog_end)
    np.testing.assert_allclose(camera_split, depth, atol=1.8, rtol=3e-4)
    np.testing.assert_allclose(np.linalg.norm(point / depth[:, None] - d[shared, :3], axis=1),
                               0, atol=np.pi / 192)

    # Reconstruct the actual two latitude taps. This homogeneous, chromatic air
    # column has an analytic transfer independent of the Slang quadrature.
    cached_elevation = np.arcsin(point[:, 1] / depth)
    row = (0.5 - cached_elevation / np.pi) * 192 - 0.5
    lo = np.floor(row)
    fraction = (row - lo)[:, None]
    air_extinction = np.array([3e-6, 8e-6, 1.5e-5])

    def tail_transmission(texel):
        elevation = (0.5 - (texel + 0.5) / 192) * np.pi
        length = sphere_exit(camera_height, elevation, 100000) - sphere_exit(camera_height, elevation, 2000)
        return np.exp(-length[:, None] * air_extinction)

    tail_t = (1 - fraction) * tail_transmission(lo) + fraction * tail_transmission(lo + 1)
    # The optical column includes horizontal displacement from the camera subpoint.
    x = origins[shared, 0]
    b = x * d[shared, 0] + (6360000 + water_height) * d[shared, 1]
    c = x * x + (water_height - 100000) * (2 * 6360000 + water_height + 100000)
    full_air = (-b + np.sqrt(b * b - c))[:, None]
    c_fog = x * x + (water_height - 2000) * (2 * 6360000 + water_height + 2000)
    np.testing.assert_allclose(fog_end, -b + np.sqrt(b * b - c_fog), atol=.005, rtol=2e-6)
    reference_tail = np.exp(-(full_air - begin[:, None]) * air_extinction)
    fog_extinction = 2e-4
    local_t = np.exp(-begin[:, None] * (fog_extinction + air_extinction))
    local_s = (0.3 * fog_extinction + 0.8 * air_extinction) / (fog_extinction + air_extinction) * (1 - local_t)
    np.testing.assert_allclose(local_t * tail_t, local_t * reference_tail, atol=0.002, rtol=0.005)
    np.testing.assert_allclose(local_s + local_t * 0.8 * (1 - tail_t),
                               local_s + local_t * 0.8 * (1 - reference_tail), atol=0.002)

    def check_cases(height, cases):
        inputs, directions, expected = [], [], []
        for x, z, degrees, flags, cone, accept in cases:
            angle = np.radians(degrees)
            inputs.append((x, height, z, flags))
            directions.append((np.cos(angle), np.sin(angle), 0, cone))
            expected.append(accept)
        values = run(device, "skyTailGeometry", inputs, directions, height)
        np.testing.assert_array_equal(values[:, 3], expected)
        return values

    # Each row exercises either a genuine terminal miss or a distinct local boundary.
    check_cases(68, [(0, 0, 45, 5, 0, 1), (0, 0, 45, 13, 0, 0), (0, 0, 45, 21, 0, 0),
                     (0, 220, 45, 5, 0, 0), (0, 0, 20, 5, 0.20, 0),
                     (0, 0, -90, 5, 0, 0), (0, 0, -3.5, 4, 0, 0), (0, 0, -45, 4, 0, 1),
                     (250, 0, 0, 6, 0, 1), (1100, 0, 0, 6, 0, 0), (1600, 0, 0, 6, 0, 0)])
    check_cases(2064, [(0, 0, 60, 5, 0, 1), (0, 0, -0.25, 5, 0, 0)])
    check_cases(101000, [(0, 0, -60, 4, 0, 0)])
    # Even a zero-length tangent has fog at some of the cache's bilinear taps.
    top = np.float32(2000)
    for height in (np.nextafter(top, np.float32(-np.inf)), top, np.nextafter(top, np.float32(np.inf))):
        values = check_cases(float(height), [(0, 0, 0, 1, 0, 0), (0, 0, 90, 1, 0, 1)])
        np.testing.assert_array_equal(values[:, :2], 1000)
    # A collinear continuation already outside the camera ball can still exit the weather volume.
    direction = np.array([np.sqrt(0.75), 0.5, 0])
    shifted = run(device, "skyTailGeometry", [[*(camera + 1500 * direction), 5]], [[*direction, 0]], camera_height)[0]
    assert shifted[3] == 1 and abs(shifted[0] + 1500 - shifted[1]) < 2

    opacity, high, low_depth, high_depth = 0.8, 0.3, 2500, 7900
    moment = ((opacity - high) * low_depth + high * high_depth) / MAX_DISTANCE
    inputs = [(moment, opacity, high, 150 / MAX_DISTANCE)] * 4 + [(0, 0, 0, 0)]
    support = [(1, 1, 1100, 0.9999), (1, 0, 1100, 0.9999), (0, 1, 1100, 0.9999),
               (1, 1, 8000, 0.9999), (0, 0, 1100, 1)]
    values = run(device, "skyTailMoments", inputs, support)
    np.testing.assert_array_equal(values[:, 3], [1, 0, 0, 0, 1])
    np.testing.assert_allclose(values[0, :3], [moment * 0.9999 - opacity * 150 / MAX_DISTANCE, opacity, high])
    print(f"PASS shared sky: {shared.sum()}/{len(angles)} sea reflections, chromatic transfer, boundary and moment checks")

    # A one-pixel Jacobian can be sheared, reversed at a surface edge, or degenerate along one axis.
    def normalize(value):
        return value / np.linalg.norm(value)

    for x, y in (((0.12, 0.0, -0.01), (0.0, 0.004, -0.0001)),
                 ((0.08, 0.04, -0.007), (-0.04, 0.09, -0.004)),
                 ((0, 0, 0), (0.07, 0.03, -0.005))):
        codes = np.arange(12)
        for step in (-1, 1):
            measured = run(device, "opticalSkyPixel", [[*x, code] for code in codes], [[*y, step]] * len(codes))
            dx, dy = np.array([*x[:2], 0.0]), np.array([*y[:2], 0.0])
            radius = max(np.linalg.norm(dx + dy), np.linalg.norm(dx - dy)) / 2
            np.testing.assert_allclose(measured[:4, 3], radius)
            np.testing.assert_allclose(measured[4:8, 3], 0.5 * np.hypot(5, 3))
            for i, (u, v) in enumerate(((-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25))):
                point = np.array([0, 0, 1]) + u * dx + v * dy
                np.testing.assert_allclose(measured[i, :3], normalize(point), rtol=1e-6, atol=1e-8)
                for j, axis in ((4, dx), (8, dy)):
                    delta = 1e-4
                    derivative = (normalize(point + delta * axis) - normalize(point - delta * axis)) / (4 * delta)
                    np.testing.assert_allclose(measured[i+j, :3], derivative, rtol=5e-5, atol=1e-8)
    masked = run(device, "opticalSkyPixel", [[0.12, 0, 0, 12], [0.12, 0, 0, 20]], [[0, 0.04, 0, 1]] * 2)
    np.testing.assert_allclose(masked[:, 0], 0.1)
    np.testing.assert_allclose(masked[:, 1], 125.1)
    np.testing.assert_array_equal(masked[:, 2], [1, 0])
    np.testing.assert_allclose(masked[:, 3], 0.04 - np.hypot(5, 3) / 1000, rtol=2e-6)
    print("PASS optical sky: signed secants, analytic subpixel gradients, parallax and an occluded HDR quadrant")


def check_camera_fog_guide(device):
    # Each row is the absolute unit-white fog extinction/scattering response
    # of a column at one depth, at the same precision as the camera cache.
    prefixes = np.array([[.15, .065], [.39, .16], [.92, .69], [1, .75]], np.float16).astype(np.float32)
    clouds = np.array([[1, 1, 1, 1], [.96, 1, 1, 1], [.6, .25, .8, 1],
                       [1, 0, 1, 1], [1e-5, .5, .2, 1], [0, 0, 0, 0]], np.float32)
    samples = np.zeros((len(clouds), 4, 4), np.float32)
    samples[:, :, :2] = prefixes
    samples[:, :, 2] = clouds
    measured = run(device, "cameraFogGuide", samples.reshape(-1, 4))[:, :2].reshape(-1, 4, 2)
    # A cloud intercepts a fraction of rays at its centroid. The rest reach
    # the stopping depth. These positive weights are independent of fog color.
    for i, transmission in enumerate(clouds.astype(np.float64)):
        for end in range(4):
            foreground = np.r_[1., np.cumprod(transmission[:end])]
            weights = np.r_[foreground[:-1] * (1. - transmission[:end]), foreground[-1]]
            expected = weights @ prefixes[:end + 1]
            np.testing.assert_allclose(measured[i, end], expected, atol=1.2e-7, rtol=0)
    assert np.all((0 <= measured[:, :, 1]) & (measured[:, :, 1] <= measured[:, :, 0]))
    assert np.all(measured[:, :, 0] <= 1)
    print("PASS camera fog through empty, thin and opaque cloud layers at all four stopping depths")


def check_finite_haze_receiver(device):
    # Independently integrate a unit source in a homogeneous slab. Its scattered
    # energy and its RR response have the same cumulative measure at the receiver.
    cases = [(prefix, tau, f) for prefix in [(1, 1, 1), (.2, .9, .05), (0, 0, 0)]
             for tau in [(0, 0, 0), (1e-5, 0, 4e-5), (.2, .2, .2), (8, 8, 8), (.05, 2, 12)]
             for f in [0., .125, .5, .9, 1.]]
    result = run(device, "finiteHazeReceiver", [(*p, f) for p, _, f in cases],
                 [(*tau, 0) for _, tau, _ in cases])
    luminance = np.array([.2126, .7152, .0722])
    for measured, (prefix, tau, fraction) in zip(result, cases):
        mass = np.asarray(prefix) * -np.expm1(-np.asarray(tau))
        partial = np.asarray(prefix) * -np.expm1(-np.asarray(tau) * fraction)
        np.testing.assert_allclose(measured[:3], partial, atol=4e-7, rtol=3e-6)
        total = mass @ luminance
        expected = (partial @ luminance) / total if total > 0 else fraction
        np.testing.assert_allclose(measured[3], expected, atol=6e-6, rtol=2e-6)
    print("PASS finite receiver radiance and RR optical fraction for clear, opaque and spectral slabs")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sky-tail-cpu", action="store_true", help="Run the shared sky geometry and transfer on the CPU.")
    args = parser.parse_args()
    device = spy.Device(type=spy.DeviceType.cpu if args.sky_tail_cpu else spy.DeviceType.vulkan, compiler_options={
        "include_paths": [str(HERE), str(SHADERS)], "defines": {"__SLANG__": "1"},
    })
    check_camera_fog_guide(device)
    check_finite_haze_receiver(device)
    if args.sky_tail_cpu:
        check_sky_tail(device)
        return
    cells = np.asarray([(extinction, begin, length, 1)
                        for extinction in (0, 1e-10, 1e-7, 1e-4, 0.001, 0.1, 1)
                        for begin in (0, 16, 400, 7000, 80000, 160000, 30000000)
                        for length in (0, 0.01, 1, 37, 4000)], dtype=np.float32)
    expected = reference(cells)
    actual = run(device, "moments", cells)
    np.testing.assert_allclose(actual[:, :2], expected, rtol=2e-5, atol=2e-7)
    assert np.isfinite(actual).all()
    assert np.all((actual[:, 1] >= 0) & (actual[:, 1] <= 1))
    print(f"PASS extinction moments: {len(cells)} cells against independent quadrature")

    visible = actual[:, 3] >= 1e-5
    mean = np.divide(actual[visible, 0], actual[visible, 1])
    compressed = np.divide(actual[visible, 2], actual[visible, 3])
    # Half precision has a relative error below 0.05% for normal means; the
    # absolute allowance covers the subnormal range near the camera.
    np.testing.assert_allclose(compressed, mean, rtol=5e-4, atol=3e-8)
    np.testing.assert_array_equal(actual[actual[:, 1] == 0, 2:], 0)
    print("PASS packed motion guides: thin edges, finite neutral values and half precision")

    split = np.repeat(cells, 4, axis=0)
    split[:, 3] = np.tile([1, 2, 7, 31], len(cells))
    composed = run(device, "composition", split)
    np.testing.assert_allclose(composed[:, :2], np.repeat(expected, 4, axis=0), rtol=3e-5, atol=4e-7)
    np.testing.assert_array_equal(composed[:, 2], 0)
    print(f"PASS prefix/tail composition: {len(split)} subdivisions including zero-length cells")

    grids = np.asarray([(begin, spacing, cone, split)
                        for begin in (0, 139, 800, 6300, 12000, 91700, MAX_DISTANCE)
                        for spacing in (8, 25, 51.2)
                        for cone in (0, 0.0005, 0.0038, 0.012)
                        for split in (0, 0.031, 0.5, 0.999, 1)], dtype=np.float32)
    values = run(device, "rayGrid", grids)
    begin = grids[:, 0].astype(np.float64)
    expected_depth = 1e-6 * (MAX_DISTANCE - begin + (MAX_DISTANCE**2 - begin**2) / 20000)
    np.testing.assert_allclose(values[:, 0], expected_depth, rtol=3e-5, atol=1e-7)
    np.testing.assert_allclose(values[:, 1], values[:, 0], rtol=3e-5, atol=1e-7)
    np.testing.assert_array_equal(values[:, 2], 0)
    assert np.isfinite(values).all()
    assert np.all(values[:, 3] <= np.ceil((MAX_DISTANCE - begin) / grids[:, 1]) + 1)
    assert np.all(values[:, 3] <= 160)
    print(f"PASS bounded cloud ray grid: {len(grids)} full/prefix/tail integrations through 96 km, at most 160 cells")
    check_sky_tail(device)


if __name__ == "__main__":
    main()

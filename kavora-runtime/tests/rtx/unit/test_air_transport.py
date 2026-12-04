# SPDX-FileCopyrightText: Copyright (c) 2026 GBwater
# SPDX-License-Identifier: MIT
"""Read back production air geometry and radiative transfer.

Requires NumPy and SlangPy. Software Vulkan is sufficient. The fog shadow
and height-mass contracts also support --device cpu with --fog-shadow-only
or --height-fog-only.
"""
from pathlib import Path

import numpy as np
import slangpy as spy

HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def parameters(**changes):
    result = {
        "up": [0, 1, 0], "worldToKilometers": .001,
        "groundReference": [2000, 63, -3000], "innerRadius": 6348.,
        "lowerDepth": 12., "atmosphereHeight": 112.,
        "rayleighExtinction": [.005, .01, .02], "rayleighHeight": 8.,
        "mieHeight": 1.2, "mieExtinction": .005, "mieAlbedo": .9,
        "mieAnisotropy": .7, "enable": 1,
        "transmittanceTextureIndex": 0, "scatteringTextureIndex": 0,
        "transmittanceExtent": [2, 2], "scatteringSize": 2,
        "lights": [{"directionToLight": [0, 1, 0], "angularRadius": .004625123,
                    "irradiance": [1, 2, 3]},
                   {"directionToLight": [0, -1, 0], "angularRadius": .004625123,
                    "irradiance": [0, 0, 0]}],
    }
    result.update(changes)
    return result


def shell_reference(args, origin, direction):
    up = np.asarray(args["up"], dtype=np.float64)
    scale = float(np.float32(args["worldToKilometers"]))
    center = np.asarray(args["groundReference"], np.float32).astype(np.float64) - (
        args["innerRadius"] + args["lowerDepth"]) / scale * up
    point = np.asarray(origin, dtype=np.float64) - center
    ray = np.asarray(direction, dtype=np.float64)
    ray /= np.linalg.norm(ray)

    def roots(radius):
        b = np.dot(point, ray)
        perpendicular = point - b * ray
        discriminant = radius ** 2 - np.dot(perpendicular, perpendicular)
        if discriminant < 0:
            return None
        return np.array([-b - np.sqrt(discriminant), -b + np.sqrt(discriminant)])

    top = roots((args["innerRadius"] + args["atmosphereHeight"]) / scale)
    if top is None or top[1] <= 0:
        return [0, 0]
    begin, end = max(0, top[0]), top[1]
    lower = roots(args["innerRadius"] / scale)
    if lower is not None and lower[0] >= begin:
        end = min(end, lower[0])
    return [begin, end] if end > begin else [0, 0]


class Probe:
    def __init__(self, device_type=spy.DeviceType.vulkan, control_only=False):
        defines = {"__SLANG__": "1"}
        if control_only:
            # CPU entry points must not retain unrelated bindless texture handles.
            defines["FOG_CONTROL_CONTRACT"] = "1"
        self.device = spy.Device(type=device_type, compiler_options={
            "include_paths": [str(HERE), str(SHADERS)], "defines": defines})
        self.kernels = {}
        if control_only:
            return
        sampler = self.device.create_sampler(address_u=spy.TextureAddressingMode.clamp_to_edge,
                                            address_v=spy.TextureAddressingMode.clamp_to_edge)
        self.keep = [sampler]

        def texture(data, dim):
            array = np.asarray(data, np.float32)
            options = {"type": spy.TextureType.texture_3d if dim == 3 else spy.TextureType.texture_2d,
                       "format": spy.Format.rgba32_float if array.shape[-1] == 4 else spy.Format.rg32_float,
                       "width": array.shape[-2], "height": array.shape[-3],
                       "usage": spy.TextureUsage.shader_resource}
            if dim == 3:
                options["depth"] = array.shape[0]
            result = self.device.create_texture(**options, data=array)
            view = result.create_view(sampler=sampler)
            self.keep.extend([result, view])
            return view

        self.texture2d = lambda data: texture(data, 2)
        self.texture3d = lambda data: texture(data, 3)

        from test_cloud_transport import weather_fixture
        weather = weather_fixture(self.device, np.zeros((3, 1, 1, 4))).create_view(sampler=sampler)
        self.keep.append(weather)
        trans = texture(np.ones((2, 2, 4)), 2)
        scatter = texture(np.zeros((2, 2, 4)), 2)
        volume = texture(np.array([[[[0., 0., 0., 1.]]]]), 3)
        chroma = texture(np.zeros((1, 1, 1, 2)), 3)
        self.bindings = {"Transmission": trans.descriptor_handle_ro,
                         "Scattering": scatter.descriptor_handle_ro,
                         "TableSampler": sampler.descriptor_handle,
                         "Weather": weather.descriptor_handle_combined,
                         "Volume": volume.descriptor_handle_combined,
                         "Chroma": chroma.descriptor_handle_combined}

    def bake_transmission(self, args, width=512, height=256):
        # Independent double-precision integral along each spherical ray, in kilometres.
        radius, top, sea = args["innerRadius"], args["atmosphereHeight"], args["lowerDepth"]
        v = np.linspace(-1, 1, height)[:, None]
        h = sea + v * abs(v) * np.where(v < 0, sea, top - sea)
        rho = np.sqrt(h * (2 * radius + h))
        d = top - h + np.linspace(0, 1, width) * (rho + np.sqrt(top * (2 * radius + top)) - (top - h))
        along = ((top - h) * (2 * radius + top + h) - d*d) / (2 * np.maximum(d, 1e-30))
        mass = np.zeros((height, width, 2))
        nodes, weights = np.polynomial.legendre.leggauss(96)
        for node, weight in zip(nodes, weights):
            t = (node + 1) * d * .5
            altitude = np.sqrt((radius + h)**2 + t * (2 * along + t)) - radius
            for i, scale in enumerate((args["rayleighHeight"], args["mieHeight"])):
                mass[..., i] += weight * np.exp((sea - altitude) / scale)
        tau = (mass[..., :1] * args["rayleighExtinction"] + mass[..., 1:] * args["mieExtinction"]) * d[..., None] * .5
        data = np.ones((height, width, 4), np.float32)
        data[..., :3] = np.exp(-tau)
        self.bindings["Transmission"] = self.texture2d(data).descriptor_handle_ro
        args["transmittanceExtent"] = [width, height]

    def run(self, entry, args, origins, directions, medium_extinction=(0, 0, 0),
            diffuse_boundary=(0, 0, 0), shadow_depth=None):
        origins = np.asarray(origins, np.float32).reshape(-1, 4)
        directions = np.asarray(directions, np.float32).reshape(-1, 4)
        if entry not in self.kernels:
            program = self.device.load_program("air_transport_contracts.comp.slang", [entry])
            self.kernels[entry] = self.device.create_compute_kernel(program)
        transport = entry in ("integrate", "underRoof", "crossedShadow")
        camera_column = entry in ("cameraFogColumn", "crossedFogColumn",
                                  "clearCenterFogColumn", "fogColumnRefinementBudget")
        stride = 5 if transport else 3 if camera_column else 1
        output = self.device.create_buffer(element_count=len(origins) * stride, struct_size=16,
                                          usage=spy.BufferUsage.unordered_access)
        bindings = {"Air": args, "Origins": self.device.create_buffer(data=origins, usage=spy.BufferUsage.shader_resource),
                    "Directions": self.device.create_buffer(data=directions, usage=spy.BufferUsage.shader_resource),
                    "Count": len(origins), "Results": output}
        if transport:
            bindings.update(self.bindings)
            bindings["MediumExtinction"] = list(medium_extinction)
            bindings["DiffuseBoundary"] = list(diffuse_boundary)
        elif entry == "fogSky":
            bindings["Volume"] = self.bindings["Volume"]
        elif camera_column:
            bindings.update({key: self.bindings[key] for key in ("Volume", "Transmission", "Scattering", "TableSampler")})
        if shadow_depth is not None:
            bindings["ShadowAtlas"] = shadow_depth.descriptor_handle_ro
        self.kernels[entry].dispatch(thread_count=[len(origins), 1, 1], vars=bindings)
        return output.to_numpy().view(np.float32).reshape(len(origins), stride, 4)

    def shadow_prefix(self, cells, queries, count):
        entry = "fogShadowPrefix"
        if entry not in self.kernels:
            program = self.device.load_program("air_transport_contracts.comp.slang", [entry])
            self.kernels[entry] = self.device.create_compute_kernel(program)
        quantiles = np.zeros((count, 4), np.float32)
        quantiles[:, 0] = (np.arange(count) + .5) / count

        def source(values):
            return self.device.create_buffer(data=np.asarray(values, np.float32), struct_size=16,
                                             usage=spy.BufferUsage.shader_resource)

        output = self.device.create_buffer(element_count=count * len(queries) * 3, struct_size=16,
                                          usage=spy.BufferUsage.unordered_access)
        self.kernels[entry].dispatch(thread_count=[count, 1, 1], vars={
            "Origins": source(quantiles), "ControlCells": source(cells),
            "ControlQueries": source(queries), "ControlQueryCount": len(queries),
            "Count": count, "Results": output})
        return output.to_numpy().view(np.float32).reshape(count, len(queries), 3, 4).astype(np.float64)

    def height_samples(self, heights, samples):
        program = self.device.load_program("air_transport_contracts.comp.slang", ["heightFogSamples"])
        kernel = self.device.create_compute_kernel(program)
        output = self.device.create_buffer(element_count=len(heights), struct_size=16,
                                          usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[len(heights), 1, 1], vars={
            "Origins": self.device.create_buffer(data=np.ascontiguousarray(heights, np.float32),
                                                 usage=spy.BufferUsage.shader_resource),
            "ControlQueries": self.device.create_buffer(data=np.ascontiguousarray(samples, np.float32),
                                                        usage=spy.BufferUsage.shader_resource),
            "Count": len(heights), "Results": output})
        return output.to_numpy().view(np.float32).reshape(-1, 4).astype(np.float64)


def check_height_fog_samples(probe):
    heights, samples = [], []
    for scale in (.01, 1, 100):
        for start in (-2000, 63.999, 64, 64.001, 94, 2000):
            for end in (-2000, 63.999, 64, 64.001, 94, 2000):
                for upper, lower in ((12, 0), (12, 12), (0, 12), (0, 0)):
                    for u in np.linspace(0, 1, 33):
                        heights.append(np.array([start, end, 64, upper]) * scale)
                        samples.append([lower * scale, u, 0, 0])
    heights = np.asarray(heights, np.float32).astype(np.float64)
    samples = np.asarray(samples, np.float32).astype(np.float64)
    actual = probe.height_samples(heights, samples)
    start, end, base, upper = heights.T
    lower, u = samples[:, :2].T

    def mass(a, b):
        lo, hi = np.minimum(a, b) - base, np.maximum(a, b) - base
        below = np.clip(-lo, 0, hi - lo)

        def side(nearest, span, falloff):
            safe = np.where(falloff > 0, falloff, 1)
            return np.where(falloff > 0, np.exp(-nearest / safe) * safe * -np.expm1(-span / safe), span)

        return side(np.maximum(-hi, 0), below, lower) + side(np.maximum(lo, 0), hi - lo - below, upper)

    total = mass(start, end)
    fraction = actual[:, 0]
    valid = (total > 1e-30) & (start != end)
    prefix = mass(start, start + (end - start) * fraction)
    np.testing.assert_allclose(prefix[valid] / total[valid], u[valid], atol=2e-4, rtol=0)
    np.testing.assert_array_equal(fraction[start == end], u[start == end])
    assert np.isfinite(actual).all() and np.all((fraction >= 0) & (fraction <= 1))
    assert np.all(np.diff(fraction.reshape(-1, 33), axis=1) >= 0)
    np.testing.assert_allclose(actual[valid, 1], total[valid] / abs(end[valid] - start[valid]),
                               atol=2e-6, rtol=3e-5)
    print(f"PASS {len(heights)} production height-mass inverse cases: horizontal, reversed, crossing, vanishing and scaled")


def check_weather_intervals(probe):
    radius = 6362000.
    top = np.float32(2000)
    below = np.nextafter(top, np.float32(-np.inf))
    above = np.nextafter(top, np.float32(np.inf))
    origins = np.array([
        [2000, 0, -3000, 1e8],
        [2000, below, -3000, 1e8],
        [976, below, -3000, 1e8],
        [976, top, -3000, 1e8],
        [976, above, -3000, 1e8],
        [2000, below, -3000, 1e8],
        [2000, above, -3000, .0001],
        [2000, above, -3000, .0002],
        [2000, above, -3000, 1e8],
        [2000, top, -3000, 12],
        [2000, top, -3000, 12],
    ], dtype=np.float32)
    directions = np.array([[1, 0, 0, 0]] * 5 + [[0, 1, 0, 0]] + [[0, -1, 0, 0]] * 4 + [[0, 1, 0, 0]])
    center = np.array([2000, -6360000, -3000], dtype=np.float64)
    expected = np.zeros((len(origins), 3))
    for index, (origin, direction) in enumerate(zip(origins, directions)):
        radial = origin[:3] - center
        ray = direction[:3]
        along = radial @ ray
        perpendicular = radial - along * ray
        discriminant = radius ** 2 - perpendicular @ perpendicular
        if discriminant > 0:
            root = np.sqrt(discriminant)
            begin = max(0, -along - root)
            end = min(origin[3], -along + root)
            if end > begin:
                expected[index] = [begin, end, 1]

    # The exact tangent lies between a short chord and a miss, one altitude ULP apart.
    np.testing.assert_array_equal(expected[2:5, 2], [1, 0, 0])
    maximum_error = 0.
    for order in ([0, 1, 2], [0, 2, 1]):
        for sign in (-1, 1):
            axis = np.array([1, sign, 1])
            starts = origins.copy()
            rays = directions.copy()
            starts[:, :3] = (starts[:, :3] * axis)[:, order]
            rays[:, :3] = (rays[:, :3] * axis)[:, order]
            args = parameters(enable=0, up=([0, sign, 0] if order[1] == 1 else [0, 0, sign]),
                              groundReference=(np.array([2000, 0, -3000]) * axis)[order].tolist())
            actual = probe.run("weatherIntervals", args, starts, rays)[:, 0, :3]
            np.testing.assert_array_equal(actual[:, 2], expected[:, 2])
            np.testing.assert_allclose(actual[:, :2], expected[:, :2], atol=.0005, rtol=1e-7)
            maximum_error = max(maximum_error, float(np.max(abs(actual[:, :2] - expected[:, :2]))))

    fallback = probe.run("weatherIntervals", parameters(enable=0),
                         [[2000, 0, -3000, distance] for distance in (1e8, 16, 1e8, 1e8)],
                         [[1, 0, 0, mode] for mode in (1, 2, 2, 3)])[:, 0, :3]
    np.testing.assert_array_equal(fallback, [[0, 0, 0], [0, 16, 1], [0, 50, 1], [0, 0, 0]])
    print(f"PASS weather sphere precision, tangent, clipped roots and fallback lengths; max error {maximum_error:.4g} m")


def check_camera_fog_column(probe):
    fog = np.array([.10, .07, .04])
    scatter = np.array([.028, .046, .013])
    air = np.array([.03, .01, .052])
    extinction = fog + air
    luma = np.array([.2126, .7152, .0722])
    dc = np.array([.24, .57, .91])
    first = np.array([.4, -.2, .15])
    # The ray runs along the centers of the three color slabs in this constant SH atlas.
    atlas = np.zeros((3, 1, 1, 4), np.float32)
    atlas[:, 0, 0, 0] = first
    atlas[:, 0, 0, 3] = dc / .28209479177387814
    incident = dc + first * (.5 * .48860251190291992)
    args = parameters(groundReference=[0, 0, 0], rayleighExtinction=(1000 * air).tolist(),
                      rayleighHeight=1e20, mieHeight=1e20, mieExtinction=0)
    sunlight = np.array([1., .5, .125])
    args["lights"][0]["irradiance"] = sunlight.tolist()
    args["lights"][1]["irradiance"] = [0, 0, 0]
    front, window, far = 1.75, 1.8125, 12.75
    count = 32768
    scales = np.array([.5, 1, .125])
    quantiles = (np.arange(count) + .5) / count
    queries = np.column_stack((np.tile(scales, (count, 1)), quantiles))
    uniform = np.column_stack((np.ones((count, 3)), quantiles))
    default_volume = probe.bindings["Volume"]
    probe.bindings["Volume"] = probe.texture3d(atlas).descriptor_handle_combined
    try:
        full = probe.run("cameraFogColumn", args, [[front, window, far, 0]] * count, queries)
        thin = probe.run("cameraFogColumn", args, [[front, window, far, 1]] * count, queries)
        baseline = probe.run("cameraFogColumn", args, [[front, window, far, 0]] * count, uniform)
        crossed = probe.run("crossedFogColumn", args, [[front, window, far, 0]] * count, uniform)
        clear_center = probe.run("clearCenterFogColumn", args, [[front, window, far, 0]] * count, uniform)
        budget = probe.run("fogColumnRefinementBudget", args, [[front, window, far, 0]] * count, uniform)
    finally:
        probe.bindings["Volume"] = default_volume

    def integral(depth):
        return -np.expm1(-extinction * depth) / extinction

    front_mass = scatter * integral(front)
    phase = .75 / (4 * np.pi * 1.25**1.5)
    beam = phase * sunlight
    # Query weights include incident RGB. Compare the recovered optical masses
    # to the same Beer integrals as the deterministically lit spans.
    for output in (crossed, baseline, clear_center, budget, full, thin):
        output[:, 2, :3] /= beam
    projected = scatter * (integral(front) - integral(1.5)) * beam
    np.testing.assert_allclose(crossed[0, 0, :3] - baseline[0, 0, :3], projected, atol=3e-7)
    sample = crossed[:, 2]
    assert not np.any((sample[:, 3] > 1.5) & (sample[:, 3] < 3.5))
    mass = scatter * (integral(far) - integral(3.5) + integral(1.5))
    np.testing.assert_allclose(sample[:, :3].mean(axis=0), mass, atol=.0002)
    # The first cell overlaps an occluder at its edge despite a clear optical centroid.
    edge = .25
    clear_mass = scatter * (integral(front) - integral(edge))
    air_source = (3 / (16 * np.pi)) * sunlight * air * integral(front)
    np.testing.assert_allclose(clear_center[0, 0, :3] - baseline[0, 0, :3],
                               air_source + beam * clear_mass, atol=3e-7)
    sample = clear_center[:, 2]
    assert np.all((sample[:, 3] > 0) & (sample[:, 3] < edge))
    np.testing.assert_allclose(sample[:, :3].mean(axis=0, dtype=np.float64), scatter * integral(edge), atol=5e-7)
    # Eight half-metre crossings exhaust one light's budget across the three collects.
    budget_end = 4.
    sample = budget[:, 2]
    assert np.all((sample[:, 3] >= budget_end) & (sample[:, 3] <= far))
    np.testing.assert_allclose(sample[:, :3].mean(axis=0),
                               scatter * (integral(far) - integral(budget_end)), atol=2e-4)
    print("PASS clear optical centroid retains an occluded edge, and the refinement budget spans the whole ray")
    np.testing.assert_allclose(full[:, :2], np.broadcast_to(
        [[*(front_mass * incident), luma @ (fog * integral(front))],
         [*np.exp(-extinction * front), luma @ front_mass]], full[:, :2].shape), atol=3e-7, rtol=3e-6)
    np.testing.assert_array_equal(thin[:, 0, :3], 0)
    np.testing.assert_array_equal(thin[:, 1, 3], 0)
    np.testing.assert_array_equal(thin[:, 0, 3], full[:, 0, 3])
    np.testing.assert_array_equal(thin[:, 1, :3], full[:, 1, :3])

    def proposal_frequency(depths):
        intervals = np.searchsorted([front, window], depths, side="left")
        return np.bincount(intervals, minlength=3) / count

    sample = full[:, 2]
    expected_frequency = scales * proposal_frequency(baseline[:, 2, 3])
    # The reservoir partitions the stratified sequence across the merged fog and air cells.
    np.testing.assert_allclose(proposal_frequency(sample[:, 3]), expected_frequency / expected_frequency.sum(),
                               atol=.006, rtol=0)
    for cut in (front, window, 6, far):
        observed = np.mean(sample[:, :3] * (sample[:, 3:] <= cut), axis=0, dtype=np.float64)
        np.testing.assert_allclose(observed, scatter * integral(cut), atol=2e-4, rtol=0)
    window_mass = scatter * (integral(window) - integral(front))
    in_window = (sample[:, 3] > front) & (sample[:, 3] <= window)
    np.testing.assert_allclose(np.mean(sample[:, :3] * in_window[:, None], axis=0, dtype=np.float64),
                               window_mass, atol=7e-5, rtol=0)
    sample = thin[:, 2]
    assert np.all((sample[:, 3] > front) & (sample[:, 3] <= window))
    np.testing.assert_allclose(sample[:, :3].mean(axis=0, dtype=np.float64), window_mass, atol=5e-7, rtol=0)
    print("PASS finite camera fog M/W and SH; compensated three-span proposals and a depth-clipped thin lit slab")


def check_shadow_grid(probe):
    args = parameters()
    # Solve against all light-space grid planes in double precision, independent of the DDA.
    q = 2 * (np.arange(256) + .5) / 256 - 1
    planes = (.064 / args["worldToKilometers"]) * q / (1 - np.abs(q))
    paths, intervals, expected = [], [], []
    for origin in ((0, 0), (35, -47), (-30000, 70)):
        for slope in ((0, 1), (-1, 0), (.5, -.75), (0, 0)):
            for begin in (0, 2.67, 15.12):
                end = begin + 400
                crossings = [(planes - a) / b for a, b in zip(origin, slope) if b]
                forward = [t for axis in crossings for t in axis if begin < t < end]
                paths.append([*origin, *slope])
                intervals.append([begin, end, 0, 0])
                expected.append(min([end, *forward]))
    actual = probe.run("shadowGridExit", args, paths, intervals)[:, 0, 0]
    np.testing.assert_allclose(actual, expected, atol=.00008)
    print("PASS light-space cell exits for forward, reverse, diagonal, stationary and border rays")

    resolution, tile_size = 256, 8
    tiles = resolution // tile_size
    depth = np.full((2, resolution + tiles ** 2 // resolution, resolution, 2),
                    -np.finfo(np.float32).max, np.float32)
    depth[0, 100, 121, 0] = 1.
    depth[0, 110, 121, 1] = 1.
    depth[0, 136, 129, 0] = 1.
    base = depth[:, :resolution].reshape(2, tiles, tile_size, tiles, tile_size, 2)
    maxima = base.max(axis=(2, 4, 5)).reshape(2, -1, resolution)
    depth[:, resolution:] = maxima[..., None]
    texture = probe.device.create_texture(type=spy.TextureType.texture_2d_array,
                                          format=spy.Format.rg32_float,
                                          width=resolution, height=depth.shape[1], array_length=2,
                                          usage=spy.TextureUsage.shader_resource)
    for layer in range(len(depth)):
        texture.copy_from_numpy(depth[layer], layer=layer)
    paths = [[120.25, 130.25, row, 0] for row in (100.25, 110.25, 120.25)]
    paths.append([120.25, 130.25, 100.25, 8])
    paths.append([120.25, 130.25, 136.25, 0])
    actual = probe.run("sceneFogShadowSpan", args, paths, np.zeros_like(paths), shadow_depth=texture)[:, 0]
    np.testing.assert_allclose(actual[:, 3], 1, rtol=0, atol=1e-7)
    np.testing.assert_array_equal(actual[:2, 0], 0)
    assert np.all((actual[:2, 1] > 0) & (actual[:2, 1] <= actual[:2, 2]))
    np.testing.assert_array_equal(actual[2, :3], [0, 0, 1])
    np.testing.assert_array_equal(actual[3, :3], [0, 1, 1])
    # Only the distant tile contains a blocker. The first half is certified
    # in one refinement even though it crosses several native cells.
    np.testing.assert_allclose(actual[4, :3], [0, 0, .5], rtol=0, atol=1e-7)
    print("PASS production fog spans retain off-center opaque and glass taps despite clear center visibility")


def check_fog_light_support(probe):
    args = parameters(groundReference=[0, 0, 0], up=[0, 1, 0])
    starts, ends, reference = [], [], []
    planet = args["innerRadius"]
    for a, b in [([0, 80, 0], [55, 62, 0]), ([-100000, 50, 0], [100000, 50, 0]),
                 ([20000, 100, 0], [20000, 8000, 0]), ([1000, 90, 0], [1000, 90, 0])]:
        for radius in (0, .00465, .05):
            for elevation in (-.8, -.2, -.1, -.05, -.023, -.015, -.007, 0, .03):
                d = np.array([np.sqrt(1-elevation**2), elevation, 0])
                pts = np.linspace(a, b, 257) * args["worldToKilometers"]
                pts[:, 1] += planet + args["lowerDepth"]
                r = np.linalg.norm(pts, axis=1)
                mu = pts @ d / r
                limb = mu + np.maximum(1.e-6, np.sin(radius) * np.sqrt(1-mu**2))
                horizon = -np.sqrt(np.maximum(0, r*r - planet*planet)) / r
                reference.append(np.any(limb > horizon))
                starts.append([*a, elevation])
                ends.append([*b, radius])
    possible = probe.run("fogLightSupport", args, starts, ends)[:, 0, 0].astype(bool)
    assert possible[np.asarray(reference)].all()
    assert not possible[np.asarray(starts)[:, 3] == -.8].any()
    print("PASS finite sun/moon disks, local and long slant rays retain all illuminated points")


def check_optical_path_reservoir(probe):
    count = 4096
    pairs = np.zeros((2 * count, 4), np.float32)
    pairs[:count, 0] = 12815
    pairs[:count, 1] = np.arange(count)
    pairs[count:, 0] = np.arange(count)
    pairs[count:, 1] = 51
    weights = np.array([1., 2., 3., 4.], np.float32)
    draws = probe.run("opticalPathReservoir", parameters(), pairs, np.tile(weights, (len(pairs), 1)))[:, 0]
    for group in (draws[:count], draws[count:]):
        for column, expected in enumerate((np.full(4, .25), weights / weights.sum())):
            np.testing.assert_array_equal(np.unique(group[:64, column]), np.arange(4))
            frequency = np.bincount(group[:, column].astype(int), minlength=4) / count
            np.testing.assert_allclose(frequency, expected, rtol=0, atol=.035)
        np.testing.assert_allclose(group[:, 2:].mean(axis=0) / [1, 2], 1, rtol=0, atol=.15)
    print("PASS optical fog reservoir over two lobes and two bounces, with temporal and spatial sampling")


def check_fog_shadow_prefix(probe):
    length = 24.
    endpoints = np.array([0, .12, .5, 2.8, 5.2, 7.8, 10, 12.2, 18, 24])
    queries = np.column_stack((endpoints, np.minimum(endpoints, 6.1),
                               np.full(len(endpoints), .17), np.zeros(len(endpoints))))
    far = np.finfo(np.float32).max
    for case in ("clear", "cutout", "glass", "opening", "parallel", "border", "empty"):
        cells = np.zeros((12, 4), np.float32)
        cells[10] = [.13, .025, .001, length]
        cells[11, :3] = [.025, .012, .0008] if case != "empty" else 0.
        for light, rows in enumerate((cells[:5], cells[5:10])):
            rows[0, :2] = [2, -far] if case != "clear" else -far
            rows[1] = [-16, 16, 1, 0] if not light else [16, -16, .2, 0]
            rows[2, :3] = [4, 2, 1] if not light else [.2, .3, .45]
            rows[3, :3] = rows[2, :3]
            rows[4, :2] = [0, length]
            if case == "cutout":
                rows[4, :2] = [2.3, 17.3]
            if case == "glass":
                rows[0, :2] = [-far, 5]
                rows[3, :3] *= [.15, .8, .35]
            if case == "parallel":
                rows[1, 1] = rows[1, 0]
            if case == "opening":
                rows[0, 0] = far
                rows[4, :2] = [5.171, 5.239]  # The projected cell misses this opening.
            if case == "border":
                rows[0, 1] = far

        def integral_at(depth):
            extinction = cells[10, :3].astype(float)
            known, traced = np.zeros(3), np.zeros(3)
            for i in (0, 5):
                depth_bounds, view, light, exact, aperture = cells[i:i+5].astype(float)
                z = view[0]
                dz = view[1] - z
                threshold = max(depth_bounds[:2])
                cuts = [0., depth, *np.clip(aperture[:2], 0, depth)]
                if dz:
                    cuts.append(np.clip((threshold - z) / dz * length, 0, depth))
                cuts = np.unique(cuts)
                for a, b in zip(cuts[:-1], cuts[1:]):
                    mid = (a + b) / 2
                    height = z + dz * mid / length
                    kernel = cells[11, :3] * np.exp(-extinction * a) * -np.expm1(-extinction * (b-a)) / extinction
                    if height >= threshold:
                        known += kernel * light[:3]
                    elif aperture[0] <= mid < aperture[1]:
                        traced += kernel * exact[:3]
            return known, known + traced

        actual = probe.shadow_prefix(cells, queries, 32768)
        known, full = np.array([integral_at(d) for d in endpoints]).transpose(1, 0, 2)
        front = np.array([integral_at(d)[1] for d in queries[:, 1]])
        np.testing.assert_allclose(actual[0, :, 1, :3], known, rtol=2e-5, atol=5e-7)
        np.testing.assert_array_equal(np.ptp(actual[:, :, 1, :3], axis=0), 0)
        np.testing.assert_allclose(actual[:, :, 0, :3].mean(axis=0), full, rtol=0, atol=2.5e-4)
        np.testing.assert_allclose(actual[:, :, 2, :3].mean(axis=0), front + .17 * (full-front), rtol=0, atol=2.5e-4)
        assert (actual[:, :, :, :3] >= 0).all()
        if case == "clear":
            np.testing.assert_array_equal(np.ptp(actual[:, :, 0, :3], axis=0), 0)
        if case == "opening":
            assert full[-1].min() > 0 and actual[:, -1, 0, 0].max() > 0
        print(f"PASS {case}: resolved Beer prefix, RGB visibility, two-light selection and cloud composition")


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", choices=("vulkan", "cpu"), default="vulkan")
    parser.add_argument("--fog-shadow-only", action="store_true")
    parser.add_argument("--height-fog-only", action="store_true")
    options = parser.parse_args()
    control_only = options.fog_shadow_only or options.height_fog_only
    if options.device == "cpu" and not control_only:
        parser.error("The CPU backend supports --fog-shadow-only/--height-fog-only; other probes require Vulkan textures.")
    probe = Probe(getattr(spy.DeviceType, options.device), control_only)
    check_height_fog_samples(probe)
    if options.height_fog_only:
        return
    check_fog_shadow_prefix(probe)
    if options.fog_shadow_only:
        return
    optical = [[8, 8, .5, 0], [8, 8, .5, 0], [8, 0, .5, 0], [8, 8, .5, 0]]
    rays = [[0, 0, 0, 0], [64, 0, 0, 0], [0, 0, 200, 0], [0, 0, 2048, 0]]
    fog = probe.run("fogSky", parameters(), optical, rays)[:, 0]
    np.testing.assert_allclose(fog[:, 0], [1, 1, np.exp(-8), 1], rtol=1e-5)
    np.testing.assert_allclose(fog[:, 1], np.exp([-4, -4, -8, -4]), rtol=1e-5)
    np.testing.assert_array_equal(fog[:3, 2], np.ones(3))
    assert fog[3, 2] == 0
    print("PASS fog sky angular transport, absorption, and world-space radiance across the cache boundary")
    origins = [[0, y, 0, 10000] for y in (0, 3000, 3000, 3000)]
    directions = [[0, 1, 0, 1], [0, 1, 0, 1], [0, -1, 0, 1], [0, 1, 0, -1]]
    support = probe.run("cloudShadowSupport", parameters(), origins, directions)[:, 0, :2]
    np.testing.assert_allclose(support, [[0, 2000], [0, 0], [1000, 10000], [0, 10000]], atol=.01)
    print("PASS finite daylight cloud-shadow support and inward-directed light")
    count = 8192
    quantiles = (np.arange(count) + .5) / count
    for extinction, scattering in (([.08, .04, .01], [.05, .01, .008]), ([.2, .001, .0001], [.1, 0, .00005])):
        origins = np.tile([*extinction, 40], (count, 1))
        directions = np.column_stack((np.tile(scattering, (count, 1)), quantiles))
        sample = probe.run("waterOpticalSample", parameters(), origins, directions)[:, 0]
        assert np.all(np.diff(sample[:, 3]) >= 0)
        for end in (0, 2, 15, 40):
            expected = -np.expm1(-np.asarray(extinction) * end) * scattering / extinction
            measured = np.mean(sample[:, :3] * (sample[:, 3:] < end), axis=0, dtype=np.float64)
            np.testing.assert_allclose(measured, expected, atol=3e-4)
    print("PASS sampled RGB water transport at four foreground/background endpoints")
    check_camera_fog_column(probe)
    check_shadow_grid(probe)
    check_fog_light_support(probe)
    check_optical_path_reservoir(probe)
    origins = [[2000, 64, -3000, end] for end in (16, 1e8, 1e8, 1e8)]
    origins.append([2000, 5000, -3000, 1e8])
    rays = [[1, 0, 0, 0], [1, 0, 0, 0], [0, 1, 0, 0], [0, -1, 0, 0], [0, 1, 0, 0]]
    intervals = probe.run("weatherIntervals", parameters(), origins, rays)[:, 0]
    np.testing.assert_array_equal(intervals[:4, 0], 0)
    np.testing.assert_array_equal(intervals[:4, 2], 1)
    assert intervals[0, 1] == 16 and intervals[1, 1] > 100_000
    np.testing.assert_allclose(intervals[2:4, 1], [2000 - 64, 12001], atol=1)
    assert intervals[4, 2] == 0
    print("PASS weather layer clips at terrain, cloudward exit and deep-air boundary; long horizon rays exceed calibration distance")
    check_weather_intervals(probe)
    # Both view segments are far shorter than the first atmospheric quadrature cell.
    # Only the first lies under the roof. Diffuse sky light still reaches both.
    origins = [[0, 80, 0, 16], [64, 80, 0, 16]]
    rays = [[1, 0, 0, .5]] * 2
    sky = probe.texture2d(np.full((2, 2, 4), .2, np.float32))
    clear_table = probe.bindings["Scattering"]
    probe.bindings["Scattering"] = sky.descriptor_handle_ro
    clear = probe.run("integrate", parameters(), origins, rays)
    shadow = probe.run("underRoof", parameters(), origins, rays)
    np.testing.assert_array_equal(shadow[:, 1], clear[:, 1])
    np.testing.assert_array_equal(shadow[1], clear[1])
    assert np.all((shadow[0, 0, :3] > 0) & (shadow[0, 0, :3] < clear[0, 0, :3]))
    probe.bindings["Scattering"] = clear_table
    dark = probe.run("underRoof", parameters(), origins, rays)
    np.testing.assert_array_equal(dark[0, 0, :3], 0)
    print("PASS terrain shadow gates single scattering within the visible segment and preserves diffuse sky and extinction")
    lengths = np.array([1, 2, 3, 5, 6, 8, 10, 13, 16])
    sigma = np.array([.004, .007, .013])
    args = parameters(rayleighHeight=1e20, mieHeight=1e20, mieExtinction=0, rayleighExtinction=list(sigma * 1000))
    origins = [[0, 80, 0, end] for end in lengths]
    shadow = probe.run("crossedShadow", args, origins, [[1, 0, 0, .37]] * len(origins))
    expected = np.zeros((len(lengths), 3))
    for start, stop, light in ((0, 2, 1), (2, 6, .25), (6, 10, .75), (10, 16, 1)):
        depth = np.clip(lengths - start, 0, stop - start)[:, None]
        expected += light * np.exp(-sigma * start) * -np.expm1(-sigma * depth)
    expected *= (3 / (16 * np.pi)) * np.array([1, 2, 3])
    for signal in (0, 2):
        np.testing.assert_allclose(shadow[:, signal, :3], expected, rtol=4e-5, atol=2e-7)
    print("PASS Beer-weighted two-stratum cloud shadows across clipped and split air segments")
    intervals = np.array([[13292.854, 51125.395], [4645.4365, 30093.865], [0, 51125.395]], np.float32)
    inputs = np.pad(intervals, ((0, 0), (0, 2)))
    boundaries = probe.run("airGridEndpoints", parameters(), inputs, np.zeros_like(inputs))[:, 0]
    np.testing.assert_array_equal(boundaries[:, 0], intervals[:, 0])
    assert np.all(boundaries[:, 1] < intervals[:, 1])
    np.testing.assert_array_equal(boundaries[:, 2], intervals[:, 1])
    np.testing.assert_array_equal(boundaries[:, 3], intervals[:, 1])
    print("PASS exact terminal air-grid endpoints, including subtraction roundoff")

    origins, directions = [], []
    for height in (-11999, -500, 0, 76, 800, 50000, 99999, 100000, 100001, 200000):
        for angle in (-90, -30, -4, -.1, 0, .1, 4, 30, 90):
            ray = [np.cos(np.radians(angle)), np.sin(np.radians(angle)), 0]
            origins.append([2250, height + 63, -3170, 2e6])
            directions.append([*ray, .3765])
    origins = np.asarray(origins)
    directions = np.asarray(directions)
    maximum_error = 0
    for permutation in ([0, 1, 2], [1, 2, 0], [2, 0, 1]):
        for scale in (.0001, .001, .01):
            factor = .001 / scale
            args = parameters(worldToKilometers=scale)
            args["up"] = np.asarray(args["up"])[permutation].tolist()
            args["groundReference"] = (np.asarray(args["groundReference"])[permutation] * factor).tolist()
            values = origins.copy()
            values[:, :3] = values[:, permutation] * factor
            values[:, 3] *= factor
            rays = directions.copy()
            rays[:, :3] = rays[:, permutation]
            actual = probe.run("intervals", args, values, rays)[:, 0, :2]
            # Compare the public float inputs to an independent double-precision
            # sphere. Intersections near a tangent are ill-conditioned: a few
            # millimetres of float32 height roundoff move the root by metres.
            values = values.astype(np.float32).astype(np.float64)
            rays = rays.astype(np.float32).astype(np.float64)
            expected = np.asarray([shell_reference(args, a[:3], b[:3]) for a, b in zip(values, rays)])
            center = np.asarray(args["groundReference"], np.float32).astype(np.float64) - (
                args["innerRadius"] + args["lowerDepth"]) / float(np.float32(scale)) * np.asarray(args["up"])
            normalized = rays[:, :3] / np.linalg.norm(rays[:, :3], axis=1, keepdims=True)
            endpoints = values[:, None, :3] - center + expected[..., None] * normalized[:, None, :]
            slope = np.abs(np.sum(endpoints * normalized[:, None, :], axis=-1)
                           / np.linalg.norm(endpoints, axis=-1))
            # Two metres on ordinary rays, plus a 3 cm radial roundoff budget
            # divided by the sphere intersection's radial derivative.
            bound = factor * (2 + .03 / np.maximum(slope, 1e-6))
            assert np.all(abs(actual - expected) <= bound), (actual, expected, bound)
            assert np.isfinite(actual).all() and np.all(actual[:, 1] >= actual[:, 0])
            maximum_error = max(maximum_error, float(np.max(abs(actual - expected)) / factor))
    print(f"PASS 810 rotated/scaled atmosphere-shell intersections; maximum world-metre error {maximum_error:.4g}")

    selected_origins, selected_rays = [], []
    for height in (76, 800, 50000, 200000):
        for angle in (-90, -30, 0, 30, 90):
            for distance in (0, 1, 900, 10000, 96000, 500000):
                for split in (0, .0137, .3765, .5, .9731, 1):
                    selected_origins.append([2000, height + 63, -3000, distance])
                    selected_rays.append([np.cos(np.radians(angle)), np.sin(np.radians(angle)), 0, split])
    selected_origins = np.asarray(selected_origins)
    selected_rays = np.asarray(selected_rays)
    unit = parameters(rayleighExtinction=[0, 0, 0], mieExtinction=0)
    actual = probe.run("integrate", unit, selected_origins, selected_rays)
    assert np.isfinite(actual).all()
    np.testing.assert_array_equal(actual[:, [0, 2], :3], 0)
    np.testing.assert_array_equal(actual[:, [1, 3, 4], :3], 1)
    print(f"PASS {len(actual)} transparent-air RTE and prefix/tail cases")

    constant = parameters(rayleighHeight=1e20, mieHeight=1e20, mieExtinction=0)
    actual = probe.run("integrate", constant, selected_origins, selected_rays)
    interval = probe.run("intervals", constant, selected_origins, selected_rays)[:, 0, :2]
    length = np.maximum(0, np.minimum(interval[:, 1], selected_origins[:, 3]) - interval[:, 0])
    sigma = np.asarray(constant["rayleighExtinction"]) * constant["worldToKilometers"]
    transmission = np.exp(-sigma[None, :] * length[:, None])
    phase = 3 / (16 * np.pi) * (1 + selected_rays[:, 1] ** 2)
    radiance = (1 - transmission) * phase[:, None] * [1, 2, 3]
    np.testing.assert_allclose(actual[:, 0, :3], radiance, rtol=3e-5, atol=2e-6)
    np.testing.assert_allclose(actual[:, 1, :3], transmission, rtol=3e-5, atol=2e-6)
    np.testing.assert_allclose(actual[:, 2, :3], actual[:, 0, :3], rtol=3e-5, atol=2e-6)
    np.testing.assert_allclose(actual[:, 3, :3], actual[:, 1, :3], rtol=3e-5, atol=2e-6)
    np.testing.assert_allclose(actual[:, 4, :3], actual[:, 1, :3], rtol=3e-5, atol=2e-6)
    print(f"PASS {len(actual)} constant-coefficient analytic RTE and fixed-prefix integrals")

    absorber = np.array([2e-6, 4e-6, 8e-6])
    actual = probe.run("integrate", constant, selected_origins, selected_rays, absorber)
    material_transmission = np.exp(-absorber * selected_origins[:, 3, None])
    np.testing.assert_allclose(actual[:, 4, :3], material_transmission, rtol=4e-5, atol=2e-6)
    print(f"PASS {len(actual)} material-interior rays exclude atmospheric extinction")

    exponential = parameters()
    probe.bake_transmission(exponential)
    # A vertical ray to space at sea level has a known per-channel column density.
    vertical = probe.run("integrate", exponential, [[2000, 63, -3000, 200000]], [[0, 1, 0, .5]])
    thickness = exponential["atmosphereHeight"] - exponential["lowerDepth"]
    rayleigh, mie = exponential["rayleighHeight"], exponential["mieHeight"]
    tau = (np.array(exponential["rayleighExtinction"]) * rayleigh * -np.expm1(-thickness / rayleigh)
           + exponential["mieExtinction"] * mie * -np.expm1(-thickness / mie))
    np.testing.assert_allclose(vertical[0, 4, :3], np.exp(-tau), atol=4e-4)
    # Compare the full RGB transmission at the player's height with ray quadrature
    # at both noon and dusk, including a ray that crosses its closest approach.
    angles = np.radians([85., 30., 5., 1., 0., -1.])
    directions = np.column_stack((np.cos(angles), np.sin(angles), np.zeros_like(angles), np.full_like(angles, .5)))
    origins = np.tile([2000., 7000., -3000., 2e6], (len(angles), 1))
    actual = probe.run("integrate", exponential, origins, directions)[:, 4, :3]
    heights = (origins[:, 1] - 63.) * exponential["worldToKilometers"]
    r = exponential["innerRadius"] + exponential["lowerDepth"] + heights
    distance = np.array([shell_reference(exponential, o[:3], d[:3])[1]
                         for o, d in zip(origins, directions)]) * exponential["worldToKilometers"]
    nodes, weights = np.polynomial.legendre.leggauss(128)
    t = .5 * distance[:, None] * (1. + nodes)
    alt = np.sqrt(r[:, None]**2 + t * (2 * r[:, None] * np.sin(angles[:, None]) + t))
    alt -= exponential["innerRadius"] + exponential["lowerDepth"]
    rayleigh = (np.exp(-alt / exponential["rayleighHeight"]) @ weights) * .5 * distance
    mie = (np.exp(-alt / exponential["mieHeight"]) @ weights) * .5 * distance
    expected = np.exp(-rayleigh[:, None] * exponential["rayleighExtinction"]
                      - mie[:, None] * exponential["mieExtinction"])
    np.testing.assert_allclose(actual, expected, atol=.002)
    print("PASS sea-level and high-altitude RGB solar transmission against quadrature")
    actual = probe.run("integrate", exponential, selected_origins, selected_rays)
    np.testing.assert_allclose(actual[:, 2, :3], actual[:, 0, :3], rtol=5e-5, atol=3e-6)
    np.testing.assert_allclose(actual[:, 3, :3], actual[:, 1, :3], rtol=5e-5, atol=3e-6)
    np.testing.assert_allclose(actual[:, 4, :3], actual[:, 1, :3], rtol=5e-5, atol=3e-6)
    print(f"PASS {len(actual)} exponential-density prefix/tail and standalone-transmission matches")

    rays = [[1, 0, 0, .001], [1, 0, 0, .5]]
    origins = [[2000, 63, -3000, 200000]] * 2
    conservative = parameters(mieAlbedo=1.)
    for light in conservative["lights"]:
        light["irradiance"] = [0., 0., 0.]
    probe.bake_transmission(conservative)
    exterior = np.array([.6, .8, 1.])
    dark = probe.run("integrate", conservative, origins, rays)
    lit = probe.run("integrate", conservative, origins, rays, diffuse_boundary=exterior)
    for source, transmission in [(0, 1), (2, 3)]:
        np.testing.assert_allclose(dark[:, source, :3], 0., atol=2e-6)
        observed = lit[:, source, :3] + lit[:, transmission, :3] * exterior
        np.testing.assert_allclose(observed, np.broadcast_to(exterior, observed.shape), atol=3e-5)
        np.testing.assert_allclose(lit[:, transmission, :3], dark[:, 4, :3], atol=3e-5)
    print("PASS diffuse exterior illumination preserves equilibrium and RGB optical depth across segment splits")


if __name__ == "__main__":
    main()

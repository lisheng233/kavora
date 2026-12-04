# SPDX-License-Identifier: MIT
"""Check water optical plane keys and the mirror/Snell inverse on Slang CPU or Vulkan."""
import argparse
from pathlib import Path

import numpy as np
import slangpy as spy


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def dispatch_raw(device, shader, entry, cases):
    data = np.ascontiguousarray(cases, dtype=np.float32).reshape(-1, 4)
    inputs = device.create_buffer(usage=spy.BufferUsage.shader_resource, struct_size=16, data=data)
    output = device.create_buffer(element_count=2 * len(cases), struct_size=16, usage=spy.BufferUsage.unordered_access)
    kernel = device.create_compute_kernel(device.link_program([shader], [shader.entry_point(entry)]))
    kernel.dispatch(thread_count=[len(cases), 1, 1], vars={"inputs": inputs, "output": output})
    return output.to_numpy().view(np.float32).reshape(len(cases), 2, 4)


def dispatch(device, shader, entry, cases):
    result = dispatch_raw(device, shader, entry, cases)
    return [row[0].reshape(2, 2)[:int(row[1, 0])] for row in result]


def check_planes(device, shader):
    # Native water fixture. Neighbouring samples of this horizontal triangle
    # previously acquired different 32-bit keys through barycentric rounding.
    level = np.float32(62.88788986206055)
    def key(height):
        return int(np.float32(height if height != 0 else 0).view(np.uint32)) ^ 0x80000000

    cases, expected = [], []
    def add(transform, vertices, height, bary=(.3, .2), z_up=False, zero=0.):
        cases.append([*transform, *[[*v, 0.] for v in vertices], [*bary, float(z_up), zero]])
        expected.append(0 if height is None else key(height))

    transform = np.eye(3, 4, dtype=np.float32)
    def patch(h):
        return np.array([[0, h, 0], [1, h, 0], [0, h, 1]], np.float32)
    grid = np.random.default_rng(67).integers(0, 65536, (128, 2))
    for uv in grid:
        if uv.sum() > 65535:
            uv = 65535 - uv
        add(transform, patch(level), level, uv / 65535.)
    upper = np.nextafter(level, np.float32(np.inf))
    add(transform, patch(upper), upper)
    add(transform, patch(np.nextafter(upper, np.float32(np.inf))), np.nextafter(upper, np.float32(np.inf)))
    slope = patch(level)
    slope[1, 1] = upper
    add(transform, slope, None)

    # Same height across independently translated columns and a local Y offset.
    for chunk in (-16, 0, 16):
        placed = transform.copy()
        placed[:, 3] = [chunk, 48., 16.]
        add(placed, patch(level - 48.), level)
    # The native model's horizontal axis need not be its object-space Y axis.
    rotated = np.array([[1, 0, 0, 8], [2, -1, 1, 32], [0, 0, 1, 16]], np.float32)
    triangle = np.array([[0, 2, 0], [1, 4, 0], [0, 3, 1]], np.float32)
    add(rotated, triangle, 30.)
    add(rotated[[0, 2, 1]], triangle, 30., z_up=True, zero=-0.)
    add(transform, patch(0.), 0., zero=-0.)

    result = dispatch_raw(device, shader, "planes", cases)[:, 0].view(np.uint32)
    np.testing.assert_array_equal(result[:, 0], np.asarray(expected, np.uint32))
    np.testing.assert_array_equal(result[:, 2], key(0.))
    assert np.count_nonzero(result[:len(grid), 1] != key(level)) > 0


def check_cutout_domain(device, shader):
    projection = np.array([[.73, 0, .27, 0], [0, 1.28, -.13, 0],
                           [0, 0, 1.00005, -.05], [0, 0, 1, 0]])
    width, height = 1600, 900
    resolution = np.array([width, height])
    pixel_to_ndc = np.array([2 / width, -2 / height])
    center = np.array([.2, -.3])
    dx, dy = np.array([[.83, .31], [.52, 1.17]])

    def cases(camera, phases, taps, size=resolution, temporal=False):
        count = len(phases)
        data = np.zeros((count, 15, 4), dtype=np.float32)
        data[:, :4] = camera
        jittered = np.broadcast_to(camera, (count, 4, 4)).copy()
        # These are ray offsets. The camera moves projected geometry the other way.
        jittered[:, :2] -= (phases * pixel_to_ndc)[:, :, None] * camera[3]
        data[:, 4:8] = jittered
        data[:, 8:12] = np.linalg.inv(jittered)
        data[:, 12, :2] = size
        data[:, 12, 2] = taps
        data[:, 12, 3] = temporal
        data[:, 13, :2] = center + phases[:, :1] * dx + phases[:, 1:] * dy
        data[:, 13, 2:] = dx
        data[:, 14, :2] = dy
        return data

    phases = np.array([[0., 0.], [.249, -.385], [-.493, .472]])
    reverse_z = projection.copy()
    reverse_z[2] = projection[3] - projection[2]
    right_handed = projection * np.array([1, 1, -1, 1])
    for camera in (projection, reverse_z, right_handed):
        rows = cases(camera, phases, [0, 3, 5])
        result = dispatch_raw(device, shader, "cutoutDomain", rows)
        np.testing.assert_array_equal(result[:, 0, 2], 1.0)
        np.testing.assert_array_equal(result[0, 0, :2], 0.0)
        np.testing.assert_array_equal(result[0, 1, 2:], [1 / 16, 5 / 16])
        np.testing.assert_allclose(result[:, 0, :2], phases, atol=4e-5, rtol=0)
        np.testing.assert_allclose(result[:, 1, :2], np.tile(center, (len(phases), 1)), atol=5e-5, rtol=0)
        # Verify the recovered offset also applies to an off-center camera ray.
        sample_ndc = np.array([-.42, .34, .5, 1.])
        clip = (rows[:, 8:12] @ sample_ndc) @ camera.T
        offset = (clip[:, :2] / clip[:, 3:] - sample_ndc[:2]) / pixel_to_ndc
        np.testing.assert_allclose(result[:, 0, :2], offset, atol=6e-5, rtol=0)

    invalid = np.concatenate([cases(projection, np.array([[.52, 0.]]), [0]),
                              cases(projection, phases[:1], [0], size=[0, height]),
                              cases(projection, phases[:1], [0])])
    invalid[-1, 8:12] = 0
    result = dispatch_raw(device, shader, "cutoutDomain", invalid)
    np.testing.assert_array_equal(result[:, 0, 2], 0.0)

    # Averaging independent phases covers one square even for sheared texture coordinates.
    grid = (np.arange(64) + .5) / 64 - .5
    phase_grid = np.stack(np.meshgrid(grid, grid), axis=-1).reshape(-1, 2)

    def radical_inverse(index, base):
        result, place = 0., 1.
        while index:
            place /= base
            index, digit = divmod(index, base)
            result += digit * place
        return result

    # Runtime's default 64 phases, expressed as ray offsets.
    halton = .5 - np.array([[radical_inverse(i, 2), radical_inverse(i, 3)] for i in range(1, 65)])
    for phases, temporal, tolerance in ((phase_grid, False, .009), (phase_grid, True, .009),
                                        (halton, False, .015), (halton, True, .015)):
        taps = np.tile(np.arange(8), len(phases))
        ray_offsets = np.repeat(phases, 8, axis=0)
        result = dispatch_raw(device, shader, "cutoutDomain",
                              cases(projection, ray_offsets, taps, temporal=temporal))
        offsets = result[:, 1, 2:]
        assert ((offsets >= -.5) & (offsets <= .5)).all()
        if temporal:
            assert np.abs(offsets - ray_offsets).max() < 3/16 + 4e-5
            interior = np.abs(phases).max(axis=1) <= .5 - 3/16
            np.testing.assert_allclose(offsets.reshape(-1, 8, 2)[interior].mean(axis=1),
                                       phases[interior], atol=4e-5, rtol=0)
        np.testing.assert_allclose(result[:, 1, :2], np.tile(center, (len(taps), 1)), atol=5e-5, rtol=0)
        uv = result[:, 1, :2] + offsets[:, :1] * dx + offsets[:, 1:] * dy
        for plane, edge, expected in (([1., 0.], .35, .15), ([0., 1.], .35, .15), ([1., 1.], .4, .18)):
            uv_normal = np.linalg.solve(np.stack([dx, dy]), plane)
            fraction = np.mean((uv - center) @ uv_normal > edge)
            assert abs(fraction - expected) < tolerance, (plane, fraction)


def check(device):
    shader = device.load_module(str(HERE / "water_optical_cell.comp.slang"))
    check_planes(device, shader)
    check_cutout_domain(device, shader)
    # A visible leaf can cover just one tap. Background taps must not vote on
    # its optical owner. Empty coverage, a zero-weight tap or a tie cannot win.
    coverage = [
        ([.8, .6, 1, 1], True), ([.8, .6, 1, 14], False),
        ([.5, .5, 15, 3], False), ([.5, .5, 15, 7], True),
        ([0, 0, 8, 8], False), ([.2, .4, 0, 15], False),
    ]
    observed = dispatch_raw(device, shader, "coverage", [row for row, _ in coverage])[:, 0, 0]
    np.testing.assert_array_equal(observed, [expected for _, expected in coverage])
    # Only compatible cloud observations bound the extinction moment. Foreground
    # geometry, empty coverage and a separated cloud layer cannot validate it.
    cloud_depths = [
        ([650., 1., 3, 0], True), ([650., 1., 1, 0], False),
        ([3201., 2., 4, 0], True), ([3204., 2., 4, 0], False), ([900., 1., 0, 0], False),
    ]
    observed = dispatch_raw(device, shader, "cloudDepth", [row for row, _ in cloud_depths])[:, 0, 0]
    np.testing.assert_array_equal(observed, [expected for _, expected in cloud_depths])
    grid = [(0, 0), (1, 0), (0, 1), (1, 1)]
    # The two folded solutions intersect the same target with different screen histories.
    mappings = [
        (lambda u, v: (u - .25, v - .75), [(.25, .75)]),
        (lambda u, v: (u + v - 1, u * v - .1875), [(.25, .75), (.75, .25)]),
        (lambda u, v: (u + v - 1, u * v - .25), [(.5, .5)]),
        (lambda u, v: (u + v - .80001, u * v - .000008), [(.00001, .8), (.8, .00001)]),
        (lambda u, v: (u + 1, v - .5), []),
        (lambda u, v: (u - .5, 2 * (u - .5)), []),
        (lambda u, v: (u - 1, v - .5), []),
        (lambda u, v: (u, v - .5), [(0, .5)]),
    ]
    cases = [[[x, y, 0, 0] for x, y in (field(u, v) for u, v in grid)] for field, _ in mappings]
    for found, (_, expect) in zip(dispatch(device, shader, "bilinear", cases), mappings):
        assert len(found) == len(expect), (found, expect)
        if expect:
            np.testing.assert_allclose(found[np.argsort(found[:, 0])], expect, atol=2e-6, rtol=0)
    folded = np.array([cases[1], cases[1]])
    folded[:, 0, 2:] = [[.9, .1], [.1, .9]]
    ordered = dispatch(device, shader, "bilinear", folded)
    np.testing.assert_allclose([roots[0] for roots in ordered], [[.75, .25], [.25, .75]], atol=2e-6)

    # Fix a target using the actual mirror or Snell law. At the desired coordinate
    # its required normal is parallel to the interpolated interface normal.
    desired = np.array([.37, .72])
    corners = np.array([[-.05, 1, .03], [.04, 1, .01], [-.03, 1, -.07], [.06, 1, -.09]])
    corners /= np.linalg.norm(corners, axis=1)[:, None]
    weights = [(u * desired[0] + (1-u) * (1-desired[0])) *
               (v * desired[1] + (1-v) * (1-desired[1])) for u, v in grid]
    normal = weights @ corners
    normal /= np.linalg.norm(normal)
    incident = np.array([.8, -.6, 0])
    cosine = incident @ normal
    cases = []
    for eta in (1., 1./1.33):
        if eta == 1:
            outgoing = incident - 2 * cosine * normal
        else:
            outgoing = eta * incident - (eta * cosine + np.sqrt(1-eta**2 * (1-cosine**2))) * normal
        required = eta * incident - outgoing
        for z_up in (False, True):
            orientation = [0, 2, 1] if z_up else [0, 1, 2]
            rows = [list(vec[orientation]) + [0.] for vec in (*corners, required, np.zeros(3), np.zeros(3))]
            cases.append(rows + [[*desired, float(z_up), 0.]])
    for found in dispatch(device, shader, "optical", cases):
        assert len(found) == 1, found
        np.testing.assert_allclose(found[0], desired, atol=2e-5, rtol=0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", choices=["cpu", "vulkan"], default="cpu")
    options = parser.parse_args()
    target = getattr(spy.DeviceType, options.device)
    check(spy.Device(type=target, compiler_options={"include_paths": [str(SHADERS)]}))
    print("PASS: water plane keys, mirror/Snell roots and a phase-averaged cutout pixel domain")

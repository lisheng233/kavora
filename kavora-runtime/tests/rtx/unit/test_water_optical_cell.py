# SPDX-License-Identifier: MIT
"""Check the production water mirror/Snell cell inverse on the Slang CPU or Vulkan backend."""
import argparse
from pathlib import Path

import numpy as np
import slangpy as spy


HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def dispatch(device, shader, entry, cases):
    data = np.ascontiguousarray(cases, dtype=np.float32).reshape(-1, 4)
    inputs = device.create_buffer(usage=spy.BufferUsage.shader_resource, struct_size=16, data=data)
    output = device.create_buffer(element_count=2 * len(cases), struct_size=16, usage=spy.BufferUsage.unordered_access)
    kernel = device.create_compute_kernel(device.link_program([shader], [shader.entry_point(entry)]))
    kernel.dispatch(thread_count=[len(cases), 1, 1], vars={"inputs": inputs, "output": output})
    result = output.to_numpy().view(np.float32).reshape(len(cases), 2, 4)
    return [row[0].reshape(2, 2)[:int(row[1, 0])] for row in result]


def check(device):
    shader = device.load_module(str(HERE / "water_optical_cell.comp.slang"))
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
    print("PASS: affine, folded, repeated, singular and boundary roots, reflected/refracted normals on both up axes")

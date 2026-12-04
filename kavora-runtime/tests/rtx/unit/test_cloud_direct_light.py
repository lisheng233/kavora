# SPDX-FileCopyrightText: Copyright (c) 2026 Kavora contributors
# SPDX-License-Identifier: MIT
"""Verify the shared quadratic cloud-light integral and finite visibility rays."""
import numpy as np
import slangpy as spy

from test_cloud_transport import OPTIONS, Probe, cloud_parameters, uniform_cloud_textures


def low_tau(thickness, start, length, steps, extinction):
    centers = (np.arange(steps) + 0.5) / steps
    altitude = (start + length * centers**2) / thickness
    t = np.clip((altitude - 0.1) / 0.4, 0, 1)
    density = 0.1 + 0.9 * t * t * (3 - 2 * t)
    return length * extinction * np.dot(density, 2 * centers / steps)


def check_shadow_map(probe, textures):
    lights = [
        {"directionToLight": [0.6, 0.8, 0], "irradiance": [1, 1, 1], "hasRadianceProfile": 1, "angularRadius": .005},
        {"directionToLight": [0, 1, 0], "irradiance": [.1, .1, .1], "hasRadianceProfile": 1, "angularRadius": .005},
    ]
    args = cloud_parameters(baseHeight=400, thickness=1500, extinction=0, highExtinction=.004,
                            highBaseHeight=2600, highThickness=150, wetness=1, lights=lights)
    receivers = [
        [0, 0, 0, 10000], [60, 80, 0, 10000], [0, 0, 0, 10000],
        [0, 0, 0, 2680], [0, 2670, 0, 10000], [0, 2900, 0, 10000],
        [0, 0, 4500, 10000], [0, 0, 4000, 10000],
        [0, 0, 0, 10000],
    ]
    rays = [[.6, .8, 0, 0]] * 2 + [[0, 1, 0, 1]] * 6 + [[.004, np.sqrt(1 - .004**2), 0, 1]]
    result = probe.run("shadowCoordinates", receivers, rays, args)
    np.testing.assert_allclose(result[:3], [[.5, .5, 0, 1], [.5, .5, 0, 1], [.5, .5, 1, 1]], atol=1e-6)
    np.testing.assert_array_equal(result[3:7, 3], 0)
    assert 0 < result[7, 3] < 1
    np.testing.assert_allclose(result[8], result[2], atol=1e-6)

    # A distant light with a large cone stays on the ray integral.
    args["lights"][0]["angularRadius"] = .03
    args["shadowBeams"][0][3] = -1
    np.testing.assert_array_equal(probe.run("shadowCoordinates", receivers[:1], rays[:1], args)[0], 0)
    texels = [[128, 128, 1, 0], [14, 231, 1, 0], [128, 128, 0, 0]]
    actual = probe.run("shadowTexels", texels, clouds=args, textures=textures)
    expected = np.repeat([[np.exp(-.6)], [np.exp(-.6)], [1]], 4, axis=1)
    np.testing.assert_allclose(actual, expected, atol=2e-6)
    # Straddle the 18-sample column with the same vertical density profile.
    # Only 4 cm of extinction can change, including at the budget boundary.
    edge = [probe.run("shadowTexels", texels[:1], clouds=args | {
        "thickness": 12500. + delta, "extinction": .0001, "highExtinction": 0
    }, textures=textures)[0, 1] for delta in (-.02, .02)]
    assert 0 < edge[1] <= edge[0] < 1
    assert edge[0] - edge[1] <= .0001 * .04 + 3e-7
    args["extinction"] = .002
    # Half the footprint sees both decks clear, half sees both opaque.
    # The joint transmission is .5 where multiplying the means would give .25.
    knots = np.tile(np.array([.5, .5, .3, .2], np.float32), (2, 2, 2, 1))
    shadow = probe.device.create_texture(type=spy.TextureType.texture_2d_array, format=spy.Format.rgba32_float,
        width=2, height=2, array_length=2, usage=spy.TextureUsage.shader_resource)
    for layer, pixels in enumerate(knots):
        shadow.copy_from_numpy(pixels, layer=layer)
    shadow_view = shadow.create_view(sampler=probe.device.create_sampler())
    heights = [0, 800, 2000, 2675, 2750, 10000]
    samples = probe.run("shadowBeam", [[0, height, 0, 1] for height in heights],
        [[140, 0, 0, 0]] * len(heights), args, {"Shadow": shadow_view})
    np.testing.assert_allclose(samples[:, 0], [.5, .5, .5, .75, 1, 1], atol=2e-6)
    # At twilight a ray can cross both arms of a high cloud without hitting ground.
    args["shadowBeams"][1] = [1, 0, 0, .005]
    knots[1, ...] = [.5, .5, .5, .25]
    shadow.copy_from_numpy(knots[1], layer=1)
    limb = [[x, 2675, 0, 1] for x in (-60000, 0, 60000)]
    samples = probe.run("shadowBeam", limb, [[90, 0, 0, 0]] * len(limb), args, {"Shadow": shadow_view})
    np.testing.assert_allclose(samples[:, 0], [.25, .5, 1], atol=2e-6)
    print("PASS cloud shadow map: parallel receivers, finite segments, both lights, edge and Beer transmission")


def main():
    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options=OPTIONS)
    probe = Probe(device)
    textures = uniform_cloud_textures(device)
    args = cloud_parameters(baseHeight=400, thickness=1500, extinction=0.002,
                            highBaseHeight=2600, highThickness=150, highExtinction=0.004, wetness=1)
    rays = [[0, 0, 0, limit] for limit in (390, 550, 1900, 2680, 4000)]
    rays.extend([[0, 1600, 0, 180], [0, 2670, 0, 20], [0, 2850, 0, 2000]])
    directions = [[0, 1, 0, 0]] * len(rays)
    cases = [(0, 0, 0), (0, 150, 0), (0, 1500, 0), (0, 1500, 80),
             (0, 1500, 150), (1200, 180, 0), (0, 0, 20), (0, 0, 0)]
    for budget in (1, 3, 6, 16):
        args["lightSteps"] = budget
        expected = np.array([[low_tau(1500, start, low, min(budget, 6), .002), high * .004]
                             for start, low, high in cases])
        actual = probe.run("shortLightDepth", rays, directions, args, textures)
        np.testing.assert_allclose(actual[:, :2], expected, atol=2e-4, rtol=0)
        visibility = probe.run("visibility", rays, directions, args, textures)[:, 0]
        np.testing.assert_allclose(visibility, np.exp(-expected.sum(axis=1)), atol=2e-4, rtol=0)

    # A finite grazing ray clips the homogeneous upper shell; an unbounded
    # ray covers only two deck thicknesses at Revelation's grazing-angle cap.
    args["extinction"] = 0
    grazing = [[0, 2670, 0, distance] for distance in (0, 17, 299, 300, 1e6)]
    actual = probe.run("shortLightDepth", grazing, [[1, 0, 0, 0]] * len(grazing), args, textures)
    np.testing.assert_array_equal(actual[:, 0], 0)
    np.testing.assert_allclose(actual[:, 1], np.array([0, 17, 299, 300, 300]) * .004, atol=2e-5)
    disabled = probe.run("visibility", rays, directions, args | {"enable": 0}, textures)
    np.testing.assert_array_equal(disabled[:, 0], 1)
    print("PASS short cloud-light integration: layer depth, finite visibility, budgets and grazing cap")
    check_shadow_map(probe, textures)


if __name__ == "__main__":
    main()

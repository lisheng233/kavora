# SPDX-License-Identifier: MIT
"""Run the actual training visibility walker on Slang's CPU backend with analytic planes."""
from math import exp
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import slangpy as spy

HERE = Path(__file__).resolve().parent
ALGORITHMS = HERE.parents[2] / "src/dxvk/shaders/rtx/algorithm"
MATERIALS = ALGORITHMS.parent / "concept/surface_material"
AIR, WATER, GLASS, PALE_GLASS = 0x001FFFFF, 7, 9, 11
OPAQUE, THICK, THIN, MATCHED, PORTAL, CLIPPED = range(6)
ALPHA_BLEND, ALPHA_BLOCK, VERTEX_WET, REFLECTIVE = 6, 7, 8, 10
SIMULATED_WATER_ALIAS = 14
X, Y, Z = (1, 0, 0), (0, 1, 0), (0, 0, 1)


def face(normal, position, kind=OPAQUE, interior=WATER, exterior=AIR):
    return (*normal, position), (kind, interior, exterior)


def production_visibility():
    # Substitute only the scene adapter. Compile the actual interval traversal,
    # camera fallback, cloud composition and sky residual unchanged.
    medium_source = (MATERIALS / "translucent_medium.slang").read_text()
    water_check = medium_source[medium_source.index("public bool isWaterMedium"):medium_source.index(
        "[ForceInline]\npublic uint translucentMediumFromTransmittance")]
    media = medium_source[medium_source.index("[ForceInline]\npublic uint translucentExteriorMedium"):medium_source.index(
        "// Returns linear RGB extinction")]
    optics = (MATERIALS / "translucent_interface_optics.slang").read_text()
    geometry = (ALGORITHMS / "volume_visibility.slangh").read_text()
    training = (ALGORITHMS / "volume_nrc_transport.slangh").read_text()
    transport = training.split("struct VolumeNrcLight\n", 1)[0]
    source = "\n".join((water_check, media, optics, geometry, transport))
    return "\n".join(line.replace("public ", "", 1) if line.lstrip().startswith("public ") else line
                     for line in source.splitlines()
                     if not line.startswith(("#include", "#pragma", "import ", "module ")))


def check(kernel, device):
    def run(faces, camera, camera_medium=AIR, sky=Y, local=X, continuation=X, endpoint=1., horizon=1.,
            brightness=1., prior=.4, sky_distance=30., known=False):
        records = np.zeros((max(1, len(faces)), 8), np.uint32)
        for i, (plane, material) in enumerate(faces):
            records[i, :4] = np.array(plane, np.float32).view(np.uint32)
            records[i, 4:] = i, *material
        materials = np.zeros((8 + len(records), 8), np.uint32)
        materials[WATER, 4:] = WATER, THICK, WATER, AIR
        materials[8:] = records
        result = device.create_buffer(element_count=5, struct_size=16, usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[1, 1, 1], vars={
            "surfaces": device.create_buffer(data=records, usage=spy.BufferUsage.shader_resource),
            "surfaceMaterials": device.create_buffer(data=materials, usage=spy.BufferUsage.shader_resource),
            "Count": len(faces), "Camera": camera, "CameraMedium": camera_medium,
            "KnownOnly": known,
            "PortalCount": sum(m[0] == PORTAL for _, m in faces), "SkyDirection": sky, "LocalDirection": local,
            "ContinuationDirection": continuation, "Endpoint": endpoint, "Horizon": horizon,
            "SkyDistance": sky_distance, "SkyRadiance": brightness, "Prior": prior, "Result": result})
        return result.to_numpy().view(np.float32).reshape(5, 4)

    def close(actual, expected):
        np.testing.assert_allclose(actual, expected, rtol=2e-5, atol=2e-7)

    roof = face(Y, 1)
    water_surface = face(Y, 2, THICK)
    # The same roof can hide water above a dry cave or cover a flooded room.
    for medium, code, absorption in ((AIR, 0, 0), (WATER, 7, .2)):
        observed = run([roof, water_surface], (4, 0, 0), medium)
        close(observed[0], [-1, -1, 0, -.4])
        close(observed[1], [code, code, exp(-3 * absorption), 0])
        close(observed[2], [code, code, exp(-absorption), code])

    # A wall blocks the camera and sky evidence. A lamp in the room
    # contributes even when the camera happens to be submerged beyond the wall.
    hidden = run([roof, water_surface], (0, 4, 0), WATER)
    close(hidden[0], [-1, -1, 0, -.4])
    close(hidden[1], [-1, -1, 1, 0])
    close(hidden[2], [-1, -1, 1, 0])
    # The camera is outside behind a wall. The water surface is in front of
    # the lid, so the opaque sky ray can still identify the submerged receiver.
    lid = [water_surface, face(Y, 3), face(X, 1)]
    under_lid = run(lid, (4, 0, 0), local=Z, continuation=Z)
    close(under_lid[0], [7, 7, 0, -.4])
    close(under_lid[4, :3], [1, 0, 0])
    close(under_lid[1], [7, 7, exp(-.6), 0])
    close(under_lid[2], [7, 7, exp(-.2), 7])
    # A sampled point before a barrier cannot borrow a boundary behind it.
    hidden = run([roof, water_surface], (0, 4, 0), WATER, continuation=Y, endpoint=.5, horizon=4)
    close(hidden[2], [-1, -1, 1, 0])
    discovered = run([roof, face(X, 1, THICK)], (0, 4, 0), continuation=Z)
    close(discovered[0, :2], [-1, -1])
    close(discovered[1, :3], [7, 0, exp(-.2)])
    close(discovered[2, :3], [7, 7, exp(-.2)])

    # Exiting water along the sky ray leaves the receiver in water. The
    # independent local connection and the continuation stay entirely inside.
    clear = run([water_surface], (5, 0, 0))
    close(clear[0], [7, 0, exp(-.4), exp(-.4) - .4])
    close(clear[1], [7, 7, exp(-.6), exp(-.4)])
    close(clear[2], [7, 7, exp(-.2), 7])
    # At a wet glass face, the front side is water and the other side is glass.
    wet_glass = face((0, -1, 0), -2, THICK, GLASS, WATER)
    close(run([wet_glass], (5, 0, 0))[0, :3], [7, 9, exp(-.4 - .5 * 28)])
    matched = face((0, -1, 0), -2, MATCHED, GLASS, PALE_GLASS)
    close(run([matched], (5, 0, 0))[0, :3], [11, 9, exp(-.08 * 2 - .5 * 28)])

    # The first effective camera-side boundary is enough even if the camera
    # itself is behind a further wall. Thin and clipped faces preserve medium.
    divided = [roof, face(X, .25, THIN), face(X, .5, CLIPPED, GLASS),
               face(X, 1, THICK), face(X, 2, OPAQUE)]
    close(run(divided, (4, 0, 0), local=Z)[1, :3], [7, 7, exp(-.6)])
    close(run([roof, face(X, .75), face(X, 1, THICK)], (.5, 0, 0), local=Z)[1, :3], [0, 0, 1])
    close(run([roof, face(X, .5, PORTAL), face(X, 1, THICK)], (2, 0, 0), local=Z)[1, :3], [-1, -1, 1])
    close(run([face(X, .5, PORTAL), face(X, 1, THICK), roof], (0, 3, 0), sky=X, local=Z)[0, 0], -1)
    sheets = [face(X, i / 16, THIN) for i in range(1, 13)]
    close(run([roof, *sheets], (2, 0, 0), WATER, local=Z)[0, 0], -1)
    close(run([], (1, 0, 0), WATER, sky=(0, 0, 0), brightness=0)[1], [7, 7, exp(-.6), 0])

    infinity = np.finfo(np.float32).max
    open_air = run([], (3, 0, 0), sky_distance=infinity)
    close(open_air[0, :3], [0, 0, 1])
    close(open_air[4, :3], [1, 0, 0])  # Root shadow, ordered searches, ordinary shadows.
    submerged = run([], (3, 0, 0), WATER, sky_distance=infinity)
    close(submerged[0, :3], [7, 7, 0])
    close(submerged[1, 2], exp(-.6))
    close(submerged[4, :3], [2, 0, 0])
    finite = run([face(X, 1)], (3, 0, 0), local=Z)
    close(finite[0, :3], [-1, -1, 1])
    close(finite[4, :3], [2, 0, 0])
    black = run([face(Z, .5)], (3, 0, 0), WATER, sky=(0, 0, 0), brightness=0)
    close(black[4, :3], [0, 0, 0])
    close(black[1, 2], exp(-.6))
    # Both direct proposals can be blocked. The independently sampled
    # continuation still needs the root side if it scatters inside this room.
    sealed = run([roof], (0, 3, 0), local=Y, continuation=Y, endpoint=2, horizon=2)
    close(sealed[3, :3], [2, 0, 2])
    for medium, code, absorption in ((AIR, 0, 0), (WATER, 7, .2)):
        covered = run([roof, face(X, 2, THICK)], (0, 0, 3), medium,
                      local=Y, continuation=X, endpoint=1, horizon=4)
        close(covered[1, :3], [-1, -1, 0])
        close(covered[2], [code, code, exp(-absorption), code])
        close(covered[3, :3], [2, 0, 2])  # The distant back face triggers no ordered query.
        main = run([roof, face(X, 2, THICK)], (0, 0, 3), medium, endpoint=1, horizon=4, known=True)
        close(main[0, :2], [exp(-absorption), code])
        close(main[3, :3], [0, 0, 1])  # Same bounded known path in the main renderer.
    unresolved = run([roof, face(X, 2, THICK)], (0, 3, 0), local=Y, continuation=X,
                     endpoint=1, horizon=4)
    close(unresolved[2], [7, 7, exp(-.2), 7])
    close(unresolved[3, :3], [2, 1, 2])  # A real nearby interface identifies this otherwise hidden root.
    faces = [roof, face(X, 1, THIN), face(X, 2, THICK), face(X, 5, THICK)]
    crossing = run(faces, (0, 0, 3), WATER, local=Y, endpoint=3, horizon=6)
    close(crossing[2], [7, 0, .8 * exp(-.4), 0])
    main = run(faces, (0, 0, 3), WATER, endpoint=3, horizon=6, known=True)
    close(main[0, :2], [.8 * exp(-.4), 0])
    close(main[3, :3], [0, 3, 1])
    # A completed unblocked traversal can supply its sole dielectric hit.
    # Even a clipped sheet must not trigger a second search to prove a miss.
    for boundary, initial, transmission, final in (
        (face(X, 2, THICK), WATER, exp(-.4), 0),
        (face((-1, 0, 0), -2, THICK, GLASS, WATER), WATER, exp(-.4 - .5), 9),
        (face((-1, 0, 0), -2, MATCHED, GLASS, PALE_GLASS), PALE_GLASS, exp(-.16 - .5), 9),
        (face(X, 2, THIN), WATER, .8 * exp(-.6), 7),
        (face(X, 2, CLIPPED), WATER, exp(-.6), 7),
        (face(X, 2, 9), WATER, exp(-.6), 7),
    ):
        observed = run([boundary], (0, 0, 3), initial, endpoint=3, horizon=6, known=True)
        close(observed[0, :2], [transmission, final])
        close(observed[3, :3], [0, 0, 1])
    blended = run([face(X, 1, ALPHA_BLEND), face(X, 2, THICK)], (0, 0, 3), WATER,
                  endpoint=3, horizon=3, known=True)
    close(blended[0, :2], [.5 * exp(-.4), 0])
    close(blended[3, :3], [0, 0, 1])
    # A non-opaque candidate can terminate visibility before a closer
    # dielectric is reported in traversal order. Finish the query to find it.
    late_water = run([face(Y, 3, ALPHA_BLOCK), water_surface, face(X, 1)], (4, 0, 0))
    close(late_water[0, :3], [7, 7, 0])
    close(late_water[4, :3], [1, 0, 0])
    # A portal, partial alpha, and a layer-limit exit cannot certify exterior air.
    for kind in (PORTAL, ALPHA_BLEND):
        special = run([face(Y, 1, kind), face(X, 1)], (3, 0, 0), local=Z, sky_distance=infinity)
        close(special[0, 0], -1)
        close(special[4, 0], 2)
    sky_sheets = [face(Y, i / 16, THIN) for i in range(1, 13)]
    close(run([face(X, 1), *sky_sheets[:-1]], (3, 0, 0), sky_distance=infinity)[0, 0], 0)
    close(run([face(X, 1), *sky_sheets], (3, 0, 0), sky_distance=infinity)[0, 0], -1)
    wet_vertex = face((0, -1, 0), -2, VERTEX_WET, GLASS, AIR)
    close(run([wet_vertex, face(Y, 3)], (4, 0, 0))[0, :3], [7, 7, 0])
    textured = face(Y, 2, THICK, 13)
    close(run([textured], (4, 0, 0))[0, :3], [11, 0, exp(-.08 * 2)])

    # Shared straight-through optics apply Schlick once per thick crossing, then
    # Beer attenuation only between the front and back faces.
    oblique = (.5, .75 ** .5, 0)
    slab = [face((-1, 0, 0), -.5, REFLECTIVE, GLASS), face(X, 1.5, REFLECTIVE, GLASS)]
    boundary_transmission = 1 - (.2 + .8 * .5 ** 5)
    clear_slab = run(slab, (0, 0, 3), continuation=oblique, endpoint=4, horizon=4, known=True)
    close(clear_slab[0, :2], [boundary_transmission ** 2 * exp(-.5 * 2), 0])

    # Both wet faces use the water/glass IOR ratio and the same geometric
    # transmission in either direction, even below the refractive critical angle.
    wet_cos = .3
    wet_sin = (1 - wet_cos ** 2) ** .5
    ratio = 1.33 / 1.5
    wet_f0 = .2 + ((1 - ratio) / (1 + ratio)) ** 2 - ((1.5 - 1) / (1.5 + 1)) ** 2
    wet_transmission = 1 - (wet_f0 + (1 - wet_f0) * (1 - wet_cos) ** 5)
    for sign in (1, -1):
        wet_slab = [face((-sign, 0, 0), -.3, REFLECTIVE, GLASS, WATER),
                    face((sign, 0, 0), .9, REFLECTIVE, GLASS, WATER)]
        submerged = run(wet_slab, (0, 0, 3), WATER,
                        continuation=(sign * wet_cos, sign * wet_sin, 0),
                        endpoint=4, horizon=4, known=True)
        close(submerged[0, :2], [wet_transmission ** 2 * exp(-.5 * 2 - .2 * 2), 7])

    # A sheet preserves water and contributes the Beer attenuation of its
    # projected thickness. A wet backface restores water after a textured entry.
    sheet = run([face(X, .5, THIN)], (0, 0, 3), WATER,
                continuation=oblique, endpoint=2, horizon=2, known=True)
    close(sheet[0, :2], [.8 ** 2 * exp(-.2 * 2), 7])
    wet_exit = [face((-1, 0, 0), -1, THICK, 13), face(X, 3, VERTEX_WET, 13)]
    trace = run(wet_exit, (0, 0, 3), endpoint=4, horizon=4, known=True)
    close(trace[0, :2], [exp(-.08 * 2 - .2), 7])

    water_entry = face((-1, 0, 0), -1, THICK, SIMULATED_WATER_ALIAS)
    trace = run([water_entry], (0, 0, 3), endpoint=3, horizon=3, known=True)
    close(trace[0, :2], [exp(-.2 * 2), 7])

    coincident = [roof, face(X, 1, THICK), face(X, 1, 9, GLASS)]
    close(run(coincident, (4, 0, 0), local=Z)[1, :3], [7, 7, exp(-.6)])

    # Equal-probability sky proposals with different radiances. One direction
    # is blocked; its negative residual cancels the corresponding cached mean.
    for prior in (0., .25, .9):
        faces = [roof, face(X, 2, THICK)]
        blocked = run(faces, (0, 0, 3), WATER, sky=Y, brightness=3, prior=prior)
        open_sky = run(faces, (0, 0, 3), WATER, sky=X, brightness=1, prior=prior)
        estimated = 2 * prior + (blocked[0, 3] + open_sky[0, 3]) / 2
        close(estimated, .5 * exp(-.4))
    print("PASS CPU training media: covered water, dry/hidden caves, ordered interfaces, lookahead, and sky weights")


def test_training_medium():
    with TemporaryDirectory() as tmp:
        Path(tmp, "training_visibility_fixture.slangh").write_text(production_visibility())
        device = spy.Device(type=spy.DeviceType.cpu, compiler_options={
            "include_paths": [tmp, str(HERE), str(ALGORITHMS.parents[1])]})
        kernel = device.create_compute_kernel(device.load_program("volume_training_medium_scene.slang", ["testMedium"]))
        check(kernel, device)
        tangent = device.create_compute_kernel(device.load_program("volume_training_medium_scene.slang", ["testThinTangency"]))
        result = device.create_buffer(element_count=2, struct_size=16, usage=spy.BufferUsage.unordered_access)
        tangent.dispatch(thread_count=[1, 1, 1], vars={"Result": result})
        np.testing.assert_allclose(result.to_numpy().view(np.float32).reshape(2, 4),
                                   [[1, 0, 0, 0], [1, 0, 0, 0]], rtol=0, atol=0)


def test_training_dispatch():
    shaders = ALGORITHMS.parent / "pass/volumetrics"
    root = (shaders / "volume_nrc_root.comp.slang").read_text()
    trace = (shaders / "volume_nrc_trace.comp.slang").read_text()
    transport = (ALGORITHMS / "volume_nrc_transport.slangh").read_text()
    sky_stats = root[root.index("struct VolumeNrcSkyStats"):root.index("layout(binding")]
    target = transport[transport.index("struct VolumeNrcContinuationTarget"):transport.index("VolumeNrcContinuationTarget volumeNrcTraceContinuation")]
    def entry(source, name):
        return source[source.index('[shader("compute")]'):].replace("void main(", f"void {name}(")

    with TemporaryDirectory() as tmp:
        Path(tmp, "training_visibility_fixture.slangh").write_text(production_visibility())
        Path(tmp, "training_dispatch_fixture.slangh").write_text(sky_stats + target + entry(root, "rootPhase") + entry(trace, "continuationPhase"))
        Path(tmp, "training_dispatch.slang").write_text('#define TEST_NRC_DISPATCH\n#include "volume_training_medium_scene.slang"\n')
        device = spy.Device(type=spy.DeviceType.cpu, compiler_options={"include_paths": [tmp, str(HERE), str(ALGORITHMS.parents[1])]})
        def kernel(name):
            return device.create_compute_kernel(device.load_program("training_dispatch.slang", [name]))
        root_phase, continuation = kernel("rootPhase"), kernel("continuationPhase")
        count = 3 * 16 * 8 * 16
        def buffer(words):
            return device.create_buffer(data=np.zeros((count, words), np.uint32), usage=spy.BufferUsage.unordered_access)
        roots, sky = buffer(21), buffer(5)
        for frame in range(3):
            root_phase.dispatch(thread_count=[48, 8, 16], vars={"Roots": roots, "SkyStatistics": sky})
            before = roots.to_numpy().view(np.uint32).reshape(count, 21).copy()
            continuation.dispatch(thread_count=[count, 1, 1], vars={"Roots": roots})
            after = roots.to_numpy().view(np.uint32).reshape(count, 21)
            active = before[:, 12] != 0
            assert active.sum() == (count if frame == 0 else count // 2)
            np.testing.assert_array_equal(after[~active], before[~active])
            staged, finished = before[active], after[active]
            np.testing.assert_array_equal(staged[:, 3].view(np.float32), 0 if frame == 0 else .5)
            np.testing.assert_array_equal(staged[:, 15], 6 + (staged[:, 14] & 3))  # Three jitter draws, then the variable direct RIS.
            np.testing.assert_array_equal(staged[:, 16], frame == 2)
            np.testing.assert_array_equal(finished[:, 13], staged[:, 14])  # Surface query index and complete sampler seed.
            np.testing.assert_array_equal(finished[:, 14].view(np.float32), staged[:, 15])
            np.testing.assert_array_equal(finished[:, 15], staged[:, 19])
            np.testing.assert_array_equal(finished[:, 16].view(np.float32), staged[:, 16])
            np.testing.assert_array_equal(finished[:, 17], staged[:, 13])  # Surface direction, including both medium sentinels.
            np.testing.assert_array_equal(finished[:, 18:], staged[:, 18:])
            basis = np.array([.48860251190291992, 0, 0, .28209479177387814], np.float32)
            value = np.stack((staged[:, 18].view(np.float32), np.full(active.sum(), 2, np.float32),
                              np.full(active.sum(), 3, np.float32)), axis=1)
            predicted = staged[:, :12].view(np.float32).reshape(-1, 3, 4) + value[:, :, None] * basis
            np.testing.assert_allclose(finished[:, :12].view(np.float32).reshape(-1, 3, 4), predicted, rtol=2e-6, atol=1e-6)
    print("PASS CPU training dispatches: active slots, RNG, temporal bootstrap, direct/indirect moments and surface records")


if __name__ == "__main__":
    test_training_medium()
    test_training_dispatch()

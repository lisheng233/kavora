# SPDX-License-Identifier: MIT
"""Run the actual training visibility walker on Slang's CPU backend with analytic planes."""
from math import exp
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import slangpy as spy

HERE = Path(__file__).resolve().parent
ALGORITHMS = HERE.parents[2] / "src/dxvk/shaders/rtx/algorithm"
AIR, WATER, GLASS, PALE_GLASS = 0x001FFFFF, 7, 9, 11
OPAQUE, THICK, THIN, MATCHED, PORTAL, CLIPPED = range(6)
ALPHA_BLEND, ALPHA_BLOCK, VERTEX_WET = 6, 7, 8
X, Y, Z = (1, 0, 0), (0, 1, 0), (0, 0, 1)


def face(normal, position, kind=OPAQUE, interior=WATER, exterior=AIR):
    return (*normal, position), (kind, interior, exterior)


def production_visibility():
    # Substitute only the scene adapter. Compile the actual interval traversal,
    # camera fallback, cloud composition and sky residual unchanged.
    geometry = (ALGORITHMS / "volume_visibility.slangh").read_text()
    training = (ALGORITHMS / "volume_nrc_transport.slangh").read_text()
    transport = training.split("struct VolumeNrcLight\n", 1)[0]
    return "\n".join(line for line in (geometry + "\n" + transport).splitlines()
                     if not line.startswith(("#include", "#pragma", "import ")))


def check(kernel, device):
    def run(faces, camera, camera_medium=AIR, sky=Y, local=X, continuation=X, endpoint=1., horizon=1.,
            brightness=1., prior=.4, sky_distance=30.):
        records = np.zeros((max(1, len(faces)), 8), np.uint32)
        for i, (plane, material) in enumerate(faces):
            records[i, :4] = np.array(plane, np.float32).view(np.uint32)
            records[i, 4:] = i, *material
        result = device.create_buffer(element_count=5, struct_size=16, usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[1, 1, 1], vars={
            "surfaces": device.create_buffer(data=records, usage=spy.BufferUsage.shader_resource),
            "Count": len(faces), "Camera": camera, "CameraMedium": camera_medium,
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
    # A roof need not trigger an anchor when all three proposals hit walls.
    sealed = run([roof], (0, 3, 0), local=Y, continuation=Y, endpoint=2, horizon=2)
    close(sealed[3, :3], [1, 0, 2])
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
        device = spy.Device(type=spy.DeviceType.cpu, compiler_options={"include_paths": [tmp, str(HERE)]})
        kernel = device.create_compute_kernel(device.load_program("volume_training_medium_scene.slang", ["testMedium"]))
        check(kernel, device)


if __name__ == "__main__":
    test_training_medium()

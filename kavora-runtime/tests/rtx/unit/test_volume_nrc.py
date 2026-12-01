# SPDX-License-Identifier: MIT
"""Check the production RGB probe lookup and sparse path gradients on Vulkan."""
from pathlib import Path

import numpy as np
import slangpy as spy

HERE = Path(__file__).resolve().parent
SHADERS = HERE.parents[2] / "src/dxvk/shaders"


def check_decoder(device, kernel):
    # A signed hidden activation and distinct biases exercise both matrices
    # and all twelve outputs of the cooperative-vector decoder.
    matrices = np.zeros((24, 8), dtype=np.float16)
    biases = np.zeros(24, dtype=np.float16)
    matrices[0, 0], biases[0] = -2, 1
    matrices[8:20, 0] = np.arange(1, 13)
    biases[8:20] = np.arange(12, dtype=np.float16) * .25
    packed = np.concatenate((matrices.ravel(), biases))
    result = device.create_buffer(element_count=3, struct_size=16, usage=spy.BufferUsage.unordered_access)
    kernel.dispatch(thread_count=[32, 1, 1], vars={
        "PackedWeights": device.create_buffer(data=packed, usage=spy.BufferUsage.shader_resource), "Results": result})
    np.testing.assert_array_equal(result.to_numpy().view(np.float32).ravel(), -.125 * matrices[8:20, 0] + biases[8:20])
    print("PASS all 12 RGB coefficients from both FP16 cooperative-vector layers")


def check_atlas(device, kernel):
    c0, c1 = np.sqrt(np.array([1, 3]) / (4 * np.pi))
    # Each Z slab carries a channel. The cascades along X have energies 1, 2 and 4.
    atlas = np.zeros((96, 16, 96, 4), dtype=np.float16)
    for level, energy in enumerate((1, 2, 4)):
        cols = slice(32 * level, 32 * (level + 1))
        atlas[:32, :, cols] = energy * np.array([c1, 0, 0, c0])
        atlas[64:, :, cols] = energy * np.array([-c1, 0, 0, c0])
    image = device.create_texture(type=spy.TextureType.texture_3d, format=spy.Format.rgba16_float,
                                  width=96, height=16, depth=96, usage=spy.TextureUsage.shader_resource, data=atlas)
    sampler = device.create_sampler(min_filter=spy.TextureFilteringMode.linear, mag_filter=spy.TextureFilteringMode.linear,
                                    address_u=spy.TextureAddressingMode.clamp_to_edge,
                                    address_v=spy.TextureAddressingMode.clamp_to_edge,
                                    address_w=spy.TextureAddressingMode.clamp_to_edge)
    view = image.create_view(sampler=sampler)
    queries, expected = [], []
    # Distances cover the interiors, both cascade blends and the outer fade.
    for x, energy, coverage in ((0, 1, 1), (15, 1.5, 1), (16, 2, 1), (60, 3, 1),
                                (64, 4, 1), (248, 1, .25), (256, 0, 0)):
        for direction in (-1., 1.):
            for g in (-.25, 0., .25):
                queries.extend(([x, 0, 0, 0], [direction, 0, 0, g]))
                angular = 3 * g * direction
                expected.append([energy * (1 + angular) / (4*np.pi), 0,
                                 energy * (1 - angular) / (4*np.pi), coverage])
    result = device.create_buffer(element_count=len(expected), struct_size=16, usage=spy.BufferUsage.unordered_access)
    kernel.dispatch(thread_count=[len(expected), 1, 1], vars={
        "Count": len(expected), "Atlas": view.descriptor_handle_combined, "Results": result,
        "Queries": device.create_buffer(data=np.asarray(queries, np.float32), usage=spy.BufferUsage.shader_resource)})
    actual = result.to_numpy().view(np.float32).reshape(-1, 4)
    np.testing.assert_allclose(actual, expected, rtol=1e-3, atol=2e-5)
    print(f"PASS {len(expected)} RGB phase and cascade queries, maximum error {np.max(np.abs(actual - expected)):.6g}")


def check_gradients(device, kernel):
    width, outputs, bricks, count = 8, 12, 3 * 16 * 8 * 16, 100
    rows, stride = width + outputs, width + 1
    indices = (width + np.array([3, 7, 11])) * stride + width
    parameters = np.zeros((rows * stride, 4), dtype=np.float32)
    parameters[:, 3] = 1  # Initialized zero weights and biases.
    features = device.create_buffer(data=np.zeros((bricks, 6), np.uint32), usage=spy.BufferUsage.shader_resource)
    for prediction in (0.0, 0.64, 1.28, 2.0):
        parameters[indices, 0] = prediction
        gradients = device.create_buffer(data=np.zeros(rows * stride + 1 + 3 * bricks, np.uint32),
                                         usage=spy.BufferUsage.unordered_access)
        kernel.dispatch(thread_count=[count, 1, 1], vars={
            "Count": count, "Features": features, "Gradients": gradients,
            "Parameters": device.create_buffer(data=parameters, usage=spy.BufferUsage.shader_resource)})
        words = gradients.to_numpy().view(np.int32).ravel()
        assert words[rows * stride] == count
        actual = words.view(np.float32)[indices] / count
        expected = (prediction - 128 / count) / (0.01 + prediction ** 2)
        np.testing.assert_allclose(actual, expected, rtol=1e-5, atol=2e-6)
    print("PASS one bright sample in 100 gives zero mean gradient at radiance 1.28 on all three channels")


def main():
    device = spy.Device(type=spy.DeviceType.vulkan, compiler_options={"include_paths": [str(HERE), str(SHADERS)]})
    for entry, check in (("decode", check_decoder), ("lookup", check_atlas), ("trainRareLight", check_gradients)):
        program = device.load_program("volume_nrc_contracts.comp.slang", [entry])
        check(device, device.create_compute_kernel(program))


if __name__ == "__main__":
    main()

/*
 * SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora.gametest;

import org.edtp.kavora.sdk.HardcodedVertex;
import org.edtp.kavora.sdk.CameraInfo;
import org.edtp.kavora.sdk.CameraInfoParameterizedEXT;
import org.edtp.kavora.sdk.CameraType;
import org.edtp.kavora.sdk.InstanceCategoryBit;
import org.edtp.kavora.sdk.MaterialInfo;
import org.edtp.kavora.sdk.MaterialInfoOpaqueEXT;
import org.edtp.kavora.sdk.MaterialInfoTranslucentEXT;
import org.edtp.kavora.sdk.MeshInfo;
import org.edtp.kavora.sdk.MeshInfoSurfaceTriangles;
import org.edtp.kavora.sdk.RemixAPI;
import org.edtp.kavora.sdk.TextureBatchEntry;
import org.edtp.kavora.sdk.TextureFromMemoryInfo;
import org.edtp.kavora.sdk.TextureFormat;
import org.edtp.kavora.sdk.TexturePurpose;
import org.edtp.kavora.sdk.TexturePatch;
import org.edtp.kavora.sdk.TexturePatchInfo;
import org.edtp.kavora.sdk.Transform;
import org.edtp.kavora.KavoraMod;
import org.edtp.kavora.render.KavoraWaterRipples;
import org.joml.Quaternionf;
import java.awt.image.BufferedImage;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Path;
import java.util.BitSet;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import javax.imageio.ImageIO;
import net.fabricmc.fabric.api.client.gametest.v1.context.ClientGameTestContext;
import net.fabricmc.fabric.api.client.gametest.v1.context.TestSingleplayerContext;

/** Pixel checks for retained multi-material geometry shared by independently mutable instances. */
final class KavoraRetainedSceneChecks {
    private static final String[] OPTIONS = {
            "rtx.enablePreservePath", "rtx.debugView.debugViewIdx",
            "rtx.debugView.showFirstGBufferHit", "rtx.debugView.replaceCompositeOutput",
            "rtx.cameraJitterSequenceLength"
    };

    static void run(ClientGameTestContext context, TestSingleplayerContext world) {
        world.getServer().runOnServer(server -> {
            var player = server.getPlayerList().getPlayers().getFirst();
            player.getAbilities().flying = true;
            player.onUpdateAbilities();
            require(player.teleportTo(server.overworld(), 0, 120.38, -7, Set.of(), 0, 0, true),
                    "Retained scene camera teleport failed");
        });
        context.waitFor(client -> Math.abs(client.player.getY() - 120.38) < 0.01, 200);
        boolean liveCamera = Boolean.getBoolean("kavora.gametest.liveCameraFixture");
        boolean waterSimulation = Boolean.getBoolean("kavora.gametest.waterSimulationFixture");
        boolean particleArea = Boolean.getBoolean("kavora.gametest.particleAreaFixture");
        if (liveCamera) checkLiveCamera(context);
        if (particleArea) checkParticleArea(context);
        if (waterSimulation) checkWaterSimulation(context, world);
        if (liveCamera || waterSimulation || particleArea) return;
        if (Boolean.getBoolean("kavora.gametest.pomSilhouetteFixture")) {
            checkPomTransmissionSilhouette(context);
            return;
        }
        String[] previous = context.computeOnClient(client -> {
            var result = new String[OPTIONS.length];
            for (int i = 0; i < result.length; i++) result[i] = api().getConfigVariableResolved(OPTIONS[i]);
            return result;
        });
        Probe probe = new Probe();
        try {
            context.runOnClient(client -> {
                api().setConfigVariable(OPTIONS[0], "False");
                api().setConfigVariable(OPTIONS[1], "32");
                api().setConfigVariable(OPTIONS[2], "True");
                // Inspect albedo after postprocessing so exposure cannot alter the palette.
                api().setConfigVariable(OPTIONS[3], "False");
                // Pixel comparisons require the same subpixel ray origins in every capture.
                api().setConfigVariable(OPTIONS[4], "1");
                probe.create();
            });
            Pixels dynamic = capture(context, "dynamic");
            require(dynamic.red > 500 && dynamic.green > 500, "Retained fixture's two materials did not render: " + dynamic);
            context.runOnClient(client -> api().setConfigVariable(OPTIONS[0], "True"));
            Pixels preserved = capture(context, "preserved");
            require(closeCount(dynamic.red, preserved.red) && closeCount(dynamic.green, preserved.green),
                    "Preserved geometry changed its material coverage: " + dynamic + " -> " + preserved);
            if (Boolean.getBoolean("kavora.gametest.heightFog")) {
                checkHeightFog(context, probe);
                return;
            }
            checkImmutableGeometry(context, probe);
            checkDecalCacheTransitions(context, probe);

            context.runOnClient(client -> api().updateMaterial(probe.red, material(0x7f001, 0, 0, 1)));
            Pixels recolored = capture(context, "material-updated");
            require(recolored.red < preserved.red / 10 && recolored.blue > preserved.red * 0.8
                            && closeCount(preserved.green, recolored.green),
                    "UpdateMaterial did not refresh both shared instances: " + recolored);

            context.runOnClient(client -> api().updateMaterial(probe.green, material(0x7f002, 1, 1, 0)));
            Pixels secondMaterial = capture(context, "second-material-updated");
            require(closeCount(recolored.blue, secondMaterial.blue)
                            && closeCount(recolored.green, secondMaterial.yellow) && secondMaterial.green < 50,
                    "Updating the second surface altered unrelated materials: " + secondMaterial);
            context.runOnClient(client -> api().updateMaterial(probe.green, material(0x7f002, 0, 1, 0)));

            context.runOnClient(client -> probe.addTextures());
            Pixels textured = capture(context, "textures-created");
            require(closeCount(recolored.blue, textured.blue) && closeCount(recolored.green, textured.green),
                    "Textured materials changed retained coverage: " + textured);
            context.runOnClient(client -> probe.patchTextures(true));
            Pixels patched = capture(context, "textures-patched");
            require(closeCount(textured.blue, patched.red) && closeCount(textured.green, patched.yellow)
                            && patched.blue < 50 && patched.green < 50,
                    "Batched texture patches did not refresh shared instances: " + patched);
            context.runOnClient(client -> probe.patchTextures(false));
            Pixels restored = capture(context, "textures-restored");
            require(closeCount(textured.blue, restored.blue) && closeCount(textured.green, restored.green),
                    "Repeated texture patches did not restore their pixels: " + restored);
            context.runOnClient(client -> probe.replaceWithImmutableTextures());
            Pixels immutable = capture(context, "textures-immutable");
            require(closeCount(restored.blue, immutable.blue) && closeCount(restored.green, immutable.green),
                    "Immutable textures lost their uploaded pixels: " + immutable);

            context.runOnClient(client -> probe.updateFirst(-1.6f, 123.5f, 0));
            Pixels moved = capture(context, "instance-moved");
            require(Math.abs(moved.blueY - recolored.blueY) > 20, "Retained transform did not update: " + moved);
            context.runOnClient(client -> probe.updateFirst(-1.6f, 123.5f, InstanceCategoryBit.HIDDEN));
            Pixels hidden = capture(context, "instance-hidden");
            require(hidden.blue > 500 && hidden.blue < moved.blue * 0.7,
                    "Hiding one retained instance changed neither or both copies: " + hidden);

            context.runOnClient(client -> {
                probe.yellow = api().createMaterial(material(0x7f003, 1, 1, 0));
                probe.replacement = mesh(0x7f005, probe.yellow, probe.green);
                api().sceneInstanceUpdate(probe.first, probe.replacement, transform(-1.6f, 122), 0, 1, 0);
            });
            Pixels replaced = capture(context, "mesh-replaced");
            require(replaced.yellow > 500 && closeCount(hidden.blue, replaced.blue)
                            && replaced.green > hidden.green * 1.7,
                    "Replacing one mesh lost shared geometry or retained stale materials: " + replaced);
            context.runOnClient(client -> {
                api().destroyMaterial(probe.red);
                probe.red = 0;
            });
            Pixels materialRemoved = capture(context, "material-removed");
            require(materialRemoved.blue < 50 && closeCount(replaced.green, materialRemoved.green)
                            && closeCount(replaced.yellow, materialRemoved.yellow),
                    "Destroyed material remained cached or altered unrelated surfaces: " + materialRemoved);
            context.runOnClient(client -> probe.removeInstances());
            Pixels removed = capture(context, "instances-removed");
            require(removed.red < 50 && removed.green < 50 && removed.blue < 50 && removed.yellow < 50,
                    "Removed instances still render: " + removed);
        } finally {
            context.runOnClient(client -> {
                probe.close();
                for (int i = 0; i < OPTIONS.length; i++) api().setConfigVariable(OPTIONS[i], previous[i]);
            });
            context.waitFor(client -> {
                for (int i = 0; i < OPTIONS.length; i++) {
                    if (!previous[i].equalsIgnoreCase(api().getConfigVariableResolved(OPTIONS[i]))) return false;
                }
                return true;
            }, 100);
        }
    }

    private static void checkLiveCamera(ClientGameTestContext context) {
        String debug = "rtx.debugView.debugViewIdx";
        String firstHit = "rtx.debugView.showFirstGBufferHit";
        String override = "rtx.debugView.replaceCompositeOutput";
        String reprojection = "rtx.raytracedRenderTarget.reproject";
        Map<String, String> previous = context.computeOnClient(client ->
                Map.of(debug, api().getConfigVariableResolved(debug), firstHit, api().getConfigVariableResolved(firstHit),
                        override, api().getConfigVariableResolved(override), reprojection, api().getConfigVariableResolved(reprojection),
                        OPTIONS[4], api().getConfigVariableResolved(OPTIONS[4])));
        long[] material = new long[2], mesh = new long[2], instance = new long[2];
        try {
            context.runOnClient(client -> {
                api().setConfigVariable(debug, "32");
                api().setConfigVariable(firstHit, "False");
                api().setConfigVariable(override, "False");
                api().setConfigVariable(reprojection, "True");
                api().setConfigVariable(OPTIONS[4], "1");
                for (int i = 0; i < material.length; i++) {
                    material[i] = api().createMaterial(material(0x7f0a0 + i, 1 - i, i, 0));
                    mesh[i] = api().createMesh(MeshInfo.builder().hash(0x7f0b0 + i)
                            .surfaces(new MeshInfoSurfaceTriangles[]{quad(material[i], -1.2f, 1.2f, false)}).build());
                    instance[i] = api().sceneInstanceAdd(mesh[i], transform(i * 12f, 122f),
                            i == 0 ? InstanceCategoryBit.LIVE_CAMERA : 0, 1, 0);
                }
            });
            Pixels inactive = capture(context, "live-camera-inactive");
            var camera = CameraInfo.builder().type(CameraType.RENDER_TARGET)
                    .parameterizedExt(CameraInfoParameterizedEXT.builder().position(12, 122, -1.6f)
                            .fovYInDegrees(32).aspect(2).build()).build();
            context.runOnClient(client -> KavoraFrameProbe.frameAction = frame -> api().setupCamera(camera));
            Pixels active = capture(context, "live-camera-active");
            require(inactive.red() > 100 && active.green() > 100 && active.red() < inactive.red() / 2,
                    "Screen did not display its live camera: " + inactive + " -> " + active);

            context.runOnClient(client -> api().setConfigVariable(debug, "21"));
            double staticMotion = centerRed(frame(context, "live-camera-motion-valid"));
            context.runOnClient(client -> api().setConfigVariable(reprojection, "False"));
            double rejectedMotion = centerRed(frame(context, "live-camera-motion-rejected"));
            require(staticMotion < 36 && rejectedMotion > 220,
                    "Screen motion did not distinguish static and rejected history: " + staticMotion + " -> " + rejectedMotion);
            context.runOnClient(client -> {
                api().setConfigVariable(reprojection, "True");
                KavoraFrameProbe.frameAction = frame -> {
                    camera.parameterizedExt.position.x = (frame & 1) == 0 ? 11.9985f : 12.0015f;
                    api().setupCamera(camera);
                };
            });
            double movingMotion = centerRed(frame(context, "live-camera-motion-moving"));
            require(movingMotion > staticMotion + 20 && movingMotion < rejectedMotion - 20,
                    "The remote camera's motion did not reach the screen: " + movingMotion);
        } finally {
            context.runOnClient(client -> {
                KavoraFrameProbe.frameAction = null;
                for (long handle : instance) if (handle != 0) api().sceneInstanceRemove(handle);
                for (long handle : mesh) if (handle != 0) api().destroyMesh(handle);
                for (long handle : material) if (handle != 0) api().destroyMaterial(handle);
                previous.forEach(api()::setConfigVariable);
            });
        }
    }

    private static double centerRed(BufferedImage image) {
        int width = image.getWidth(), height = image.getHeight();
        long red = 0, count = 0;
        for (int y = height * 47 / 100; y < height * 53 / 100; y++) {
            for (int x = width * 47 / 100; x < width * 53 / 100; x++) {
                red += image.getRGB(x, y) >>> 16 & 255;
                count++;
            }
        }
        return (double) red / count;
    }

    private static void checkParticleArea(ClientGameTestContext context) {
        String preset = "rtx.particles.globalPreset.";
        Map<String, String> options = Map.ofEntries(
                Map.entry(OPTIONS[1], "32"), Map.entry(OPTIONS[2], "False"), Map.entry(OPTIONS[3], "False"),
                Map.entry("rtx.particles.enable", "True"), Map.entry("rtx.particles.enableSpawning", "True"),
                Map.entry(preset + "spawnBySurfaceArea", "True"), Map.entry(preset + "spawnRatePerSecond", "192"),
                Map.entry(preset + "numberOfParticlesPerMaterial", "4096"),
                Map.entry(preset + "minParticleLife", "30"), Map.entry(preset + "maxParticleLife", "30"),
                Map.entry(preset + "minScreenSize", "4"), Map.entry(preset + "maxScreenSize", "4"),
                Map.entry(preset + "screenSizeCoverage", "0"));
        var previous = new HashMap<String, String>();
        long[] handles = new long[3];
        try {
            context.runOnClient(client -> {
                options.forEach((key, value) -> {
                    previous.put(key, api().getConfigVariableResolved(key));
                    api().setConfigVariable(key, value);
                });
                handles[0] = api().createMaterial(material(0x7f0d0, 0, 1, 0));
                MeshInfoSurfaceTriangles emitter = new MeshInfoSurfaceTriangles();
                emitter.material = handles[0];
                emitter.vertexCount = emitter.indexCount = 6;
                emitter.vertexBuffer = ByteBuffer.allocateDirect(6 * HardcodedVertex.STRIDE).order(ByteOrder.nativeOrder());
                emitter.indexBuffer = ByteBuffer.allocateDirect(6 * Integer.BYTES).order(ByteOrder.nativeOrder());
                float[][] points = {{-2.1f, -.35f}, {-1.7f, -.35f}, {-1.9f, .05f},
                        {.6f, -.6f}, {2.6f, -.6f}, {1.6f, .8f}};
                for (int i = 0; i < points.length; i++) {
                    HardcodedVertex.create(points[i][0], points[i][1], 0, 0, 0, -1,
                            0, 0, -1).writeTo(emitter.vertexBuffer);
                    emitter.indexBuffer.putInt(i);
                }
                emitter.vertexBuffer.flip();
                emitter.indexBuffer.flip();
                handles[1] = api().createMesh(MeshInfo.builder().hash(0x7f0d1)
                        .surfaces(new MeshInfoSurfaceTriangles[]{emitter}).build());
                handles[2] = api().sceneInstanceAdd(handles[1], transform(0, 122f), InstanceCategoryBit.PARTICLE_EMITTER, 1, 0);
            });
            long frame = context.computeOnClient(client -> KavoraFrameProbe.presents);
            context.waitFor(client -> KavoraFrameProbe.presents >= frame + 32, 200);
            context.runOnClient(client -> {
                api().sceneInstanceRemove(handles[2]);
                handles[2] = 0;
            });
            BufferedImage particles = frame(context, "particles-area-weighted");
            int large = 0, small = 0;
            int width = particles.getWidth(), height = particles.getHeight();
            for (int y = height / 3; y < 2 * height / 3; y++) {
                for (int x = width / 4; x < 3 * width / 4; x++) {
                    int rgb = particles.getRGB(x, y);
                    int r = rgb >>> 16 & 255, g = rgb >>> 8 & 255, b = rgb & 255;
                    if (g <= r + 100 || g <= b + 100) continue;
                    if (x < width / 2) large++;
                    else small++;
                }
            }
            require(large > 70 && large > small * 2,
                    "Area-weighted particles did not favor the large triangle: " + large + " vs " + small);
        } finally {
            context.runOnClient(client -> {
                if (handles[2] != 0) api().sceneInstanceRemove(handles[2]);
                if (handles[1] != 0) api().destroyMesh(handles[1]);
                if (handles[0] != 0) api().destroyMaterial(handles[0]);
                previous.forEach(api()::setConfigVariable);
            });
        }
    }

    private static void checkWaterSimulation(ClientGameTestContext context, TestSingleplayerContext world) {
        String toggle = "rtx.waterSim.enable";
        String wind = "rtx.waterSim.windEnabled", rings = "rtx.waterSim.ringsEnabled", sludge = "rtx.waterSim.sludgeEnabled";
        Map<String, String> options = Map.of(toggle, "True", OPTIONS[1], "16", OPTIONS[2], "True",
                OPTIONS[3], "False", OPTIONS[4], "1", "rtx.useDenoiserReferenceMode", "False",
                "rtx.sparseRendering.enableSparseRendering", "False", wind, "False", rings, "False", sludge, "False");
        var previous = new HashMap<String, String>();
        long[] handles = new long[5];
        Transform waterPlane = Transform.fromTRS(0, 121.1f, -1,
                new Quaternionf().rotateX((float) (Math.PI / 2)), 4);
        world.getServer().runOnServer(server -> {
            var player = server.getPlayerList().getPlayers().getFirst();
            require(player.teleportTo(server.overworld(), 0, 120.38, -7, Set.of(), 0, 8, true),
                    "Water fixture camera teleport failed");
        });
        context.waitFor(client -> Math.abs(client.player.getXRot() - 8) < 0.1f, 200);
        try {
            context.runOnClient(client -> {
                options.forEach((key, value) -> {
                    previous.put(key, api().getConfigVariableResolved(key));
                    api().setConfigVariable(key, value);
                });
                handles[0] = api().createMaterial(MaterialInfo.builder().hash(0x7f0c0)
                        .translucentExt(MaterialInfoTranslucentEXT.builder()
                                .simulatedWater(true).transmittanceColor(1, 1, 1).build()).build());
                handles[1] = api().createMesh(MeshInfo.builder().hash(0x7f0c1)
                        .surfaces(new MeshInfoSurfaceTriangles[]{quad(handles[0], -1.2f, 1.2f, false)}).build());
                handles[2] = api().sceneInstanceAdd(handles[1], waterPlane.matrix, 0, 1, 0);
                KavoraWaterRipples.reset();
            });
            BufferedImage flat = frame(context, "water-flat");
            context.runOnClient(client -> KavoraFrameProbe.frameAction = frame -> KavoraWaterRipples.splash(0, 121.1f, -1));
            BufferedImage disturbed = frame(context, "water-disturbed");
            require(changedWaterNormals(flat, disturbed, 12) > 100, "Water disturbances did not change the water normals");
            if (!Boolean.getBoolean("kavora.gametest.waterDetailFixture")) return;

            context.runOnClient(client -> {
                KavoraFrameProbe.frameAction = null;
                KavoraWaterRipples.reset();
                api().setConfigVariable(toggle, "False");
                api().setConfigVariable(wind, "True");
            });
            BufferedImage windFrame = frame(context, "water-wind");
            require(changedWaterNormals(flat, windFrame, 12) > 100, "FFT wind did not reach the water normals");
            context.runOnClient(client -> {
                api().setConfigVariable(wind, "False");
                api().setConfigVariable(rings, "True");
                KavoraWaterRipples.rain(1.0f);
            });
            BufferedImage rainFrame = frame(context, "water-rain");
            context.runOnClient(client -> KavoraWaterRipples.rain(0.0f));
            BufferedImage dryFrame = frame(context, "water-rain-stopped");
            int wetPixels = changedWaterNormals(dryFrame, rainFrame, 4);
            int dryPixels = changedWaterNormals(flat, dryFrame, 4);
            require(wetPixels > 200 && wetPixels > dryPixels * 3,
                    "Rain rings did not track the submitted weather: wet=" + wetPixels + ", dry=" + dryPixels);

            context.runOnClient(client -> {
                api().setConfigVariable(rings, "False");
                api().setConfigVariable(sludge, "True");
                api().setConfigVariable(OPTIONS[1], "32");
                api().setConfigVariable(OPTIONS[2], "False");
                KavoraWaterRipples.reset();
                handles[3] = api().createMaterial(material(0x7f0c2, 0, 1, 0));
                handles[4] = api().createMesh(MeshInfo.builder().hash(0x7f0c3)
                        .surfaces(new MeshInfoSurfaceTriangles[]{quad(handles[3], -1.2f, 1.2f, false)}).build());
                api().sceneInstanceUpdate(handles[2], handles[4], waterPlane.matrix, InstanceCategoryBit.FLOATING_SLUDGE, 1, 0);
            });
            Pixels closed = capture(context, "water-sludge-closed");
            context.runOnClient(client -> KavoraFrameProbe.frameAction = frame -> KavoraWaterRipples.splash(0, 121.1f, -1));
            Pixels open = capture(context, "water-sludge-open");
            require(closed.green() > 1000 && open.green() < closed.green() * 0.95 && open.green() > closed.green() * 0.25,
                    "Splash did not open a local hole in sludge: " + closed + " -> " + open);
        } finally {
            context.runOnClient(client -> {
                KavoraFrameProbe.frameAction = null;
                KavoraWaterRipples.reset();
                if (handles[2] != 0) api().sceneInstanceRemove(handles[2]);
                if (handles[1] != 0) api().destroyMesh(handles[1]);
                if (handles[0] != 0) api().destroyMaterial(handles[0]);
                if (handles[4] != 0) api().destroyMesh(handles[4]);
                if (handles[3] != 0) api().destroyMaterial(handles[3]);
                previous.forEach(api()::setConfigVariable);
            });
        }
    }

    private static int changedWaterNormals(BufferedImage flat, BufferedImage disturbed, int minimumDelta) {
        int changed = 0;
        int width = flat.getWidth(), height = flat.getHeight();
        for (int y = height / 3; y < 2 * height / 3; y++) {
            for (int x = width / 3; x < 2 * width / 3; x++) {
                int a = flat.getRGB(x, y), b = disturbed.getRGB(x, y);
                if (Math.abs((a >>> 16 & 255) - (b >>> 16 & 255)) + Math.abs((a & 255) - (b & 255)) > minimumDelta) changed++;
            }
        }
        return changed;
    }

    private static void checkPomTransmissionSilhouette(ClientGameTestContext context) {
        String toggle = "rtx.displacement.silhouettesBehindTranslucency";
        String modeKey = "rtx.displacement.mode";
        Map<String, String> options = Map.of(
                "rtx.debugView.debugViewIdx", "32",
                "rtx.debugView.showFirstGBufferHit", "False",
                "rtx.debugView.replaceCompositeOutput", "False",
                "rtx.cameraJitterSequenceLength", "1",
                modeKey, "1",
                toggle, "False");
        var previous = new HashMap<String, String>();
        long[] materials = new long[3], meshes = new long[4], instances = new long[4], height = new long[1];
        try {
            context.runOnClient(client -> {
                options.forEach((key, value) -> {
                    previous.put(key, api().getConfigVariableResolved(key));
                    api().setConfigVariable(key, value);
                });
                var pixels = ByteBuffer.allocateDirect(16);
                for (int i = 0; i < 16; i++) pixels.put((byte) 16);
                pixels.flip();
                height[0] = api().createTextureFromMemory(TextureFromMemoryInfo.builder().hash(0x7f090)
                        .size(4, 4).format(TextureFormat.R8_UNORM).purpose(TexturePurpose.HEIGHTMAP)
                        .pixelData(pixels).build());
                materials[0] = api().createMaterial(MaterialInfo.builder().hash(0x7f091)
                        .translucentExt(MaterialInfoTranslucentEXT.builder().transmittanceColor(1, 1, 1).build()).build());
                materials[1] = api().createMaterial(MaterialInfo.builder().hash(0x7f092)
                        .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(1, 0, 0).roughnessConstant(1)
                                .heightTexture(height[0]).displaceIn(0.5f).build()).build());
                materials[2] = api().createMaterial(material(0x7f093, 0, 1, 0));
                float[] z = {-2f, 0f, 0.2f, 1f};
                for (int i = 0; i < z.length; i++) {
                    var surface = quad(materials[i == 0 ? 0 : i == 3 ? 2 : 1], -1.2f, 1.2f, false);
                    if (i == 2) {
                        surface.indexBuffer.putInt(Integer.BYTES, 2).putInt(2 * Integer.BYTES, 1)
                                .putInt(4 * Integer.BYTES, 3).putInt(5 * Integer.BYTES, 2);
                    }
                    meshes[i] = api().createMesh(MeshInfo.builder().hash(0x7f094 + i)
                            .surfaces(new MeshInfoSurfaceTriangles[]{surface}).build());
                    var pose = Transform.identity();
                    pose.setTranslation(0, 122, z[i]);
                    instances[i] = api().sceneInstanceAdd(meshes[i], pose.matrix, 0, 1, 0);
                }
            });
            context.waitFor(client -> options.entrySet().stream()
                    .allMatch(entry -> entry.getValue().equalsIgnoreCase(api().getConfigVariableResolved(entry.getKey()))), 100);
            for (String mode : List.of("1", "2")) {
                context.runOnClient(client -> {
                    api().setConfigVariable(modeKey, mode);
                    api().setConfigVariable(toggle, "False");
                });
                context.waitFor(client -> mode.equals(api().getConfigVariableResolved(modeKey))
                        && !Boolean.parseBoolean(api().getConfigVariableResolved(toggle)), 100);
                Pixels disabled = capture(context, "pom-" + mode + "-transmission-disabled");
                context.runOnClient(client -> api().setConfigVariable(toggle, "True"));
                context.waitFor(client -> Boolean.parseBoolean(api().getConfigVariableResolved(toggle)), 100);
                Pixels enabled = capture(context, "pom-" + mode + "-transmission-enabled");
                require(disabled.red() > 100 && enabled.green() > 100 && enabled.red() < disabled.red() / 2,
                        "POM mode " + mode + " did not reveal the surface behind the displaced edge: "
                                + disabled + " -> " + enabled);
            }
        } finally {
            context.runOnClient(client -> {
                for (long handle : instances) if (handle != 0) api().sceneInstanceRemove(handle);
                for (long handle : meshes) if (handle != 0) api().destroyMesh(handle);
                for (long handle : materials) if (handle != 0) api().destroyMaterial(handle);
                if (height[0] != 0) api().destroyTexture(height[0]);
                previous.forEach(api()::setConfigVariable);
            });
        }
    }

    private static BufferedImage frame(ClientGameTestContext context, String name) {
        long frame = context.computeOnClient(client -> KavoraFrameProbe.presents);
        context.waitFor(client -> KavoraFrameProbe.presents >= frame + 12, 200);
        Path path = KavoraWorldGameTest.captureCompletedFrame(context, "retained-" + name);
        try {
            return ImageIO.read(path.toFile());
        } catch (IOException e) {
            throw new AssertionError("Cannot read retained scene screenshot", e);
        }
    }

    private static void checkImmutableGeometry(ClientGameTestContext context, Probe probe) {
        BufferedImage palette = frame(context, "storage-palette");
        BitSet mask = new BitSet(palette.getWidth() * palette.getHeight());
        for (int y = 0; y < palette.getHeight(); y++) for (int x = 0; x < palette.getWidth(); x++) {
            int color = palette.getRGB(x, y), r = color >>> 16 & 255, g = color >>> 8 & 255, b = color & 255;
            if ((r > g + 100 && r > b + 100) || (g > r + 100 && g > b + 100))
                mask.set(y * palette.getWidth() + x);
        }
        require(mask.cardinality() > 1000, "Geometry storage fixture has no visible pixels");
        context.runOnClient(client -> api().setConfigVariable(OPTIONS[1], "15"));
        BufferedImage original = frame(context, "storage-original-normals");
        context.runOnClient(client -> probe.setFlags(InstanceCategoryBit.SMOOTH_NORMALS));
        BufferedImage smoothed = frame(context, "storage-smooth-normals");
        context.runOnClient(client -> probe.setFlags(0));
        BufferedImage restored = frame(context, "storage-restored-normals");
        require(difference(original, smoothed, mask) > mask.cardinality() * 10L,
                "SmoothNormals did not modify the private geometry");
        require(difference(original, restored, mask) < mask.cardinality() * 3L,
                "SmoothNormals overwrote the immutable mesh source");
        context.runOnClient(client -> api().setConfigVariable(OPTIONS[1], "32"));
    }

    private static void checkDecalCacheTransitions(ClientGameTestContext context, Probe probe) {
        try (var gameplay = RuntimeOptionScope.acquire(context, "rtx.useDenoiserReferenceMode", "False")) {
            context.runOnClient(client -> {
                api().setConfigVariable(OPTIONS[2], "False");
                api().updateMaterial(probe.red, MaterialInfo.builder().hash(0x7f001)
                        .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(1, 0, 0)
                                .roughnessConstant(0).metallicConstant(1).build()).build());
                probe.createDecal();
            });
            context.waitFor(client -> api().getNeuralRadianceCacheTrainingRecords() > 0, 100);
            Pixels clear = capture(context, "cached-decal-nrc-clear");
            context.runOnClient(client -> probe.showDecal());
            Pixels painted = capture(context, "cached-decal-nrc-painted");
            require(painted.blue > clear.blue + 500,
                    "Decal is not visible with NRC: " + clear + " -> " + painted);
            context.runOnClient(client -> probe.setDecalLayers(6));
            Pixels stacked = capture(context, "cached-decal-nrc-six-layers");
            require(closeCount(painted.blue, stacked.blue),
                    "A full decal bin displaced the top paint layer: " + painted + " -> " + stacked);
            context.runOnClient(client -> probe.setDecalLayers(5));
            Pixels lowerLayers = capture(context, "cached-decal-nrc-five-layers");
            require(lowerLayers.red > 500 && lowerLayers.blue < clear.blue + 50,
                    "Removing the top paint layer did not expose the lower layers: " + lowerLayers);
            context.runOnClient(client -> probe.hideDecal());
            Pixels removed = capture(context, "cached-decal-nrc-removed");
            require(removed.blue < clear.blue + 50, "Removed cached decal remains visible: " + removed);
        } finally {
            context.runOnClient(client -> {
                probe.closeDecal();
                api().updateMaterial(probe.red, material(0x7f001, 1, 0, 0));
                api().setConfigVariable(OPTIONS[2], "True");
            });
        }
    }

    private static long difference(BufferedImage first, BufferedImage second, BitSet mask) {
        require(first.getWidth() == second.getWidth() && first.getHeight() == second.getHeight(),
                "Geometry capture resolution changed");
        long difference = 0;
        for (int index = mask.nextSetBit(0); index >= 0; index = mask.nextSetBit(index + 1)) {
            int a = first.getRGB(index % first.getWidth(), index / first.getWidth());
            int b = second.getRGB(index % first.getWidth(), index / first.getWidth());
            for (int channel = 0; channel < 24; channel += 8)
                difference += Math.abs((a >>> channel & 255) - (b >>> channel & 255));
        }
        return difference;
    }

    private static void checkHeightFog(ClientGameTestContext context, Probe probe) {
        BufferedImage palette = frame(context, "height-fog-palette");
        BitSet mask = new BitSet(palette.getWidth() * palette.getHeight());
        for (int y = 0; y < palette.getHeight(); y++) for (int x = 0; x < palette.getWidth(); x++) {
            int rgb = palette.getRGB(x, y), r = rgb >>> 16 & 255, g = rgb >>> 8 & 255, b = rgb & 255;
            if ((r > g + 100 && r > b + 100) || (g > r + 100 && g > b + 100))
                mask.set(y * palette.getWidth() + x);
        }
        require(mask.cardinality() > 1000, "Height fog fixture has no visible pixels");
        String[][] controls = {
                {"rtx.debugView.debugViewIdx", "53"}, {"rtx.volumetrics.enable", "False"},
                {"rtx.debugView.maxValue", "1"},
                {"rtx.debugView.replaceCompositeOutput", "False"},
                {"rtx.sparseRendering.enableSparseRendering", "False"},
                {"rtx.volumetrics.singleScatteringAlbedo", "0, 0, 0"},
                {"rtx.volumetrics.transmittanceColor", "0.5, 0.5, 0.5"},
                {"rtx.volumetrics.transmittanceMeasurementDistanceMeters", "5"},
                {"rtx.volumetrics.enableAtmosphere", "False"},
                {"rtx.volumetrics.enableFogRemap", "False"},
                {"rtx.volumetrics.enableHeterogeneousFog", "False"},
                {"rtx.volumetrics.heightFogBaseHeightMeters", "112"},
                {"rtx.volumetrics.heightFogFalloffMeters", "0"},
                {"rtx.autoExposure.enabled", "False"}, {"rtx.bloom.enable", "False"},
                {"rtx.enableRayReconstruction", "False"}, {"rtx.upscalerType", "0"},
                {"rtx.enableDirectLighting", "False"}
        };
        String[] previous = context.computeOnClient(client -> {
            String[] values = new String[controls.length];
            for (int i = 0; i < values.length; i++) values[i] = api().getConfigVariableResolved(controls[i][0]);
            return values;
        });
        try {
            context.runOnClient(client -> {
                for (String[] control : controls) api().setConfigVariable(control[0], control[1]);
                api().updateMaterial(probe.red, emitter(0x7f001, 1, 0, 0));
                api().updateMaterial(probe.green, emitter(0x7f002, 0, 1, 0));
            });
            BufferedImage clear = frame(context, "height-fog-clear");
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.enable", "True"));
            BufferedImage uniform = frame(context, "height-fog-uniform");
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.heightFogFalloffMeters", "2"));
            BufferedImage high = frame(context, "height-fog-above-layer");
            double clearLuma = mean(clear, mask), lowLuma = mean(uniform, mask), highLuma = mean(high, mask);
            require(clearLuma > lowLuma + 60, "Uniform fog did not attenuate the camera segment");
            require(highLuma > lowLuma + 10 && Math.abs(highLuma - clearLuma) < clearLuma * 0.1 + 1,
                    "High-altitude transmission did not approach clear air: " + lowLuma + " -> " + highLuma
                            + " (clear=" + clearLuma + ")");
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.heightFogBaseHeightMeters", "160"));
            BufferedImage below = frame(context, "height-fog-below-layer");
            require(Math.abs(mean(below, mask) - lowLuma) < 5,
                    "Fog below its base changed the uniform medium");
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.heightFogFalloffMeters", "0"));
            BufferedImage disabled = frame(context, "height-fog-disabled");
            require(Math.abs(mean(disabled, mask) - lowLuma) < 5, "Disabling height fog did not restore the medium");
            context.runOnClient(client -> {
                api().setConfigVariable("rtx.debugView.debugViewIdx", "205");
                api().setConfigVariable("rtx.volumetrics.enable", "False");
                api().setConfigVariable("rtx.volumetrics.heightFogBaseHeightMeters", "112");
            });
            double clearEmission = mean(frame(context, "height-fog-emission-clear"), mask);
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.enable", "True"));
            double absorbedEmission = mean(frame(context, "height-fog-emission-uniform"), mask);
            context.runOnClient(client -> api().setConfigVariable("rtx.volumetrics.heightFogFalloffMeters", "2"));
            double highEmission = mean(frame(context, "height-fog-emission-above"), mask);
            require(clearEmission > 20 && absorbedEmission < clearEmission * 0.5,
                    "Shared emissive radiance bypassed camera-medium absorption: " + clearEmission + " -> " + absorbedEmission);
            require(Math.abs(highEmission - clearEmission) < clearEmission * 0.1 + 1,
                    "High-altitude emissive radiance did not recover: " + clearEmission + " -> " + highEmission);
        } finally {
            context.runOnClient(client -> {
                for (int i = 0; i < controls.length; i++) api().setConfigVariable(controls[i][0], previous[i]);
            });
        }
    }

    private static double mean(BufferedImage image, BitSet mask) {
        long sum = 0;
        for (int i = mask.nextSetBit(0); i >= 0; i = mask.nextSetBit(i + 1)) {
            int rgb = image.getRGB(i % image.getWidth(), i / image.getWidth());
            sum += (rgb >>> 16 & 255) + (rgb >>> 8 & 255) + (rgb & 255);
        }
        return (double) sum / (mask.cardinality() * 3);
    }

    private static MaterialInfo emitter(long hash, float r, float g, float b) {
        return MaterialInfo.builder().hash(hash).emissiveIntensity(1).emissiveColorConstant(r, g, b)
                .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(0, 0, 0).roughnessConstant(1).build()).build();
    }

    private static Pixels capture(ClientGameTestContext context, String name) {
        var image = frame(context, name);
        int red = 0, green = 0, blue = 0, yellow = 0;
        long blueY = 0;
        for (int y = 0; y < image.getHeight(); y++) {
            for (int x = 0; x < image.getWidth(); x++) {
                int rgb = image.getRGB(x, y);
                int r = rgb >>> 16 & 255, g = rgb >>> 8 & 255, b = rgb & 255;
                if (r > g + 100 && r > b + 100) red++;
                if (g > r + 100 && g > b + 100) green++;
                if (b > r + 100 && b > g + 100) { blue++; blueY += y; }
                if (r > b + 100 && g > b + 100) yellow++;
            }
        }
        return new Pixels(red, green, blue, yellow, blue == 0 ? 0 : (double) blueY / blue);
    }

    private static boolean closeCount(int a, int b) { return Math.abs(a - b) < Math.max(20, a * 0.03); }
    private static void require(boolean condition, String message) { if (!condition) throw new AssertionError(message); }
    private static RemixAPI api() { return KavoraMod.renderer.getRemixApi(); }
    private record Pixels(int red, int green, int blue, int yellow, double blueY) {}

    private static float[] transform(float x, float y) {
        Transform transform = Transform.identity();
        transform.setTranslation(x, y, 0);
        return transform.matrix;
    }

    private static MaterialInfo material(long hash, float r, float g, float b) {
        return MaterialInfo.builder().hash(hash)
                .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(r, g, b).roughnessConstant(1).build()).build();
    }

    private static long mesh(long hash, long left, long right) {
        return api().createMesh(MeshInfo.builder().hash(hash).surfaces(new MeshInfoSurfaceTriangles[] {
                quad(left, -1.2f, -0.1f, true), quad(right, 0.1f, 1.2f, false)
        }).build());
    }

    private static MeshInfoSurfaceTriangles quad(long material, float left, float right, boolean compact) {
        var surface = new MeshInfoSurfaceTriangles();
        surface.material = material;
        surface.vertexCount = 4;
        int stride = compact ? HardcodedVertex.STORAGE_STRIDE : HardcodedVertex.STRIDE;
        surface.vertexBuffer = ByteBuffer.allocateDirect(4 * stride).order(ByteOrder.nativeOrder());
        for (HardcodedVertex vertex : new HardcodedVertex[] {
                HardcodedVertex.create(left, -0.6f, 0, 0.6f, 0, -0.8f, 0, 0, -1),
                HardcodedVertex.create(right, -0.6f, 0, 0.6f, 0, -0.8f, 1, 0, -1),
                HardcodedVertex.create(right, 0.6f, 0, 0.6f, 0, -0.8f, 1, 1, -1),
                HardcodedVertex.create(left, 0.6f, 0, 0.6f, 0, -0.8f, 0, 1, -1) }) {
            if (compact) vertex.writeCompactTo(surface.vertexBuffer);
            else vertex.writeTo(surface.vertexBuffer);
        }
        surface.flags = compact ? MeshInfoSurfaceTriangles.COMPACT_VERTICES : 0;
        surface.vertexBuffer.flip();
        surface.indexCount = 6;
        surface.indexBuffer = ByteBuffer.allocateDirect(24).order(ByteOrder.nativeOrder());
        for (int index : new int[] {0, 1, 2, 0, 2, 3}) surface.indexBuffer.putInt(index);
        surface.indexBuffer.flip();
        return surface;
    }

    private static MeshInfoSurfaceTriangles decalLayers(long material, int count) {
        var surface = new MeshInfoSurfaceTriangles();
        surface.material = material;
        surface.vertexCount = count * 4;
        surface.vertexBuffer = ByteBuffer.allocateDirect(surface.vertexCount * HardcodedVertex.STRIDE)
                .order(ByteOrder.nativeOrder());
        surface.indexCount = count * 6;
        surface.indexBuffer = ByteBuffer.allocateDirect(surface.indexCount * Integer.BYTES)
                .order(ByteOrder.nativeOrder());
        // Paint order belongs to primitives in one surface, as it does for banner layers.
        for (int layer = 0; layer < count; layer++) {
            float u = layer == 5 ? 0.75f : 0.25f;
            for (float[] corner : new float[][] { {-1.2f, -0.6f}, {-0.1f, -0.6f}, {-0.1f, 0.6f}, {-1.2f, 0.6f} }) {
                HardcodedVertex.create(corner[0], corner[1], 0, 0.6f, 0, -0.8f, u, 0.5f, -1)
                        .writeTo(surface.vertexBuffer);
            }
            for (int index : new int[] {0, 1, 2, 0, 2, 3}) surface.indexBuffer.putInt(layer * 4 + index);
        }
        surface.vertexBuffer.flip();
        surface.indexBuffer.flip();
        return surface;
    }

    private static final class Probe {
        long red, green, yellow, mesh, replacement, first, second, leftTexture, rightTexture;
        long decalMaterial, decalMesh, decalInstance, decalStackMaterial, decalStackMesh, decalStackTexture;
        void create() {
            red = api().createMaterial(material(0x7f001, 1, 0, 0));
            green = api().createMaterial(material(0x7f002, 0, 1, 0));
            mesh = mesh(0x7f004, red, green);
            first = api().sceneInstanceAdd(mesh, transform(-1.6f, 122), 0, 1, 0);
            second = api().sceneInstanceAdd(mesh, transform(1.6f, 122), 0, 1, 0);
        }
        void updateFirst(float x, float y, int flags) {
            api().sceneInstanceUpdate(first, mesh, transform(x, y), flags, 1, 0);
        }
        void setFlags(int flags) {
            updateFirst(-1.6f, 122, flags);
            api().sceneInstanceUpdate(second, mesh, transform(1.6f, 122), flags, 1, 0);
        }
        void createDecal() {
            decalMaterial = api().createMaterial(MaterialInfo.builder().hash(0x7f00a)
                    .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(0, 0, 1)
                            .roughnessConstant(1).metallicConstant(0)
                            .blendType(MaterialInfoOpaqueEXT.BLEND_TYPE_ALPHA).build()).build());
            decalMesh = api().createMesh(MeshInfo.builder().hash(0x7f00b)
                    .surfaces(new MeshInfoSurfaceTriangles[] { quad(decalMaterial, -1.2f, -0.1f, false) }).build());
        }
        void showDecal() {
            float[] pose = transform(-1.6f, 122);
            pose[11] = -0.001f;
            decalInstance = api().sceneInstanceAdd(decalMesh, pose,
                    InstanceCategoryBit.DECAL_STATIC | InstanceCategoryBit.DECAL_NO_OFFSET, 1, 0);
        }
        void hideDecal() {
            if (decalInstance != 0) { api().sceneInstanceRemove(decalInstance); decalInstance = 0; }
        }
        void setDecalLayers(int count) {
            if (decalStackMaterial == 0) {
                var texture = new TextureFromMemoryInfo();
                texture.hash = 0x7f00d;
                texture.width = 4;
                texture.height = 1;
                texture.immutable = true;
                texture.pixelData = ByteBuffer.allocateDirect(16);
                for (int i = 0; i < 4; i++) {
                    texture.pixelData.put((byte) (i < 2 ? 255 : 0)).put((byte) 0)
                            .put((byte) (i < 2 ? 0 : 255)).put((byte) 255);
                }
                decalStackTexture = api().createTextureFromMemory(texture);
                var info = MaterialInfo.builder().hash(0x7f00c)
                        .opaqueExt(MaterialInfoOpaqueEXT.builder().albedoConstant(1, 1, 1)
                                .roughnessConstant(1).metallicConstant(0)
                                .blendType(MaterialInfoOpaqueEXT.BLEND_TYPE_ALPHA).build()).build();
                info.albedoTexture = decalStackTexture;
                decalStackMaterial = api().createMaterial(info);
            }
            long next = api().createMesh(MeshInfo.builder().hash(0x7f010 + count)
                    .surfaces(new MeshInfoSurfaceTriangles[] { decalLayers(decalStackMaterial, count) }).build());
            float[] pose = transform(-1.6f, 122);
            pose[11] = -0.001f;
            api().sceneInstanceUpdate(decalInstance, next, pose,
                    InstanceCategoryBit.DECAL_STATIC | InstanceCategoryBit.DECAL_NO_OFFSET, 1, 0);
            if (decalStackMesh != 0) api().destroyMesh(decalStackMesh);
            decalStackMesh = next;
        }
        void closeDecal() {
            hideDecal();
            if (decalStackMesh != 0) { api().destroyMesh(decalStackMesh); decalStackMesh = 0; }
            if (decalMesh != 0) { api().destroyMesh(decalMesh); decalMesh = 0; }
            if (decalStackMaterial != 0) { api().destroyMaterial(decalStackMaterial); decalStackMaterial = 0; }
            if (decalStackTexture != 0) { api().destroyTexture(decalStackTexture); decalStackTexture = 0; }
            if (decalMaterial != 0) { api().destroyMaterial(decalMaterial); decalMaterial = 0; }
        }
        void addTextures() {
            leftTexture = texture(0x7f006, 0, 0, 255);
            rightTexture = texture(0x7f007, 0, 255, 0);
            MaterialInfo left = material(0x7f001, 1, 1, 1);
            left.albedoTexture = leftTexture;
            api().updateMaterial(red, left);
            MaterialInfo right = material(0x7f002, 1, 1, 1);
            right.albedoTexture = rightTexture;
            api().updateMaterial(green, right);
        }
        void patchTextures(boolean changed) {
            TexturePatchInfo info = new TexturePatchInfo();
            info.entries = new TextureBatchEntry[] {
                    patches(leftTexture, changed ? 255 : 0, 0, changed ? 0 : 255),
                    patches(rightTexture, changed ? 255 : 0, 255, 0)
            };
            api().updateTextureFromMemory(info);
        }

        void replaceWithImmutableTextures() {
            long oldLeft = leftTexture, oldRight = rightTexture;
            leftTexture = texture(0x7f008, 0, 0, 255, true);
            rightTexture = texture(0x7f009, 0, 255, 0, true);
            MaterialInfo left = material(0x7f001, 1, 1, 1);
            left.albedoTexture = leftTexture;
            api().updateMaterial(red, left);
            MaterialInfo right = material(0x7f002, 1, 1, 1);
            right.albedoTexture = rightTexture;
            api().updateMaterial(green, right);
            api().destroyTexture(oldLeft);
            api().destroyTexture(oldRight);
            boolean rejected = false;
            try {
                patchTextures(true);
            } catch (org.edtp.kavora.sdk.RemixException expected) {
                rejected = expected.getErrorCode() == org.edtp.kavora.sdk.ErrorCode.INVALID_ARGUMENTS;
            }
            require(rejected, "Immutable textures accepted a patch after discarding CPU pixels");
        }

        private static long texture(long hash, int r, int g, int b) {
            return texture(hash, r, g, b, false);
        }

        private static long texture(long hash, int r, int g, int b, boolean immutable) {
            TextureFromMemoryInfo info = new TextureFromMemoryInfo();
            info.hash = hash;
            info.immutable = immutable;
            info.width = info.height = 2;
            info.pixelData = ByteBuffer.allocateDirect(16);
            for (int i = 0; i < 4; i++) info.pixelData.put((byte) r).put((byte) g).put((byte) b).put((byte) 255);
            return api().createTextureFromMemory(info);
        }
        private static TextureBatchEntry patches(long texture, int r, int g, int b) {
            TextureBatchEntry entry = new TextureBatchEntry();
            entry.handle = texture;
            entry.patches = new TexturePatch[2];
            for (int x = 0; x < 2; x++) {
                TexturePatch patch = entry.patches[x] = new TexturePatch();
                patch.dstX = x;
                patch.width = 1;
                patch.height = 2;
                patch.rowPitch = 8;
                ByteBuffer data = ByteBuffer.allocateDirect(19).position(7).slice();
                for (int y = 0; y < 2; y++) {
                    data.position(y * patch.rowPitch).put((byte) r).put((byte) g).put((byte) b).put((byte) 255);
                }
                patch.pixelData = data.position(1).limit(1).asReadOnlyBuffer();
            }
            return entry;
        }
        void removeInstances() {
            if (first != 0) { api().sceneInstanceRemove(first); first = 0; }
            if (second != 0) { api().sceneInstanceRemove(second); second = 0; }
        }
        void close() {
            closeDecal();
            removeInstances();
            if (replacement != 0) api().destroyMesh(replacement);
            if (mesh != 0) api().destroyMesh(mesh);
            if (yellow != 0) api().destroyMaterial(yellow);
            if (green != 0) api().destroyMaterial(green);
            if (red != 0) api().destroyMaterial(red);
            if (leftTexture != 0) api().destroyTexture(leftTexture);
            if (rightTexture != 0) api().destroyTexture(rightTexture);
        }
    }
}

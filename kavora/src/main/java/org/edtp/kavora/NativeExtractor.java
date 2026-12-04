/*
 * SPDX-FileCopyrightText: Copyright (c) 2024-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
 * SPDX-License-Identifier: Apache-2.0
 */
package org.edtp.kavora;

import net.fabricmc.loader.api.FabricLoader;
import net.fabricmc.loader.api.ModContainer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.IOException;
import java.io.InputStream;
import java.nio.file.FileVisitResult;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.SimpleFileVisitor;
import java.nio.file.StandardCopyOption;
import java.nio.file.attribute.BasicFileAttributes;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.stream.Collectors;

/**
 * Extracts the bundled native payload (kavora-runtime, rtx.conf, the runtime
 * textures, and other directories such as rtx-remix/mods/minecraft-logic) from
 * the mod JAR to the game directory on first launch, version or bundled runtime
 * change, or missing runtime.
 *
 * <p>Keeps the RTX Remix backend payload layout for native path resolution. The runtime textures land in
 * {@code textures/}, where {@code SkyRenderer} and {@code BlockTextureManager}
 * load them, so a JAR that a launcher drops into {@code mods/} needs nothing
 * beside it.
 */
public final class NativeExtractor {

    private static final Logger LOGGER = LoggerFactory.getLogger(NativeExtractor.class);
    private static final String JAR_NATIVE_ROOT = "native";
    private static final String RUNTIME_DIR = "kavora-runtime";
    private static final String DLSS5_MOD_ID = "kavora-dlss5";
    private static final String DLSS5_LIBRARY = "nvngx_dlssnr.dll";
    private static final String DLSS5_CHECKSUM = "dlss5.sha256";
    private static final String VERSION_MARKER = ".kavora-version";
    private static final String RTX_CONF = "rtx.conf";
    private static final String TEXTURES_DIR = "textures";
    private static final String CONF_PROFILES = "rtx-remix/mods/minecraft-logic/confs";

    // Previous bundled profiles, as shipped with LF or CRLF. Preserve all author edits.
    private static final Map<String, Set<String>> OLD_PROFILE_DEFAULTS = Map.of(
            "view_distance.conf", Set.of("510aafd4922131cad43a8a707d20f8f483d12de330be4d8450c09dea5bb8bb54",
                    "95fa7d6afc77768fcbfa75c330b27a72845a6877e7af3d53bdaeda7813e390df"),
            "weather/rain.conf", Set.of("0760e6291bbee483b8eec2a74c6fb16ece0c3613957db8d98612abe18075cb7d",
                    "cfe634d3f4fe7c75f5c277ebf6e9c61ae60da1faf0a24eeb33ede9abe191de6c"),
            "weather/thunder.conf", Set.of("c4a32e583a03db01fe3e651242bcdd3958276514f0658ea536105bbe3151c0d1",
                    "4665fa826f424832fcabde869d5799a098b7fc0a1a33c88d90abc2156882ceea"),
            "dimensions/end-lighting.conf", Set.of("0627463e93c0e4fb9ca9058a85510d37e8e77d37e22328a609496f2d50a6abec",
                    "f97c7944fb6987e1788fbb22f24e77cf6c99af53808e7aa0735eee4600c4f479"),
            "dimensions/nether-lighting.conf", Set.of("8335a312440d45563c36fea091f73a97dad044b20d502cb122a3cbc7ae5989ce",
                    "b035502592c079cab9ee5e18292c2836be95d5c0915c7dee8c59de3e4088ce4f"),
            "water.conf", Set.of("fa82b0114f803965b45a39b94c96469b97ce4ebec8bb29ba7114f39842c9bdf4",
                    "363359589ba739d3d7736f4842aa65519f51ce9b49aacbc27e164136be0febb9",
                    "ee1270e37eda1391eaec7c2b2ebfd973ab80cd38d4bb2557fe505556c4dba97a",
                    "bcbffd7e5863ef246eb56334d5e1dee866865c4ba314241abe261d699b8baebe"));

    /** Deletes a retired SDK on a daemon thread, off the mod-init path. */
    private static final Executor RETIRED_SDK_CLEANUP = task -> {
        Thread cleanup = new Thread(task, "NativeExtractor-cleanup");
        cleanup.setDaemon(true);
        cleanup.start();
    };

    private NativeExtractor() {}

    /**
     * Maps Java's os.arch property to the SDK subdirectory in the JAR.
     * aarch64 -> kavora-runtime-arm64; anything else (amd64, x86_64, etc.) -> kavora-runtime-win64.
     */
    static String detectPlatformSdkDir(String osArch) {
        return "aarch64".equals(osArch) ? "kavora-runtime-arm64" : "kavora-runtime-win64";
    }

    /** Identifies the bundled runtime without hashing the entire SDK. */
    static String buildMarker(String modVersion, String archDir, Path sdkDir) throws IOException {
        return modVersion + "|" + archDir + "|"
                + sha256(sdkDir.resolve(".runtime-provenance.json")) + "|"
                + sha256(sdkDir.resolve("kavora-support.dll"));
    }

    private static String sha256(Path file) throws IOException {
        final MessageDigest digest;
        try {
            digest = MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-256 is unavailable", e);
        }
        try (InputStream in = Files.newInputStream(file)) {
            byte[] buffer = new byte[8192];
            int count;
            while ((count = in.read(buffer)) != -1) {
                digest.update(buffer, 0, count);
            }
        }
        return HexFormat.of().formatHex(digest.digest());
    }

    /** Compares two markers for byte equality, treating a missing marker as unequal. */
    static boolean markerMatches(String a, String b) {
        return a != null && a.equals(b);
    }

    /**
     * Checks whether the JAR's native/ directory contains the subdirectory
     * for the host's architecture. Used to detect single-platform JARs
     * loaded on a machine of the other architecture.
     */
    static boolean archSubdirPresent(Set<String> jarArchDirs, String detectedDir) {
        return jarArchDirs.contains(detectedDir);
    }

    /**
     * Extracts the bundled native/runtime payload if the version marker is
     * absent or stale, or the runtime is missing. Safe to call early in mod init:
     * uses only Fabric Loader APIs.
     *
     * <p>Non-SDK directories other than {@code textures/}, such as the
     * {@code rtx-remix/} gameplay conf payload, are copied into the game
     * directory but never over a file that already exists. The mod version
     * and bundled runtime identity can change between launches, so extraction can recur;
     * overwriting would mean each new build silently reverted an
     * author's tuned profiles. New files still land, so profiles added by a
     * release reach existing installs. The cost is that an edit to a shipped
     * profile is not pushed to a player who already has that file; deleting
     * the file restores its shipped default on the next launch.
     *
     * <p>The SDK and {@code rtx.conf} are first built in
     * {@code kavora-runtime.staging/} and {@code rtx.conf.staging}, then moved over
     * their live paths. This avoids constructing the live SDK file-by-file, but
     * the multi-path update is not a rollback transaction. Those two are
     * mod-owned and are always replaced.
     * The live {@code kavora-runtime/} is retired by rename to
     * {@code kavora-runtime.old-<nanoTime>/} rather than deleted in-place, allowing
     * replacement even when a file is locked. Retired copies are cleaned up
     * best-effort; stragglers are retried by the next launch's startup scan.
     *
     * <p>The runtime textures are mod-owned too, but share {@code textures/}
     * with whatever else is there, so each shipped file replaces only its own
     * live copy, through a staging file beside it.
     *
     * <p>A current marker skips the SDK copy only while {@code kavora-runtime/d3d9.dll}
     * is present. Missing author-owned files, {@code rtx.conf}, and runtime
     * textures are restored on every launch. Bundled profile defaults are refreshed
     * when their installed contents match a superseded shipped copy.
     * Recovering a small conf must not drag the whole SDK payload with it.
     *
     * <p>The version marker is written only after the copy and both staged
     * moves succeed. A failure before that point leaves the marker stale so the
     * next launch retries extraction. Auxiliary directories may already be
     * partially updated, and a failed SDK swap can leave the live SDK path
     * absent; callers must not rely on rollback to the prior payload.
     */
    public static void extractIfNeeded() {
        try {
            FabricLoader loader = FabricLoader.getInstance();
            ModContainer container = loader.getModContainer(KavoraCommonMod.MOD_ID).orElse(null);
            if (container == null) {
                LOGGER.warn("Cannot find own mod container, skipping native extraction");
                return;
            }
            Path nativeRoot = container.getRootPaths().getFirst().resolve(JAR_NATIVE_ROOT);
            Path gameDir = loader.getGameDir();
            String version = container.getMetadata().getVersion().getFriendlyString();
            String archDir = detectPlatformSdkDir(System.getProperty("os.arch"));
            extractIfNeeded(nativeRoot, gameDir, version, archDir, RETIRED_SDK_CLEANUP);
            if (Files.isDirectory(nativeRoot.resolve(archDir))) {
                Path addon = loader.getModContainer(DLSS5_MOD_ID)
                        .flatMap(mod -> mod.findPath(JAR_NATIVE_ROOT + "/" + archDir))
                        .orElse(null);
                installOptionalDlss5(addon, gameDir);
            }
        } catch (Exception e) {
            LOGGER.error("Native extraction failed; the mod may not function correctly. "
                    + "Relaunch to retry the staged payload update.", e);
        }
    }

    public static boolean hasDlss5Payload() {
        return Files.isRegularFile(FabricLoader.getInstance().getGameDir()
                .resolve(RUNTIME_DIR).resolve(DLSS5_LIBRARY));
    }

    private static void installOptionalDlss5(Path addon, Path gameDir) throws IOException {
        Path runtime = gameDir.resolve(RUNTIME_DIR);
        if (!runtime.toRealPath().equals(gameDir.toRealPath().resolve(RUNTIME_DIR))) {
            throw new IOException("Cannot install DLSS 5 through a redirected runtime directory: " + runtime);
        }
        try {
            syncDlss5Payload(addon, runtime);
        } catch (IOException e) {
            try {
                syncDlss5Payload(null, runtime);
            } catch (IOException cleanup) {
                e.addSuppressed(cleanup);
            }
            LOGGER.warn("Could not install the optional DLSS 5 library. Relaunch to retry.", e);
        }
    }

    // The add-on can change even when the main runtime marker still matches.
    // Replace only its library and keep the user's runtime configuration intact.
    static void syncDlss5Payload(Path addon, Path runtime) throws IOException {
        Path library = runtime.resolve(DLSS5_LIBRARY);
        Path checksum = runtime.resolve(DLSS5_CHECKSUM);
        Path staging = runtime.resolve(DLSS5_LIBRARY + ".staging");
        if (addon == null) {
            Files.deleteIfExists(library);
            Files.deleteIfExists(checksum);
            Files.deleteIfExists(staging);
            return;
        }

        Path source = addon.resolve(DLSS5_LIBRARY);
        String expected = Files.readString(addon.resolve(DLSS5_CHECKSUM)).strip();
        if (Files.isRegularFile(library) && Files.size(library) == Files.size(source)
                && Files.isRegularFile(checksum) && expected.equals(Files.readString(checksum).strip())) {
            Files.deleteIfExists(staging);
            return;
        }

        try {
            Files.copy(source, staging, StandardCopyOption.REPLACE_EXISTING);
            if (!expected.equals(sha256(staging))) {
                throw new IOException("The DLSS 5 library does not match its packaged checksum");
            }
            Files.move(staging, library, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            Files.writeString(checksum, expected);
        } finally {
            Files.deleteIfExists(staging);
        }
    }

    /**
     * As {@link #extractIfNeeded()}, deleting a retired {@code kavora-runtime/}
     * through {@code retiredSdkCleanup}.
     */
    static void extractIfNeeded(Path nativeRoot, Path gameDir, String modVersion, String archDir,
                                Executor retiredSdkCleanup) throws IOException {
        Path versionFile = gameDir.resolve(VERSION_MARKER);
        Path remixSdkDir = gameDir.resolve(RUNTIME_DIR);

        if (!Files.isDirectory(nativeRoot)) {
            LOGGER.warn("No native/ directory in mod JAR, skipping extraction");
            return;
        }

        // Single-platform JARs must fail before changing the live payload when
        // their SDK does not match the host architecture.
        Set<String> jarArchDirs;
        try (var scanStream = Files.list(nativeRoot)) {
            jarArchDirs = scanStream
                    .filter(Files::isDirectory)
                    .map(p -> p.getFileName().toString())
                    .filter(name -> name.startsWith("kavora-runtime-"))
                    .collect(Collectors.toSet());
        }

        if (!archSubdirPresent(jarArchDirs, archDir)) {
            LOGGER.error(
                    "This JAR contains SDK binaries for {} but the current "
                    + "machine requires {}. This is a single-platform JAR "
                    + "built for a different architecture. Use a dual-platform "
                    + "or matching single-platform JAR instead.",
                    jarArchDirs, archDir);
            return;  // No marker written; mod init will fail loudly later.
        }

        String expectedMarker = buildMarker(modVersion, archDir, nativeRoot.resolve(archDir));
        cleanupRetiredSdkDirs(gameDir);

        AtomicInteger fileCount = new AtomicInteger();
        AtomicLong totalBytes = new AtomicLong();
        AtomicInteger keptCount = new AtomicInteger();
        if (Files.exists(versionFile)) {
            String existing = Files.readString(versionFile).strip();
            if (markerMatches(existing, expectedMarker)) {
                if (Files.isRegularFile(remixSdkDir.resolve("d3d9.dll"))
                        && Files.isRegularFile(remixSdkDir.resolve("kavora-support.dll"))
                        && Files.isRegularFile(remixSdkDir.resolve(".runtime-provenance.json"))) {
                    if (restoreMissingRtxConf(nativeRoot, gameDir)) {
                        LOGGER.info("Restored mod-owned {} after it was deleted since the last extraction",
                                RTX_CONF);
                    }
                    extractTextures(nativeRoot, gameDir, true, fileCount, totalBytes);
                    extractAuthorPayload(nativeRoot, gameDir, fileCount, totalBytes, keptCount);
                    LOGGER.info("Native runtime {} already extracted; restored {} missing payload file(s)",
                            expectedMarker, fileCount.get());
                    return;
                }
                LOGGER.info("Native runtime {} is missing, re-extracting natives", expectedMarker);
            } else {
                LOGGER.info("Marker changed ({} -> {}), re-extracting natives", existing, expectedMarker);
            }
        }

        Path sdkStaging = gameDir.resolve("kavora-runtime.staging");
        Path rtxConfFile = gameDir.resolve(RTX_CONF);
        Path rtxConfStaging = gameDir.resolve(RTX_CONF + ".staging");

        // Clean any leftover staging from a previously-interrupted run.
        if (Files.exists(sdkStaging)) deleteRecursively(sdkStaging);
        Files.deleteIfExists(rtxConfStaging);

        // Mod-owned files stage first and replace their live copies only once
        // every copy succeeds. Author-owned directories are repaired in place.
        try (var topStream = Files.list(nativeRoot)) {
            for (Path entry : (Iterable<Path>) topStream::iterator) {
                String name = entry.getFileName().toString();
                if (Files.isDirectory(entry)) {
                    if (name.equals(archDir)) {
                        extractTree(entry, sdkStaging, fileCount, totalBytes);
                    }
                } else if (RTX_CONF.equals(name)) {
                    Files.copy(entry, rtxConfStaging, StandardCopyOption.REPLACE_EXISTING);
                    fileCount.incrementAndGet();
                    totalBytes.addAndGet(Files.size(entry));
                } else {
                    Path target = gameDir.resolve(name);
                    Files.createDirectories(target.getParent() != null ? target.getParent() : gameDir);
                    Files.copy(entry, target, StandardCopyOption.REPLACE_EXISTING);
                    fileCount.incrementAndGet();
                    totalBytes.addAndGet(Files.size(entry));
                }
            }
        }
        extractTextures(nativeRoot, gameDir, false, fileCount, totalBytes);
        extractAuthorPayload(nativeRoot, gameDir, fileCount, totalBytes, keptCount);

        // Commit: swap staging into place. If either move fails we abort
        // without writing the marker, so next run re-extracts.
        retireAndSwap(remixSdkDir, sdkStaging, retiredSdkCleanup);

        if (Files.exists(rtxConfStaging)) {
            // This single-file replacement is the closest to atomic we get
            // on Windows (ReplaceFileW underneath).
            Files.move(rtxConfStaging, rtxConfFile, StandardCopyOption.REPLACE_EXISTING);
        }

        Files.writeString(versionFile, expectedMarker);
        LOGGER.info("Extracted {} files ({} MB) for {} to {}{}",
                fileCount.get(),
                totalBytes.get() / (1024 * 1024),
                expectedMarker,
                gameDir.toAbsolutePath(),
                keptCount.get() > 0
                        ? " (kept " + keptCount.get() + " existing file(s); delete one to restore its shipped default)"
                        : "");
    }

    private static void extractAuthorPayload(Path nativeRoot, Path gameDir, AtomicInteger fileCount,
                                             AtomicLong totalBytes, AtomicInteger keptCount) throws IOException {
        refreshProfiles(nativeRoot.resolve(CONF_PROFILES), gameDir.resolve(CONF_PROFILES));
        try (var topStream = Files.list(nativeRoot)) {
            for (Path entry : (Iterable<Path>) topStream::iterator) {
                String name = entry.getFileName().toString();
                if (Files.isDirectory(entry) && !name.startsWith("kavora-runtime-") && !TEXTURES_DIR.equals(name)) {
                    extractTree(entry, gameDir.resolve(name), fileCount, totalBytes, keptCount);
                }
            }
        }
    }

    static void refreshProfiles(Path bundled, Path installed) throws IOException {
        for (var entry : OLD_PROFILE_DEFAULTS.entrySet()) {
            Path source = bundled.resolve(entry.getKey());
            Path target = installed.resolve(entry.getKey());
            if (!Files.isRegularFile(source) || !Files.isRegularFile(target, LinkOption.NOFOLLOW_LINKS)
                    || !entry.getValue().contains(sha256(target))) {
                continue;
            }
            Path staging = Files.createTempFile(target.getParent(), target.getFileName().toString(), ".staging");
            try {
                Files.copy(source, staging, StandardCopyOption.REPLACE_EXISTING);
                Files.move(staging, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            } finally {
                Files.deleteIfExists(staging);
            }
        }
    }

    /**
     * Writes the runtime textures the JAR ships into {@code <gameDir>/textures/}.
     * With {@code onlyMissing} every shipped texture without a live copy is
     * written; without it every shipped texture replaces its live copy. Other
     * files in the folder are never touched.
     */
    private static void extractTextures(Path nativeRoot, Path gameDir, boolean onlyMissing,
                                        AtomicInteger fileCount, AtomicLong totalBytes) throws IOException {
        Path bundled = nativeRoot.resolve(TEXTURES_DIR);
        if (!Files.isDirectory(bundled)) {
            return;
        }
        Path texturesDir = gameDir.resolve(TEXTURES_DIR);
        try (var stream = Files.list(bundled)) {
            for (Path texture : (Iterable<Path>) stream::iterator) {
                String name = texture.getFileName().toString();
                Path live = texturesDir.resolve(name);
                if (!Files.isRegularFile(texture) || (onlyMissing && Files.exists(live))) {
                    continue;
                }
                // Through a staging file, so an interrupted copy never leaves a
                // truncated texture that a matching marker would then keep.
                Files.createDirectories(texturesDir);
                Path staging = texturesDir.resolve(name + ".staging");
                Files.copy(texture, staging, StandardCopyOption.REPLACE_EXISTING);
                Files.move(staging, live, StandardCopyOption.REPLACE_EXISTING);
                fileCount.incrementAndGet();
                totalBytes.addAndGet(Files.size(live));
            }
        }
    }

    /**
     * Copies the bundled {@code rtx.conf} into {@code gameDir} when the live
     * copy is gone.
     *
     * <p>Unlike the author-owned {@code rtx-remix/} payload, an absent
     * {@code rtx.conf} carries no intent: it is mod-owned, so the only way to
     * change it is to edit it, and deleting it asks for the shipped default
     * back. Restoring is therefore safe, and an existing file is never touched.
     *
     * @param nativeRoot the JAR's {@code native/} root, which need not exist
     * @param gameDir    the Minecraft game directory
     * @return true when a file was written, false when the live conf was
     *         already present or the JAR carries no bundled conf
     * @throws IOException if the copy fails
     */
    static boolean restoreMissingRtxConf(Path nativeRoot, Path gameDir) throws IOException {
        Path liveConf = gameDir.resolve(RTX_CONF);
        if (Files.exists(liveConf)) {
            return false;
        }
        Path bundledConf = nativeRoot.resolve(RTX_CONF);
        if (!Files.isRegularFile(bundledConf)) {
            return false;
        }
        Files.copy(bundledConf, liveConf);
        return true;
    }

    static void extractTree(Path src, Path dst, AtomicInteger fileCount, AtomicLong totalBytes) throws IOException {
        extractTree(src, dst, fileCount, totalBytes, null);
    }

    /**
     * Copies the {@code src} tree onto {@code dst}.
     *
     * <p>When {@code keptCount} is null every file is written, which is what
     * the SDK staging directory wants: the mod owns it outright. When
     * {@code keptCount} is non-null, a file that already exists at the target
     * is left untouched and counted instead. That mode is for payloads the
     * player or a lighting author is expected to edit in place, where losing
     * their work to a version bump is far worse than shipping a stale default.
     * New files still arrive normally, so added profiles reach existing
     * installs; only edits to files that are already there are preserved.</p>
     */
    static void extractTree(Path src, Path dst, AtomicInteger fileCount, AtomicLong totalBytes,
                            AtomicInteger keptCount) throws IOException {
        Files.createDirectories(dst);
        Files.walkFileTree(src, new SimpleFileVisitor<>() {
            @Override
            public FileVisitResult preVisitDirectory(Path dir, BasicFileAttributes attrs) throws IOException {
                Path rel = src.relativize(dir);
                if (!rel.toString().isEmpty()) {
                    Files.createDirectories(dst.resolve(rel.toString()));
                }
                return FileVisitResult.CONTINUE;
            }

            @Override
            public FileVisitResult visitFile(Path file, BasicFileAttributes attrs) throws IOException {
                Path rel = src.relativize(file);
                Path target = dst.resolve(rel.toString());
                if (keptCount != null && Files.exists(target)) {
                    keptCount.incrementAndGet();
                    return FileVisitResult.CONTINUE;
                }
                Files.createDirectories(target.getParent());
                try (InputStream in = Files.newInputStream(file)) {
                    Files.copy(in, target, StandardCopyOption.REPLACE_EXISTING);
                }
                fileCount.incrementAndGet();
                totalBytes.addAndGet(attrs.size());
                return FileVisitResult.CONTINUE;
            }
        });
    }

    private static void deleteRecursively(Path root) throws IOException {
        if (!Files.exists(root)) return;
        Files.walkFileTree(root, new SimpleFileVisitor<>() {
            @Override
            public FileVisitResult visitFile(Path file, BasicFileAttributes attrs) throws IOException {
                Files.delete(file);
                return FileVisitResult.CONTINUE;
            }

            @Override
            public FileVisitResult postVisitDirectory(Path dir, IOException exc) throws IOException {
                Files.delete(dir);
                return FileVisitResult.CONTINUE;
            }
        });
    }

    /**
     * Replaces the live {@code kavora-runtime/} with {@code kavora-runtime.staging/}.
     * The live dir is retired by atomic rename to {@code kavora-runtime.old-<nanoTime>/}
     * before the staging is moved in: Windows allows renaming a directory
     * containing locked files (where deleting it would fail with
     * SHARING_VIOLATION), so this lets extraction proceed even under a
     * partially-released LoadLibrary handle or an open shell handle. The
     * retired copy is then deleted through {@code cleanup}; any failure there
     * is picked up by {@link #cleanupRetiredSdkDirs} on a later launch. This
     * helper does not provide rollback: cleanup starts before the staged move,
     * so a move failure can leave no live SDK directory.
     */
    private static void retireAndSwap(Path remixSdkDir, Path sdkStaging, Executor cleanup) throws IOException {
        if (Files.exists(remixSdkDir)) {
            Path retired = remixSdkDir.resolveSibling(
                    remixSdkDir.getFileName() + ".old-" + System.nanoTime());
            Files.move(remixSdkDir, retired);
            cleanup.execute(() -> deleteQuietly(retired));
        }
        Files.move(sdkStaging, remixSdkDir);
    }

    /**
     * Best-effort scan for {@code kavora-runtime.old-*} dirs left behind by prior
     * runs and quietly delete any that are now unlocked. Failures are
     * intentionally swallowed: if a file is still locked this run, the next
     * run picks the same straggler up again.
     */
    private static void cleanupRetiredSdkDirs(Path gameDir) {
        try (var stream = Files.list(gameDir)) {
            stream
                    .filter(Files::isDirectory)
                    .filter(p -> p.getFileName().toString().startsWith("kavora-runtime.old-"))
                    .forEach(NativeExtractor::deleteQuietly);
        } catch (IOException ignored) {
            // Listing the gameDir failed; very unusual, so skip cleanup this run.
        }
    }

    private static void deleteQuietly(Path root) {
        try {
            deleteRecursively(root);
        } catch (Exception e) {
            // Locked file or transient FS error; will retry on next launch.
            LOGGER.debug("Could not fully delete {}: {}", root, e.toString());
        }
    }
}

#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check source layout, ABI copies, license payloads and source-only Git content."""

from pathlib import Path
import configparser
import json
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent


def check() -> None:
    required = [
        'kavora/build.gradle', 'kavora-sdk/build.gradle',
        'kavora/gradle/scene-stages.gradle', 'kavora/gradle/runtime-payload.gradle',
        'kavora-horizon/fabric/build.gradle', 'kavora-runtime/meson.build',
        'kavora/packaging/rtx.conf', 'kavora/packaging/dlss5/fabric.mod.json',
        'kavora/packaging/runtime-textures/cirrus_density.dds',
        'kavora/packaging/runtime-textures/milky_way.dds',
        'README.md', 'LICENSE', 'NOTICE', 'THIRD_PARTY_NOTICES.md',
        'LICENSES/README.md', 'LICENSES/Apache-2.0.txt', 'LICENSES/MIT-NVIDIA.txt',
        'LICENSES/Zlib-DXVK.txt', 'LICENSES/LGPL-3.0.txt', 'LICENSES/GPL-3.0.txt',
        'kavora/LICENSE', 'kavora-sdk/LICENSE',
        'kavora-runtime/LICENSE', 'kavora-runtime/LICENSE-MIT',
        'kavora-horizon/LICENSE.LESSER.txt', 'kavora-horizon/LICENSE.txt',
        'kavora-horizon/licenses/rocksdb-LICENSE-Apache.txt',
        'kavora-horizon/licenses/rocksdb-LICENSE.leveldb.txt',
        'design/Kavora_256.png', 'design/Kavora_Horizon_256.png', 'design/Kavora_DLSS5_256.png',
    ]
    for payload in ('kavora/packaging/licenses', 'kavora/packaging/rtx-remix'):
        required += [p.relative_to(ROOT).as_posix() for p in (ROOT / payload).rglob('*') if p.is_file()]
    for name in required:
        path = ROOT / name
        assert path.is_file() and path.stat().st_size > 0, f'Missing source/license: {name}'

    header = ROOT / 'kavora-runtime/public/include/remix/remix_c.h'
    assert header.read_bytes() == (ROOT / 'kavora-sdk/native/include/remix_c.h').read_bytes(), 'C API headers differ'
    for source in (ROOT / 'kavora-sdk/src').rglob('*.java'):
        text = source.read_text(encoding='utf-8')
        assert 'import net.minecraft' not in text and 'import net.fabricmc' not in text, f'Game dependency in {source}'

    defaults = json.loads((ROOT / 'kavora/packaging/launcher-defaults.json').read_text())
    assert '--enable-native-access=ALL-UNNAMED' in defaults['RECOMMENDED_JVM_ARGS']
    index_output = subprocess.check_output(['git', 'ls-files', '--stage', '-z'], cwd=ROOT).decode()
    index = [entry.split('\t', 1) for entry in index_output.split('\0') if entry]
    tracked = {name for _, name in index}
    untracked = sorted(set(required) - tracked)
    assert not untracked, f'Build source or payload missing from the Git index: {", ".join(untracked)}'
    pinned = {name for entry, name in index if entry.startswith('160000 ')}
    config = configparser.ConfigParser()
    config.read(ROOT / '.gitmodules')
    declared = {config[section]['path'] for section in config.sections()}
    assert declared and pinned == declared and len(declared) == len(config.sections()), (
        'Submodule declarations and pinned Git entries differ'
    )
    for section in config.sections():
        assert config[section]['path'].startswith('kavora-runtime/'), f'Misplaced dependency: {section}'
        assert config[section]['url'].startswith('https://github.com/'), f'Non-public dependency: {section}'

    forbidden = ('.codex/', '.local/', 'dist/', 'kavora/runtime/', 'kavora-runtime/external/')
    for _, name in index:
        assert not name.startswith(forbidden), f'Local artifact tracked: {name}'
        assert '/build/' not in name and not name.startswith('build/'), f'Build output tracked: {name}'
    print(f'Source layout, matching C API headers and {len(required)} required source/license files verified.')


if __name__ == '__main__':
    try:
        check()
    except (AssertionError, OSError, subprocess.CalledProcessError) as error:
        print(f'Source check failed: {error}', file=sys.stderr)
        raise SystemExit(1)

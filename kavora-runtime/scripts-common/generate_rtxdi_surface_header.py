# SPDX-License-Identifier: MIT
"""Expose the surface portion of the pinned Remix RTXDI shader header."""

from pathlib import Path
import sys


def main():
    source, destination = map(Path, sys.argv[1:])
    contents = source.read_text(encoding="utf-8")
    volume_marker = "// A structure that groups the application-provided settings for Volume ReSTIR."
    surface, separator, volume = contents.partition(volume_marker)
    if not separator or "struct VolumeReSTIR_Parameters" not in volume or "bool RTXDI_StreamSample(" not in surface:
        raise SystemExit(f"The RTXDI surface/volume split changed in {source}")
    # Preserve the SDK's copyright and keep its relative include resolvable.
    surface = surface.replace('#include "Reservoir.slangh"', '#include "rtxdi/Reservoir.slangh"', 1)
    destination.write_text(surface.rstrip() + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

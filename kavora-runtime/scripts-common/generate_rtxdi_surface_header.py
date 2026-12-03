# SPDX-License-Identifier: MIT
"""Expose direct-light resampling from the pinned Remix RTXDI shader header."""

from pathlib import Path
import sys


def main():
    source, destination = map(Path, sys.argv[1:])
    contents = source.read_text(encoding="utf-8")
    indirect_marker = (
        "// A structure that groups the application-provided settings for ReSTIR GI temporal resampling."
    )
    gradients_marker = "bool RTXDI_WeightedReservoirSampling("
    volume_marker = "// A structure that groups the application-provided settings for Volume ReSTIR."
    direct, indirect_separator, remaining = contents.partition(indirect_marker)
    indirect, gradients_separator, remaining = remaining.partition(gradients_marker)
    gradients, volume_separator, volume = remaining.partition(volume_marker)
    if (
        not (indirect_separator and gradients_separator and volume_separator)
        or "bool RTXDI_StreamSample(" not in direct
        or "ReSTIRGI_Reservoir ReSTIRGI_SpatialResampling(" not in indirect
        or "void RTXDI_FindGradientSampleAndBestLight(" not in gradients
        or "struct VolumeReSTIR_Parameters" not in volume
    ):
        raise SystemExit(f"The RTXDI direct, indirect, or volume sections changed in {source}")
    # Preserve the SDK's copyright and keep its relative include resolvable.
    direct = direct.replace('#include "Reservoir.slangh"', '#include "rtxdi/Reservoir.slangh"', 1)
    surface = direct + gradients_marker + gradients
    destination.write_text(surface.rstrip() + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

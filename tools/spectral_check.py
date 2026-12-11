"""Measure upper-band energy in three real excerpts of each lossless recording.

Usage: python tools/spectral_check.py measurements.csv audio_dir output.csv
The result is a spectral observation; it cannot identify the source codec or master.
"""
import argparse
import array
import csv
import math
import os
import subprocess
import sys
from pathlib import Path


def power(path, offset, highpass=None):
    filters = ["aformat=sample_fmts=flt"]
    if highpass is not None:
        filters.extend([f"highpass=f={highpass}:poles=2"] * 3)
    cmd = [os.environ.get("FFMPEG", "ffmpeg"), "-nostdin", "-v", "error", "-ss", str(offset),
           "-i", str(path), "-t", "5", "-map", "0:a:0", "-af", ",".join(filters),
           "-c:a", "pcm_f32le", "-f", "f32le", "-"]
    samples = array.array("f")
    samples.frombytes(subprocess.run(cmd, capture_output=True, check=True).stdout)
    if sys.byteorder != "little":
        samples.byteswap()
    if not samples:
        raise ValueError("Empty excerpt")
    return sum(s*s for s in samples) / len(samples)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("manifest", type=Path)
    p.add_argument("directory", type=Path)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    with args.manifest.open(newline="", encoding="utf-8-sig") as f:
        tracks = list(csv.DictReader(f))
    with args.output.open("w", newline="", encoding="utf-8") as f:
        writer = csv.writer(f)
        writer.writerow(["id","sample_rate_hz","highpass_hz","valid_excerpts","max_upper_to_full_db",
                         "weak_upper_band_heuristic"])
        for row in tracks:
            path = args.directory / (row["id"] + ".flac")
            rate = int(row["sample_rate_hz"])
            cutoff = min(20000, int(0.40 * rate))
            ratios = []
            for fraction in (0.2, 0.5, 0.8):
                at = max(0, float(row["duration_s"]) - 5) * fraction
                total = power(path, at)
                if total > 1e-6:
                    ratios.append(10 * math.log10(max(1e-16, power(path, at, cutoff)/total)))
            peak = max(ratios) if ratios else None
            writer.writerow([row["id"],rate,cutoff,len(ratios),round(peak,2) if peak is not None else "",
                             peak < -60 if peak is not None else ""])


if __name__ == "__main__":
    main()

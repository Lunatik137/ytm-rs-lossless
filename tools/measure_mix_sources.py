"""Measure actual source files from a selected FMA manifest with FFmpeg.

Usage: python tools/measure_mix_sources.py manifest.csv AUDIO_DIR results.csv
Results contain measurements for files that actually decoded. MP3 has no source PCM bit depth.
"""
import argparse
import csv
import hashlib
import re
import subprocess
import os
from pathlib import Path


def measure(path):
    result = subprocess.run([os.environ.get("FFMPEG", "ffmpeg"), "-nostdin", "-hide_banner",
                             "-nostats", "-xerror", "-i", str(path), "-map", "0:a:0",
                             "-af", "ebur128=peak=true:framelog=verbose", "-f", "null", "-"],
                            capture_output=True, check=True)
    report = result.stderr.decode(errors="replace")
    stream = re.search(r"Audio: (\w+).*?, (\d+) Hz, ([^,\n]+), ([^,\n]+)", report)
    summary = report.rsplit("Summary:", 1)[1]
    secs = re.search(r"Duration: (\d+):(\d+):([\d.]+)", report)
    duration = int(secs[1])*3600 + int(secs[2])*60 + float(secs[3])
    depth = None
    if stream[1] == "flac":
        with path.open("rb") as src:
            header = src.read(42)
        if len(header) == 42 and header[:4] == b"fLaC" and header[4] & 127 == 0:
            stream_properties = int.from_bytes(header[18:26], "big")
            depth = ((stream_properties >> 36) & 31) + 1
    return dict(bit_depth=depth, sha256=hashlib.sha256(path.read_bytes()).hexdigest(), codec=stream[1],
                sample_rate_hz=stream[2], layout=stream[3], decoder_format=stream[4].strip(),
                duration_s=duration, container_average_bps=round(path.stat().st_size*8/duration),
                integrated_lufs=re.search(r"I:\s*([-\d.]+) LUFS", summary)[1],
                true_peak_dbtp=re.search(r"Peak:\s*([-\d.]+) dBFS", summary)[1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("result", type=Path)
    args = parser.parse_args()
    with args.manifest.open(encoding="utf-8-sig", newline="") as f:
        tracks = list(csv.DictReader(f))
    previous = {}
    if args.result.exists():
        with args.result.open(encoding="utf-8-sig", newline="") as f:
            previous = {r["id"]: r for r in csv.DictReader(f)}
    for row in tracks:
        path = args.directory / (row["id"].zfill(6) + ".mp3")
        if row["provider"] != "FMA" or not path.is_file():
            continue
        if row["id"] in previous and hashlib.sha256(path.read_bytes()).hexdigest() == previous[row["id"]]["sha256"]:
            continue
        try:
            measured = measure(path)
        except (ValueError, AttributeError, IndexError, subprocess.CalledProcessError) as err:
            print(f"Decode or measurement failed: {path.name} ({type(err).__name__})")
            continue
        out = dict(id=row["id"], genre=row["genre"], split=row["split"], **measured)
        new = not args.result.exists() or not args.result.stat().st_size
        previous[row["id"]] = out
        if new:
            with args.result.open("w", encoding="utf-8", newline="") as f:
                writer = csv.DictWriter(f, fieldnames=list(out))
                writer.writeheader()
                writer.writerow(out)
        else:
            temp = args.result.with_suffix(".tmp")
            with temp.open("w", encoding="utf-8", newline="") as f:
                writer = csv.DictWriter(f, fieldnames=list(out))
                writer.writeheader()
                writer.writerows(previous.values())
            temp.replace(args.result)


if __name__ == "__main__":
    main()

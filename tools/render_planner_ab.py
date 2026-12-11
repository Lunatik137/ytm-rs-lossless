"""Render a selected logged Android plan against fixed crossfade for blind review.

FFmpeg atempo is the offline stretcher. This measures the offline signal, not Android output.
"""
import argparse
import csv
import math
import os
from pathlib import Path
import subprocess

from blind_mix import measure


def render(a, b, path, blend, cue, rate):
    if not 0.5 <= blend <= 12 or not 0 <= cue <= 8 or not 0.96 <= rate <= 1.04:
        raise ValueError("Transition exceeds renderer bounds")
    # Render an identical amount of listening context before and after the overlap.
    length = blend + 4.0
    fil = (
        f"[0:a]aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo,"
        f"atrim=duration={length},asetpts=PTS-STARTPTS[a];"
        f"[1:a]aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo,"
        f"atempo={rate},atrim=duration={length},asetpts=PTS-STARTPTS[b];"
        f"[a][b]acrossfade=d={blend}:c1=qsin:c2=qsin,volume=-9dB[out]"
    )
    executable = os.environ.get("FFMPEG", "ffmpeg")
    subprocess.run([executable, "-nostdin", "-v", "error", "-y", "-sseof", f"-{length}",
                    "-i", str(a), "-ss", str(cue), "-i", str(b), "-filter_complex", fil, "-map", "[out]",
                    "-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24", str(path)], check=True)
    return measure(path)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("decisions", type=Path)
    p.add_argument("sources", type=Path)
    p.add_argument("output_dir", type=Path)
    p.add_argument("from_file")
    p.add_argument("to_file")
    p.add_argument("--attribution", required=True)
    args = p.parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    with args.decisions.open(newline="", encoding="utf-8-sig") as src:
        row = next(r for r in csv.DictReader(src) if (r["from"],r["to"]) == (args.from_file,args.to_file))
    a, b = args.sources / args.from_file, args.sources / args.to_file
    variants = [("fixed crossfade", 4.0, 0.0, 1.0),
                (row["strategy"], float(row["overlap_ms"])/1000, float(row["entry_ms"])/1000, float(row["stretch_ratio"]))]
    for i, (name, overlap, cue, ratio) in enumerate(variants):
        lufs, peak = render(a, b, args.output_dir / f"render-{i}.flac", overlap, cue, ratio)
        if not math.isfinite(peak):
            raise ValueError("Could not measure output peak")
        print(f"{name}: {lufs} LUFS, {peak} dBTP, overlap {overlap}s, cue {cue}s, tempo {ratio}")
    with (args.output_dir / "pairs.csv").open("w", encoding="utf-8", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(["pair","genre","quality","strategy_a","file_a","strategy_b","file_b","attribution"])
        writer.writerow([a.stem+"-"+b.stem,"Cross genre","FMA MP3",variants[0][0],"render-0.flac",
                         variants[1][0]+" offline reference","render-1.flac",args.attribution])


if __name__ == "__main__":
    main()

"""Render matched listening batches using existing, hash-verified local FLAC sources."""

import argparse
import hashlib
import html
import json
from pathlib import Path
import random
import re
import subprocess
from urllib.parse import urlsplit


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def dump(path, record):
    path.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")


def verified_flac(root, track):
    digest = track["sha256"].lower()
    if track["codec"] != "flac" or len(digest) != 64:
        raise ValueError("Expected a previously verified FLAC")
    license_url = urlsplit(track["license"])
    if license_url.hostname != "creativecommons.org" or not license_url.path.startswith(
        ("/licenses/by/", "/licenses/by-sa/", "/publicdomain/zero/")
    ):
        raise ValueError(f"No eligible adaptation license for {track['id']}")
    path = root / (track["id"] + ".flac")
    with path.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != digest:
            raise ValueError(f"Source checksum differs for {track['id']}")
    return path


def measure(ffmpeg, path):
    proc = subprocess.run([
        ffmpeg, "-nostdin", "-hide_banner", "-i", path,
        "-af", "ebur128=peak=true", "-f", "null", "-"
    ], capture_output=True, text=True, check=True)
    integrated = re.findall(r"I:\s*([-\d.]+)\s*LUFS", proc.stderr)
    peak = re.findall(r"True peak:\s+Peak:\s*([-\d.]+)\s*dBFS", proc.stderr)
    if not integrated or not peak:
        raise ValueError(f"Cannot match loudness for {path.name}")
    return float(integrated[-1]), float(peak[-1])


def make_batch(root, number, rows, rng, ffmpeg):
    directory = root / f"batch-{number:02d}"
    directory.mkdir()
    page, manifest, key = [], [], {}
    for index, arms, tracks in rows:
        rng.shuffle(arms)
        measurements = [measure(ffmpeg, path) for path, _ in arms]
        target = min(-23.0, *(loudness - peak - 1.0 for loudness, peak in measurements))
        entries = []
        for option, ((path, identity), (loudness, _)) in enumerate(zip(arms, measurements), 1):
            blind_id = f"{index:02d}-{option:02d}"
            name = f"{blind_id}.wav"
            subprocess.run([
                ffmpeg, "-nostdin", "-loglevel", "error", "-i", path,
                "-map_metadata", "-1", "-af", f"volume={target - loudness:.3f}dB",
                "-c:a", "pcm_f32le", directory / name
            ], check=True)
            entries.append({"candidate_id": blind_id, "audio": name})
            key[blind_id] = identity
        manifest.append({"case": index, "options": entries, "target_lufs": target})
        players = "".join(
            f'<label>Option {option} <audio controls preload="none" src="{html.escape(entry["audio"])}"></audio></label>'
            for option, entry in enumerate(entries, 1)
        )
        page.append(f"<section><h2>Transition {index}</h2>{players}</section>")
    dump(directory / "manifest.json", {"schema_version": 1, "human_mos": "PENDING_HUMAN_VALIDATION", "cases": manifest})
    dump(directory / "answer-key.json", key)
    dump(directory / "source-credits.json", {str(index): tracks for index, _, tracks in rows})
    (directory / "index.html").write_text(
        f'<!doctype html><meta charset="utf-8"><title>AutoMix Batch {number:02d}</title>'
        f'<style>body{{max-width:66rem;margin:2rem auto;padding:1rem;font:1rem system-ui}}'
        f'section{{margin-top:2rem}}label{{display:inline-grid;gap:.5rem;margin:0 1rem 1rem 0}}</style>'
        f'<h1>AutoMix Batch {number:02d}</h1>' + "".join(page),
        encoding="utf-8",
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("sources", type=Path)
    parser.add_argument("v2_listening", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--top-k", type=int, default=8, choices=range(1, 33))
    parser.add_argument("--limit", type=int)
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    rows_06, rows_07, failures = [], [], []
    cases = load(args.v2_listening / "answer-key.json")["cases"]
    for index, case in enumerate(cases[:args.limit], 1):
        try:
            a, b = [verified_flac(args.sources, track) for track in case["tracks"]]
            pair_dir = args.output / "pairs" / f"{index:02d}"
            subprocess.run([args.engine, "--automix-candidates", a, b, pair_dir, str(args.top_k)], check=True)
            report = load(pair_dir / "engine-report.json")
            requests = {row["candidate_id"]: row for row in load(pair_dir / "evaluation-requests.json")}
            selected = report["provisional_selection"]
            if not selected:
                raise ValueError("No candidate passed the deterministic checks")
            paths = {key: pair_dir / value["render"]["path"] for key, value in requests.items()}
            v3_arms = [(paths[item["id"]], item["id"]) for item in report["items"] if item["technical"]["passed"]]
            if len(v3_arms) >= 2:
                rows_07.append((index, v3_arms, case["tracks"]))
            item = next(item for item in report["items"] if item["id"] == selected)
            if item["candidate"]["fixed"]:
                raise ValueError("Selected candidate is a fixed baseline")
            names = ["fixed_crossfade", "hybrid_smart_mix", "automix_v2"]
            known = [(args.v2_listening / file, identity) for file, identity in zip(case["files"], names, strict=True)]
            if not all(path.is_file() for path, _ in known):
                raise ValueError("An earlier baseline render is missing")
            rows_06.append((index, [*known, (paths[selected], "automix_v3:" + selected)], case["tracks"]))
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            failures.append({"case": index, "reason": str(error)})
    rng = random.Random(20261212)
    if rows_06:
        make_batch(args.output, 6, rows_06, rng, args.ffmpeg)
    if rows_07:
        make_batch(args.output, 7, rows_07, rng, args.ffmpeg)
    dump(args.output / "build-report.json", {
        "batch_06_pairs": len(rows_06), "batch_07_pairs": len(rows_07), "failures": failures,
    })
    if not rows_06 and not rows_07:
        raise SystemExit("No eligible listening cases")


if __name__ == "__main__":
    main()

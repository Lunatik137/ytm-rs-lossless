"""Prepare real ONNX beat grids and calibrated probabilities for the all-pairs Android planner benchmark."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import numpy as np
import onnxruntime as ort

ARTIFACTS = {
    "beat_this.onnx": "926847099887de0d577509824846c89797b02fb28e35fc004c3add149c465891",
    "logmel.onnx": "161bf43d3c258a3f5e98c609721dca6d259b8c75404a56c4c135ddd36dcdd8ad",
}


def verified(path: Path, expected: str) -> int:
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
            raise ValueError(f"Unexpected SHA-256 for {path}")
    return path.stat().st_size


def track_logits(tracker, spectrum):
    if len(spectrum) > 1488:
        raise ValueError("Excerpt too long for the single-chunk comparison")
    padded = np.pad(spectrum, ((6, 6), (0, 0)))[None, :, :]
    output = tracker.run(["beat", "downbeat"], {"spect": padded})
    return [value[0, 6:-6] for value in output]


def sigmoid(x: float) -> float:
    x = max(-40.0, min(40.0, float(x)))
    return 1.0 / (1.0 + float(np.exp(-x)))


def postprocess_runtime(beat_logits: np.ndarray, downbeat_logits: np.ndarray):
    def peaks(logits: np.ndarray):
        merged = []
        mean = 0.0
        count = 0
        last_at = -10**9
        n = len(logits)
        for at in range(n):
            v = float(logits[at])
            if v <= 0.0 or not np.isfinite(v):
                continue
            lo = max(0, at - 3)
            hi = min(n, at + 4)
            if np.any(logits[lo:hi] > v):
                continue
            if count > 0 and at - last_at > 1:
                merged.append(mean)
                count = 0
            last_at = at
            count += 1
            mean = float(at) if count == 1 else mean + (at - mean) / count
        if count > 0:
            merged.append(mean)
        return merged

    beats = peaks(beat_logits)
    db_peaks = peaks(downbeat_logits)
    if beats:
        downbeats = []
        seen = set()
        for d in db_peaks:
            snapped = min(beats, key=lambda b: abs(b - d))
            if snapped not in seen:
                seen.add(snapped)
                downbeats.append(snapped)
    else:
        downbeats = db_peaks

    def local_prob(logits: np.ndarray, frames):
        n = len(logits)
        out = []
        for frame in frames:
            idx = max(0, min(n - 1, int(round(frame))))
            lo = max(0, idx - 1)
            hi = min(n, idx + 2)
            out.append(sigmoid(np.max(logits[lo:hi])))
        return out

    return (
        [f * 20.0 for f in beats],
        [f * 20.0 for f in downbeats],
        local_prob(beat_logits, beats),
        local_prob(downbeat_logits, beats),
    )


def run_pcm_worker(model_dir, input_path, output_path):
    """One bounded native-decode excerpt from the desktop analysis worker."""
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    options.inter_op_num_threads = 1
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_EXTENDED
    print("checking model checksums", file=sys.stderr, flush=True)
    for filename, checksum in ARTIFACTS.items():
        verified(model_dir / filename, checksum)
    audio = np.fromfile(input_path, dtype="<f4")
    if not 4 * 22050 <= audio.size <= 16 * 22050 or not np.isfinite(audio).all():
        raise ValueError(f"Invalid PCM analysis window, {audio.size} samples")
    print(f"loading ONNX, {audio.size} source samples", file=sys.stderr, flush=True)
    mel, tracker = [ort.InferenceSession(str(model_dir / name), options, providers=["CPUExecutionProvider"])
                    for name in ("logmel.onnx", "beat_this.onnx")]
    print("running ONNX", file=sys.stderr, flush=True)
    spect, = mel.run(None, {"audio": audio})
    beat, downbeat = track_logits(tracker, spect)
    beats, downbeats, beat_probs, downbeat_probs = postprocess_runtime(beat, downbeat)
    output_path.write_text(json.dumps(dict(beats=beats, downbeats=downbeats,
                                           beatProbs=beat_probs, downbeatProbs=downbeat_probs),
                                     allow_nan=False), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("sources", type=Path)
    parser.add_argument("ffmpeg", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    for name, sha in ARTIFACTS.items():
        verified(args.models / name, sha)
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    mel, tracker = [ort.InferenceSession(str(args.models / model), options, providers=["CPUExecutionProvider"])
                    for model in ("logmel.onnx", "beat_this.onnx")]
    args.output.mkdir(parents=True, exist_ok=True)
    entries = []
    paths = sorted(path for path in args.sources.iterdir() if path.suffix.lower() in {".mp3", ".flac"})
    for position, path in enumerate(paths, 1):
        with path.open("rb") as source:
            source_sha = hashlib.file_digest(source, "sha256").hexdigest()
        for edge, seconds in (("head", 12), ("tail", 16)):
            config = dict(source_sha256=source_sha, edge=edge, seconds=seconds, models=ARTIFACTS,
                          front_end="ffmpeg-mono-22050-f32le", postprocessor="peak-v2")
            key = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
            dst = args.output / f"{key}.json"
            if dst.is_file():
                data = json.loads(dst.read_text(encoding="utf-8"))
            else:
                seek = ["-sseof", f"-{seconds}"] if edge == "tail" else []
                raw = subprocess.check_output([str(args.ffmpeg), "-v", "error", "-nostdin", *seek,
                    "-i", str(path), "-t", str(seconds), "-ac", "1", "-ar", "22050", "-f", "f32le", "pipe:1"])
                audio = np.frombuffer(raw, dtype="<f4")
                spec, = mel.run(None, {"audio": audio})
                b_logits, db_logits = track_logits(tracker, spec)
                beats_ms, downbeats_ms, beat_probs, db_probs = postprocess_runtime(b_logits, db_logits)
                data = dict(config, beats_ms=beats_ms, downbeats_ms=downbeats_ms,
                            beat_probs=beat_probs, downbeat_probs=db_probs)
                partial = dst.with_suffix(".partial")
                partial.write_text(json.dumps(data), encoding="utf-8")
                partial.replace(dst)
            entries.append((
                path.name,
                edge,
                "|".join(f"{x:.4f}" for x in data["beats_ms"]),
                "|".join(f"{x:.4f}" for x in data["downbeats_ms"]),
                "|".join(f"{x:.4f}" for x in data["beat_probs"]),
                "|".join(f"{x:.4f}" for x in data["downbeat_probs"]),
            ))
        if position % 20 == 0 or position == len(paths):
            print(f"{position}/{len(paths)} tracks", flush=True)
    with (args.output / "grids.csv").open("w", newline="", encoding="utf-8") as output:
        writer = csv.writer(output)
        writer.writerow(("file", "edge", "beats_ms", "downbeats_ms", "beat_probs", "downbeat_probs"))
        writer.writerows(entries)


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--pcm-worker":
        run_pcm_worker(*(Path(arg) for arg in sys.argv[2:]))
    else:
        main()

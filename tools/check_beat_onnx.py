"""Compare the pinned Beat This! ONNX export to the released PyTorch checkpoint."""
import argparse
from collections import defaultdict
import csv
import hashlib
from io import BytesIO
import json
from pathlib import Path
import random
import statistics
import subprocess
import time
import zipfile

import numpy as np
import onnxruntime as ort
import torch
from beat_this.inference import Audio2Frames, Postprocessor

from score_groove_rhythm import evaluate, midi_grid


ARTIFACTS = {
    "beat_this.onnx": "926847099887de0d577509824846c89797b02fb28e35fc004c3add149c465891",
    "logmel.onnx": "161bf43d3c258a3f5e98c609721dca6d259b8c75404a56c4c135ddd36dcdd8ad",
}
CHECKPOINT = "8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"


def verified(path, expected):
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
            raise ValueError(f"Unexpected SHA-256 for {path}")
    return path.stat().st_size


def timed(fn):
    started = time.perf_counter()
    cpu_started = time.process_time()
    output = fn()
    return output, (time.perf_counter() - started) * 1000, (time.process_time() - cpu_started) * 1000


def track_logits(tracker, spectrum):
    # Upstream pads both borders of short, single-chunk excerpts.
    if len(spectrum) > 1488:
        raise ValueError("Excerpt too long for the single-chunk comparison")
    padded = np.pad(spectrum, ((6, 6), (0, 0)))[None, :, :]
    output = tracker.run(["beat", "downbeat"], {"spect": padded})
    return [value[0, 6:-6] for value in output]


def score_pair(reference, candidate, truth, peaks):
    grids = peaks(*(torch.from_numpy(value) for value in candidate))
    return dict(same_events=[bool(np.array_equal(a, b)) for a, b in zip(peaks(*reference), grids)],
                max_logit_error=[float(np.max(np.abs(x - y.numpy()))) for x, y in zip(candidate, reference)],
                truth_metrics=[evaluate(a, b) for a, b in zip(truth, grids)])


def gtzan_results(spectrograms, annotations, reference, tracker, peaks):
    results = []
    groups = defaultdict(list)
    with np.load(spectrograms) as spectra, zipfile.ZipFile(annotations) as labels:
        for key in sorted(spectra.files):
            identity = key.split("/")[0]
            groups[identity.split("_")[1]].append((identity, key))
        rng = random.Random(137)
        for genre, tracks in sorted(groups.items()):
            for identity, key in rng.sample(tracks, 2):
                spec = spectra[key].astype(np.float32)
                annotation_path = f"beat_this_annotations-1.0/gtzan/annotations/beats/{identity}.beats"
                beat_times, beats_in_bar = np.loadtxt(BytesIO(labels.read(annotation_path)), unpack=True)
                for edge, offset in (("head", 0), ("tail", len(spec) - 600)):
                    segment = spec[offset:offset + 600]
                    relative_beats = beat_times - offset / 50
                    truth = relative_beats, relative_beats[beats_in_bar == 1]
                    ref, torch_ms, _ = timed(lambda: reference.spect2frames(torch.from_numpy(segment)))
                    candidate, onnx_ms, _ = timed(lambda: track_logits(tracker, segment))
                    results.append(dict(track=identity, genre=genre, edge=edge, onnx_ms=onnx_ms, torch_ms=torch_ms,
                                        **score_pair(ref, candidate, truth, peaks)))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("groove", type=Path)
    parser.add_argument("ffmpeg", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--gtzan", nargs=2, type=Path, metavar=("SPECTROGRAMS", "ANNOTATIONS"))
    args = parser.parse_args()

    sizes = {name: verified(args.models / name, sha) for name, sha in ARTIFACTS.items()}
    sizes["checkpoint"] = verified(args.checkpoint, CHECKPOINT)
    torch.set_num_threads(4)
    reference = Audio2Frames(str(args.checkpoint), device="cpu")
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    options.inter_op_num_threads = 1
    mel, tracker = [ort.InferenceSession(str(args.models / name), options, providers=["CPUExecutionProvider"])
                    for name in ("logmel.onnx", "beat_this.onnx")]
    peaks = Postprocessor(type="minimal")
    results = []
    with (args.groove / "manifest.csv").open(newline="", encoding="utf-8-sig") as source:
        for track in csv.DictReader(source):
            raw = subprocess.check_output([str(args.ffmpeg), "-nostdin", "-v", "error",
                "-i", str(args.groove / track["audio"]), "-t", "12", "-ac", "1", "-ar", "22050",
                "-f", "f32le", "pipe:1"])
            signal = np.frombuffer(raw, dtype="<f4").copy()

            def run_onnx():
                spectrum, = mel.run(None, {"audio": signal})
                return track_logits(tracker, spectrum)

            ref, torch_ms, torch_cpu_ms = timed(lambda: reference(signal, 22050))
            candidate, onnx_ms, onnx_cpu_ms = timed(run_onnx)
            truth = midi_grid(args.groove / track["midi"], track["meter"])
            results.append(dict(file=track["audio"], split=track["split"], meter=track["meter"],
                onnx_ms=onnx_ms, torch_ms=torch_ms, onnx_cpu_ms=onnx_cpu_ms, torch_cpu_ms=torch_cpu_ms,
                **score_pair(ref, candidate, truth, peaks)))
    held = [row for row in results if row["split"] == "test"]
    summary = dict(rows=len(results), all_equal=sum(all(row["same_events"]) for row in results),
                   held_out_rows=len(held), onnx_median_ms=statistics.median(x["onnx_ms"] for x in held),
                   torch_median_ms=statistics.median(x["torch_ms"] for x in held))
    report = dict(summary=summary, file_sizes=sizes, onnxruntime=ort.__version__,
                  torch=torch.__version__, tracks=results)
    if args.gtzan:
        report["gtzan"] = gtzan_results(*args.gtzan, reference, tracker, peaks)
    args.output.write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(summary))


if __name__ == "__main__":
    main()

"""Translate trusted Agent 1 checkpoint inference into the blind v1 contract."""

import argparse
import hashlib
import itertools
import json
import os
import math
from pathlib import Path
import re
import struct
import sys


def asset(root, descriptor):
    path = descriptor["path"]
    if not re.fullmatch(r"audio/[a-zA-Z0-9-]+[.]wav", path):
        raise ValueError("Invalid audio asset path")
    path = (root / path).resolve()
    if not path.is_relative_to(root):
        raise ValueError("Audio asset escapes the batch")
    with path.open("rb") as stream:
        header = stream.read(44)
    size, rate, frames = path.stat().st_size, descriptor["sample_rate_hz"], descriptor["frames"]
    if (descriptor["format"] != "wav_float32_le" or descriptor["channels"] != 2
            or not isinstance(rate, int) or rate <= 0 or not isinstance(frames, int) or frames <= 0
            or size != 44 + frames * 8 or len(header) != 44
            or header[:4] != b"RIFF" or header[8:16] != b"WAVEfmt " or header[36:40] != b"data"
            or struct.unpack_from("<HHI", header, 20) != (3, 2, rate)
            or struct.unpack_from("<IHHI", header, 28)[:3] != (rate * 8, 8, 32)
            or struct.unpack_from("<I", header, 40)[0] != frames * 8):
        raise ValueError("WAV does not match the contract")
    return path


def requests(path):
    rows = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(rows, list) or not 1 <= len(rows) <= 32:
        raise ValueError("Expected 1–32 requests")
    seen = set()
    root = path.resolve().parent
    allowed = {
        "schema_version", "candidate_id", "capture_type", "source_a", "source_b",
        "source_a_excerpt_start_ms", "source_b_excerpt_start_ms", "render",
        "mix_out_source_ms", "mix_in_source_ms", "before", "transition", "after",
    }
    for row in rows:
        key = row["candidate_id"]
        if (row.keys() != allowed or row["schema_version"] != 1 or key in seen
                or not re.fullmatch("[0-9a-f]{64}", key)
                or row["capture_type"] != "offline_production_dsp_primitives"):
            raise ValueError("Invalid or duplicate blind request")
        seen.add(key)
        for name in ("source_a", "source_b"):
            asset(root, row[name])
        path = asset(root, row["render"])
        start, end = (row["transition"][name] for name in ("start_frame", "end_frame"))
        frames, rate = (row["render"][name] for name in ("frames", "sample_rate_hz"))
        if (not 0 < start < end < frames
                or row["before"] != {"start_frame": 0, "end_frame": start}
                or row["after"] != {"start_frame": end, "end_frame": frames}):
            raise ValueError("Invalid render clock spans")
        yield key, path, start / rate, end / rate, frames / rate


def listening_items(manifest):
    payload = json.loads(manifest.read_text(encoding="utf-8"))
    if payload["schema_version"] != 1:
        raise ValueError("Unsupported listening manifest")
    root = manifest.resolve().parent
    seen = set()
    for item in payload["items"]:
        key, name, timing = (item[field] for field in ("sample_id", "path", "transition_s"))
        if (key in seen or not re.fullmatch("[0-9a-f]{64}", key)
                or not re.fullmatch(rf"audio/{key}\.(?:wav|flac)", name)):
            raise ValueError("Invalid listening asset identity")
        path = (root / name).resolve()
        if not path.is_relative_to(root):
            raise ValueError("Listening asset escapes the batch")
        if item["timing_mode"] == "known":
            start, end = timing
            if not (math.isfinite(start) and math.isfinite(end) and 0 < start < end):
                raise ValueError("Invalid listening window")
        elif item["timing_mode"] == "audio_only" and timing is None:
            start, end = None, None
        else:
            raise ValueError("Invalid timing provenance")
        seen.add(key)
        yield key, path, start, end, item["audio_sha256"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("requests", type=Path)
    parser.add_argument("responses", type=Path)
    parser.add_argument("model_version", help="Full SHA-256 of the trusted checkpoint")
    parser.add_argument("--evaluator-source", type=Path, required=True)
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--listening", action="store_true", help="Read the blind listening manifest instead of a pair contract")
    parser.add_argument("--offset", type=int, default=0)
    parser.add_argument("--limit", type=int, default=4, help="Maximum listening items per invocation")
    args = parser.parse_args()
    if args.offset < 0 or not 1 <= args.limit <= 32:
        parser.error("invalid listening slice")
    items = (list(itertools.islice(listening_items(args.requests), args.offset, args.offset + args.limit))
             if args.listening else list(requests(args.requests)))
    if not items:
        raise ValueError("No items in evaluation slice")
    if args.listening:
        for _, path, _, _, checksum in items:
            with path.open("rb") as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() != checksum:
                    raise ValueError("Listening asset checksum mismatch")
    with args.checkpoint.open("rb") as checkpoint:
        digest = hashlib.file_digest(checkpoint, "sha256").hexdigest()
    if digest != args.model_version:
        raise ValueError("Model version mismatch")
    os.environ["CUDA_VISIBLE_DEVICES"] = ""
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(args.evaluator_source.resolve()))
    import torch
    from automix_eval.config import DIMENSION_WEIGHTS
    from evaluation.evaluator import AutoMixQualityEvaluator
    from feature_extraction import embeddings, musical_features

    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    cache = args.responses.resolve().parent / "evaluator-cache" / digest
    embeddings.EMBEDDINGS_CACHE_DIR = cache / "embeddings"
    musical_features.FEATURES_CACHE_DIR = cache / "features"
    evaluator = AutoMixQualityEvaluator(args.checkpoint)
    # Load offline first so missing embeddings cannot silently lower the input quality.
    evaluator.embedder._load_mert()
    evaluator.embedder._load_clap()
    if evaluator.embedder.mert_status != "loaded" or evaluator.embedder.clap_status != "loaded":
        raise RuntimeError("Checkpoint requires the original MERT and CLAP embeddings in the local cache")
    native, responses = {}, {}
    for key, path, start, end, duration in items:
        value = evaluator.evaluate_clip(path, t_in_s=start, t_out_s=end, blind_id=key)
        if args.listening:
            responses[key] = {
                "sample_id": key, "model_version": digest, "use": "shadow_only",
                "timing_mode": "known" if start is not None else "audio_only",
                "observation": {name: data for name, data in value.items() if not name.startswith("_")},
            }
            continue
        native[key] = value
        responses[key] = {
            "schema_version": 1, "candidate_id": key, "evaluator_type": "learned", "model_version": digest,
            "technical_pass": not value["hard_gate_failures"],
            "musical_quality": value["musical_score_100"] / 100,
            "dimension_scores": {name: score / DIMENSION_WEIGHTS[name] for name, score in value["dimension_scores"].items()},
            "confidence": value["confidence"], "uncertainty": 1 - value["confidence"],
            "failure_timestamps_s": [event["t_start_s"] for event in value["failure_timestamps"]
                                     if 0 <= event["t_start_s"] <= duration],
            "diagnostic_evidence": [{"verdict": value["verdict"], "is_ood": value["is_ood"],
                                     "evaluator_release": value["evaluator_version"],
                                     "ensemble_std_points": value["ensemble_std"],
                                     "hard_gate_failures": value["hard_gate_failures"]},
                                    *value["failure_timestamps"]],
            "pairwise_preferences": [], "recommended_changes": value["recommended_improvements"],
        }
    for a, b in itertools.combinations(native, 2):
        result = evaluator.compare_pair(native[a], native[b])
        if result["decision"] in {"A_BETTER", "B_BETTER"}:
            probability = result["prob_a_better"]
            responses[a]["pairwise_preferences"].append({"other_candidate_id": b, "probability_preferred": probability})
            responses[b]["pairwise_preferences"].append({"other_candidate_id": a, "probability_preferred": 1 - probability})
    temp = args.responses.with_suffix(".tmp")
    temp.write_text(json.dumps(list(responses.values()), indent=2, allow_nan=False), encoding="utf-8")
    temp.replace(args.responses)


if __name__ == "__main__":
    main()

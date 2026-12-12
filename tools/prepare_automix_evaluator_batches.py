"""Export content-addressed blind listening inputs. Existing batches are read-only."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil


AUDIO = {".wav", ".flac"}
BATCHES = (
    "mix-benchmark/listening-batch-02",
    "mix-benchmark/listening-batch-03",
    "mix-benchmark/listening-batch-04",
    "automix-v2-research/listening",
    "automix-v2-research/listening-batch-05",
    "automix-v3/listening-pilot/batch-06",
    "automix-v3/listening-pilot/batch-07",
)


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def dump(path, value):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2), encoding="utf-8")
    temp.replace(path)


def known_timing(batch, audio):
    if batch.name not in ("batch-06", "batch-07"):
        return None
    identity = read(batch / "answer-key.json").get(audio.stem, "")
    key = identity.removeprefix("automix_v3:")
    pair = audio.stem.partition("-")[0]
    folder = batch.parent / "pairs" / pair
    if len(key) != 64 or not (folder / "evaluation-requests.json").is_file():
        return None
    match = next((item for item in read(folder / "evaluation-requests.json") if item["candidate_id"] == key), None)
    if match is None:
        return None
    # These listening copies have gain-only normalization. Check the frame
    # geometry before borrowing the original render's sample boundaries.
    with audio.open("rb") as source:
        import struct
        header = source.read(12)
        if header[:4] != b"RIFF" or header[8:] != b"WAVE":
            return None
        rate, frame_size = 0, 0
        while chunk := source.read(8):
            if len(chunk) != 8:
                break
            kind, size = struct.unpack("<4sI", chunk)
            if kind == b"fmt " and size >= 16:
                _, _, rate, _, frame_size, _ = struct.unpack("<HHIIHH", source.read(16))
                source.seek(size - 16 + size % 2, 1)
            elif kind == b"data":
                if rate != match["render"]["sample_rate_hz"] or not frame_size or size != match["render"]["frames"] * frame_size:
                    return None
                return [match["transition"][field] / rate for field in ("start_frame", "end_frame")]
            else:
                source.seek(size + size % 2, 1)
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("existing_target", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    (args.output / "audio").mkdir()
    items, private_index, missing = {}, [], []
    for cohort in BATCHES:
        batch = args.existing_target / cohort
        if not batch.is_dir():
            missing.append(cohort)
            continue
        for path in sorted(batch.rglob("*")):
            if (not path.is_file() or path.suffix.lower() not in AUDIO
                    or "render-cache" in path.relative_to(batch).parts):
                continue
            with path.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
            window = known_timing(batch, path)
            key = hashlib.sha256(json.dumps([digest, window]).encode()).hexdigest()
            if key not in items:
                relative = Path("audio") / (key + path.suffix.lower())
                output = args.output / relative
                try:
                    os.link(path, output)
                except OSError:
                    shutil.copyfile(path, output)
                items[key] = {
                    "sample_id": key, "path": relative.as_posix(),
                    "timing_mode": "known" if window else "audio_only",
                    "transition_s": window, "audio_sha256": digest,
                }
            private_index.append({"sample_id": key, "cohort": cohort, "file": path.relative_to(batch).as_posix()})
    if not items:
        raise SystemExit("No listening audio found")
    dump(args.output / "blind-listening.json", {"schema_version": 1, "items": [items[key] for key in sorted(items)]})
    dump(args.output / "local-index.json", {"items": private_index, "missing_cohorts": missing})
    print(f"{len(items)} blind items, {sum(item['transition_s'] is not None for item in items.values())} exact transition windows")


if __name__ == "__main__":
    main()

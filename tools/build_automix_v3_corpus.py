"""Inventory local licensed FLACs independently of evaluator labels."""

import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
from urllib.parse import urlsplit


def normalize_id(value):
    value = str(value or "").lower().strip()
    return str(int(value)) if value.isdecimal() else value


def streaminfo(path):
    with path.open("rb") as stream:
        header = stream.read(42)
        if len(header) != 42 or header[:4] != b"fLaC" or header[4] & 127 or int.from_bytes(header[5:8], "big") != 34:
            raise ValueError("Invalid FLAC STREAMINFO")
        packed = int.from_bytes(header[18:26], "big")
        rate = packed >> 44
        if not rate:
            raise ValueError("Missing source sample rate")
        stream.seek(0)
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    frames = packed & ((1 << 36) - 1)
    return {
        "sha256": digest, "codec": "flac", "sample_rate_hz": rate,
        "channels": ((packed >> 41) & 7) + 1, "bit_depth": ((packed >> 36) & 31) + 1,
        "duration_s": frames / rate if frames else None,
        "container_average_bps": round(path.stat().st_size * 8 * rate / frames) if frames else None,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sources", type=Path)
    parser.add_argument("provenance_csv", type=Path)
    parser.add_argument("evaluator_manifest", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    raw = args.evaluator_manifest.read_bytes()
    evaluator = json.loads(raw)
    blocked = {normalize_id(row[key]) for row in evaluator["samples"] for key in ("track_a_id", "track_b_id")}
    tracks, rejected = [], []
    with args.provenance_csv.open(encoding="utf-8-sig", newline="") as source:
        for row in csv.DictReader(source):
            track_id = row["id"]
            if not re.fullmatch("[a-zA-Z0-9-]+", track_id):
                raise ValueError("Invalid track ID")
            path = args.sources / f"{track_id}.flac"
            if not path.is_file():
                continue
            license_url = urlsplit(row["license"])
            if license_url.hostname != "creativecommons.org" or not license_url.path.startswith(
                    ("/licenses/by/", "/licenses/by-sa/", "/publicdomain/zero/")):
                rejected.append({"id": track_id, "reason": "license_needs_review"})
                continue
            metadata = streaminfo(path)
            if metadata["sha256"] != row["sha256"].strip().lower() or metadata["bit_depth"] < 16:
                rejected.append({"id": track_id, "reason": "checksum_or_bit_depth"})
                continue
            tracks.append({
                **{key: row[key] for key in ("id", "title", "artist", "genre", "provider", "license", "source")},
                **metadata,
                "file": path.name, "evaluator_exact_id_overlap": normalize_id(track_id) in blocked,
                "recording_family_status": "requires_alias_and_fingerprint_review",
                "use": "engine_technical_checks_only",
            })
    tracks.sort(key=lambda track: (-track["bit_depth"], track["id"]))
    args.output.write_text(json.dumps({
        "schema_version": 1, "evaluator_manifest_sha256": hashlib.sha256(raw).hexdigest(),
        "tracks": tracks, "rejected": rejected,
        "independent_holdout": [],
    }, indent=2, ensure_ascii=False), encoding="utf-8")


if __name__ == "__main__":
    main()

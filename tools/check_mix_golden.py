"""Check the two directed planner cases and the preserved Human Pilot artifacts."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path


def digest(path):
    with path.open("rb") as src:
        return hashlib.file_digest(src, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("actual_csv", type=Path)
    parser.add_argument("source_dir", type=Path)
    parser.add_argument("render_dir", type=Path)
    parser.add_argument("--reviewed-direction", type=Path)
    args = parser.parse_args()
    saved = json.loads(args.snapshot.read_text(encoding="utf-8-sig"))
    with args.actual_csv.open(encoding="utf-8-sig", newline="") as src:
        observed = {(r["from"], r["to"]): r for r in csv.DictReader(src)}
    for version in saved["source_sha256"]:
        assert digest(args.source_dir / f'{int(version["id"]):06d}.mp3') == version["sha256"], version
    for artifact in saved["artifacts"]:
        assert digest(args.render_dir / artifact["file"]) == artifact["sha256"], artifact
    reviewed = json.loads(args.reviewed_direction.read_text(encoding="utf-8-sig")) if args.reviewed_direction else None
    if reviewed:
        assert any((row["from"], row["to"]) == (reviewed["from"], reviewed["to"])
                   for row in saved["directions"]), reviewed
    for expected in saved["directions"]:
        pair = expected["from"], expected["to"]
        if reviewed and pair == (reviewed["from"], reviewed["to"]):
            assert expected["strategy"] == reviewed["previous_strategy"], reviewed
            expected = reviewed["expected"]
        actual = observed[pair]
        assert actual.get("strategy", actual.get("kind")) == expected["strategy"], (pair, actual)
        for field in ("overlap_ms", "entry_ms"):
            assert actual[field] == expected[field], (pair, field, actual[field], expected[field])
        ratio = actual.get("stretch_ratio", actual.get("tempo_ratio"))
        assert math.isclose(float(ratio), float(expected["stretch_ratio"]), abs_tol=0.00001), (pair, ratio)
        print(f"{pair[0]} -> {pair[1]}: {expected['strategy']} verified")
    print("Source and Human Pilot audio hashes verified")


if __name__ == "__main__":
    main()

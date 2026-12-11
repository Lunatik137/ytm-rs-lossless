"""Summarize structured planner decisions against the benchmark manifests."""
import argparse
from collections import Counter, defaultdict
import csv
import json
import random
from pathlib import Path


def read(path):
    with path.open(encoding="utf-8-sig", newline="") as handle:
        return list(csv.DictReader(handle))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("decisions", type=Path)
    parser.add_argument("fma", type=Path)
    parser.add_argument("house", type=Path)
    parser.add_argument("summary", type=Path)
    args = parser.parse_args()
    metadata = {r["id"].zfill(6) + ".mp3": r for r in read(args.fma)}
    metadata.update({r["id"] + ".flac": r for r in read(args.house)})
    rows = read(args.decisions)
    all_keys = {(r["from"], r["to"]) for r in rows}
    expected = {(a, b) for a in metadata for b in metadata if a != b}
    if len(rows) != len(all_keys) or all_keys != expected:
        raise ValueError("Missing, duplicate, or unknown directed pairs")
    random_sample = set(random.Random(413).sample(sorted(expected), min(1000, len(expected))))
    groups = defaultdict(Counter)
    available = set(rows[0])
    by_split = defaultdict(Counter)
    blockers = Counter()
    excluded_by = Counter()
    for r in rows:
        a, b = metadata[r["from"]], metadata[r["to"]]
        labels = ["all", "same_genre" if a["genre"] == b["genre"] else "cross_genre"]
        if (r["from"], r["to"]) in random_sample:
            labels.append("random_1000")
        flags = [name for name in ("missing_analysis", "missing_tempo", "weak_tail", "weak_head",
                                  "stretch_rejected", "tonal_conflict") if r[name] == "true"]
        if r.get("unstable_tempo") == "true":
            flags.append("unstable_tempo")
            labels.append("variable_tempo_proxy")
        if r.get("tail_meter") not in (None, "", "null") and r["tail_meter"] == r["head_meter"] and int(r["tail_section_count"]) and int(r["head_section_count"]):
            labels.append("section_boundary_proxy")
        for playlist in filter(None, r.get("playlist_sample", "").split("|")):
            groups["playlist_" + playlist][r["strategy"]] += 1
        blockers.update(flags)
        if len(flags) == 1:
            excluded_by.update(flags)
        tempo = r["missing_tempo"] == r["stretch_rejected"] == "false"
        ka, kb = r["tail_key"], r["head_key"]
        def relative_major(key):
            return (int(key[:-1]) + (3 if key[-1] == "m" else 0)) % 12
        harmony = (ka and kb and min(float(r["tail_key_conf"]), float(r["head_key_conf"])) >= 0.12
                   and (relative_major(ka) - relative_major(kb)) % 12 in (0, 5, 7))
        if tempo:
            labels.append("bpm_compatible")
        if harmony:
            labels.append("harmonic_compatible")
        if tempo and harmony:
            labels.append("bpm_and_key_compatible")
        if r["tonal_conflict"] == "true" and tempo:
            labels.append("hard_negative_estimated_key_conflict")
        for label in labels:
            groups[label][r["strategy"]] += 1
        split = a["split"] if a["split"] == b["split"] else "cross_split"
        by_split[split][r["strategy"]] += 1
    report = dict(recordings=len(metadata), directed_pairs=len(rows), groups=groups,
                  splits=by_split, blocking_conditions=blockers, sole_blocking_condition=excluded_by,
                  missing_groups=["annotated_phrase_compatible", "vocal_collision", "annotated_variable_tempo"] +
                  ([] if "playlist_sample" in available else ["smart_reordered"]))
    args.summary.write_text(json.dumps(report, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()

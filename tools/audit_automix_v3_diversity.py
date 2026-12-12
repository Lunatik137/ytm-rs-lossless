"""Count distinct transition parameters and exact overlap PCM in a V3 batch."""

import argparse
from collections import Counter
import hashlib
from pathlib import Path

from automix_v3_evaluator_adapter import requests
from automix_v3_rank import read
import json


def audit(batch):
    paths = {key: path for key, path, _, _, _ in requests(batch / "evaluation-requests.json")}
    manifests = {row["candidate_id"]: row for row in read(batch / "evaluation-requests.json")}
    items = read(batch / "engine-report.json")["items"]
    incoming, outgoing, lengths, strategies, tempo_curves = (set() for _ in range(5))
    pcm = Counter()
    for item in items:
        if not item["technical"]["passed"]:
            continue
        key = item["id"]
        req = manifests[key]
        start, end = (req["transition"][name] for name in ("start_frame", "end_frame"))
        with paths[key].open("rb") as stream:
            stream.seek(44 + 8 * start)
            signature = hashlib.sha256(stream.read(8 * (end - start))).hexdigest()
        pcm[signature] += 1
        candidate, timeline = item["candidate"], item["candidate"]["timeline"]
        incoming.add(req["mix_in_source_ms"])
        outgoing.add(req["mix_out_source_ms"])
        lengths.add(end - start)
        strategies.add("fixed_crossfade" if candidate["fixed"] else timeline["strategy"])
        tempo_curves.add(tuple(round(row["tempoRatio"], 4) for row in timeline["sampledCurve"]))
    passed = sum(pcm.values())
    return {
        "candidates": len(items), "passing": passed,
        "incoming_cues_ms": sorted(incoming), "outgoing_cues_ms": sorted(outgoing),
        "overlap_lengths_frames": sorted(lengths), "strategies": sorted(strategies),
        "distinct_tempo_curves": len(tempo_curves), "distinct_overlap_pcm": len(pcm),
        "exact_overlap_pcm_duplicates": passed - len(pcm),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("batch", nargs="+", type=Path)
    args = parser.parse_args()
    print(json.dumps({str(path): audit(path) for path in args.batch}, indent=2))

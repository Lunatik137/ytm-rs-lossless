"""Rank one immutable V3 render batch with responses from a pinned evaluator."""

import argparse
import json
import math
from pathlib import Path


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def bounded_number(value, name, maximum=1.0):
    if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value <= maximum:
        raise ValueError(f"Invalid {name}")
    return value


def rank(batch, responses, model_version):
    requests = {row["candidate_id"]: row for row in read(batch / "evaluation-requests.json")}
    technical = {row["id"]: row["technical"]["passed"] for row in read(batch / "engine-report.json")["items"]}
    if not requests or requests.keys() != technical.keys():
        raise ValueError("Requests and engine report must describe the same candidate batch")
    results = {}
    for result in responses:
        key = result["candidate_id"]
        if (key not in requests or key in results or result["schema_version"] != 1
                or result["model_version"] != model_version or result["evaluator_type"] != "learned"):
            raise ValueError("Unknown or duplicate candidate, schema mismatch, or evaluator version mismatch")
        if type(result["technical_pass"]) is not bool:
            raise ValueError("technical_pass must be Boolean")
        for key_name in ("diagnostic_evidence", "recommended_changes"):
            if not isinstance(result[key_name], list):
                raise ValueError(f"{key_name} must be an array")
        for key_name in ("confidence", "uncertainty", "musical_quality"):
            bounded_number(result[key_name], key_name)
        for dimension, score in result["dimension_scores"].items():
            bounded_number(score, dimension)
        request = requests[key]
        duration = request["render"]["frames"] / request["render"]["sample_rate_hz"]
        for timestamp in result["failure_timestamps_s"]:
            bounded_number(timestamp, "failure timestamp", duration)
        for preference in result["pairwise_preferences"]:
            other = preference["other_candidate_id"]
            if other not in requests or other == key:
                raise ValueError("Unknown pairwise opponent")
            bounded_number(preference["probability_preferred"], "pairwise preference")
        results[key] = result
    if results.keys() != requests.keys():
        raise ValueError("Evaluator must respond to every candidate to rank this batch")
    eligible = [key for key in results if technical[key] and results[key]["technical_pass"]]
    eligible.sort(key=lambda key: (
        -results[key]["musical_quality"], results[key]["uncertainty"], -results[key]["confidence"], key
    ))
    return {
        "schema_version": 1,
        "model_version": model_version,
        "selected_candidate_id": eligible[0] if eligible else None,
        "ranking": eligible,
        "excluded_by_technical_gate": sorted(requests.keys() - set(eligible)),
        "recommended_changes": results[eligible[0]]["recommended_changes"] if eligible else [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("batch", type=Path)
    parser.add_argument("responses", type=Path)
    parser.add_argument("--model-version", required=True)
    args = parser.parse_args()
    print(json.dumps(rank(args.batch, read(args.responses), args.model_version), indent=2))


if __name__ == "__main__":
    main()

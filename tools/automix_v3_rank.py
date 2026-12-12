"""Rank one immutable V3 render batch with responses from a pinned evaluator."""

import argparse
import json
import math
from pathlib import Path


class ModelVersionMismatch(ValueError):
    pass


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def bounded_number(value, name, maximum=1.0):
    if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value <= maximum:
        raise ValueError(f"Invalid {name}")
    return value


def rank(batch, responses, model_version, *, min_confidence, max_uncertainty):
    requests = {row["candidate_id"]: row for row in read(batch / "evaluation-requests.json")}
    technical = {row["id"]: row["technical"]["passed"] for row in read(batch / "engine-report.json")["items"]}
    if not requests or requests.keys() != technical.keys():
        raise ValueError("Requests and engine report must describe the same candidate batch")
    results = {}
    for result in responses:
        key = result["candidate_id"]
        if result["model_version"] != model_version:
            raise ModelVersionMismatch("Evaluator version mismatch")
        if (key not in requests or key in results or result["schema_version"] != 1
                or result["evaluator_type"] != "learned"):
            raise ValueError("Unknown or duplicate candidate, or schema mismatch")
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
        opponents = set()
        for preference in result["pairwise_preferences"]:
            other = preference["other_candidate_id"]
            if other not in requests or other == key or other in opponents:
                raise ValueError("Unknown pairwise opponent")
            opponents.add(other)
            bounded_number(preference["probability_preferred"], "pairwise preference")
        results[key] = result
    if results.keys() != requests.keys():
        raise ValueError("Evaluator must respond to every candidate to rank this batch")
    technical_pass = {key for key in results if technical[key] and results[key]["technical_pass"]}
    eligible = [key for key in technical_pass if results[key]["confidence"] >= min_confidence
                and results[key]["uncertainty"] <= max_uncertainty
                and not any(isinstance(event, dict) and (event.get("is_ood") is True or event.get("verdict") == "UNCERTAIN")
                            for event in results[key]["diagnostic_evidence"])]
    eligible.sort(key=lambda key: (
        -results[key]["musical_quality"], results[key]["uncertainty"], -results[key]["confidence"], key
    ))
    winner = eligible[0] if eligible else None
    if winner and any(
        (key == winner and edge["other_candidate_id"] in eligible and edge["probability_preferred"] < 0.5)
        or (key != winner and edge["other_candidate_id"] == winner and edge["probability_preferred"] > 0.5)
        for key in eligible for edge in results[key]["pairwise_preferences"]
    ):
        winner = None
        status = "pairwise_ranking_disagreement"
    else:
        status = "selected" if winner else ("low_confidence" if technical_pass else "technical_failure")
    return {
        "schema_version": 1,
        "model_version": model_version,
        "status": status,
        "selected_candidate_id": winner,
        "ranking": eligible,
        "excluded_by_technical_gate": sorted(requests.keys() - technical_pass),
        "excluded_by_confidence": sorted(technical_pass - set(eligible)),
        "recommended_changes": results[winner]["recommended_changes"] if winner else [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("batch", type=Path)
    parser.add_argument("responses", type=Path)
    parser.add_argument("--model-version", required=True)
    parser.add_argument("--min-confidence", type=float, required=True)
    parser.add_argument("--max-uncertainty", type=float, required=True)
    args = parser.parse_args()
    observation = rank(args.batch, read(args.responses), args.model_version,
                       min_confidence=bounded_number(args.min_confidence, "min confidence"),
                       max_uncertainty=bounded_number(args.max_uncertainty, "max uncertainty"))
    observation["shadow_candidate_id"] = observation.pop("selected_candidate_id")
    observation["use"] = "shadow_only"
    print(json.dumps(observation, indent=2))


if __name__ == "__main__":
    main()

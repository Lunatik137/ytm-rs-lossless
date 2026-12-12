"""Exercise contract failure and abstention paths using an actual inference result."""

import argparse
from copy import deepcopy
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch

from automix_v3_evaluator_adapter import requests
from automix_v3_rank import rank, read
from automix_v3_search import evaluate, mutation_for


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("batch", type=Path)
    parser.add_argument("--model-version", required=True)
    args = parser.parse_args()
    response_file = args.batch / "responses.json"
    request = list(requests(args.batch / "evaluation-requests.json"))
    responses = read(response_file)
    assert len(request) == len(responses) == 1
    observed = responses[0]
    model = args.model_version

    def check(rows, *, confidence=0.55):
        return rank(args.batch, rows, model, min_confidence=confidence, max_uncertainty=0.45)

    assert check(responses)["selected_candidate_id"] == observed["candidate_id"]
    assert check(responses, confidence=1.0)["status"] == "low_confidence"
    failure = deepcopy(responses)
    failure[0]["technical_pass"] = False
    assert check(failure)["status"] == "technical_failure"
    wrong = deepcopy(responses)
    wrong[0]["model_version"] = "unrelated"
    for invalid in ([], wrong, [*responses, *responses]):
        try:
            check(invalid)
        except ValueError:
            pass
        else:
            raise AssertionError("Invalid batch accepted")
    probe = [sys.executable, "-c", "raise SystemExit(1)"]
    assert evaluate(probe, 5, args.batch, response_file, model, 0.55, 0.45)["status"] == "evaluator_unavailable"
    with patch("automix_v3_search.subprocess.run", side_effect=subprocess.TimeoutExpired(probe, 0)):
        assert evaluate(probe, 0, args.batch, response_file, model, 0.55, 0.45)["status"] == "timeout"
    with patch("automix_v3_search.subprocess.run"):
        status = evaluate(probe, 5, args.batch, response_file.with_name("missing.json"), model, 0.55, 0.45)
        assert status["status"] == "invalid_response"
        assert evaluate(probe, 5, args.batch, response_file, model, 0.55, 0.45,
                        require_v2=True)["status"] == "evaluator_release_not_admitted"

    # Exercise the policy using the measured row and a second fixture identity.
    # This is a transport test and emits no evaluator labels or scores.
    first, second = deepcopy(observed), deepcopy(observed)
    second["candidate_id"] = "f" * 64
    second["pairwise_preferences"] = [{"other_candidate_id": first["candidate_id"], "probability_preferred": 0.9}]
    req = read(args.batch / "evaluation-requests.json")[0]
    report = read(args.batch / "engine-report.json")
    with patch("automix_v3_rank.read", side_effect=[
        [req, dict(req, candidate_id=second["candidate_id"])],
        {"items": [*report["items"], dict(report["items"][0], id=second["candidate_id"])]},
    ]):
        assert check([first, second])["status"] == "pairwise_ranking_disagreement"
    probe_mutation = mutation_for(observed["candidate_id"], observed["recommended_changes"], report["items"])
    assert probe_mutation["focus"] == "phrase_alignment"
    print("PASS: pinned checkpoint contract; technical gate; abstention; pairwise disagreement; timeout; unavailable; invalid; typed mutation")


if __name__ == "__main__":
    main()

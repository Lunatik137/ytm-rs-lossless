"""Run bounded shortlist widening and optionally rank with a pinned evaluator."""

import argparse
import json
import math
from pathlib import Path
import subprocess
import time

from automix_v3_rank import ModelVersionMismatch, bounded_number, rank, read


def write(path, result):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(result, indent=2), encoding="utf-8")
    temporary.replace(path)


def mutation_for(winner, recommendations, items):
    supported = {"vocal_handoff", "bass_handoff", "phrase_alignment"}
    focus = next((item["target"] for item in recommendations
                  if isinstance(item, dict) and item.get("target") in supported), None)
    if focus is None:
        return None
    parent = next(item["candidate"] for item in items if item["id"] == winner)
    timeline = parent["timeline"]
    return {
        "focus": focus, "out_ms": parent["out_ms"], "in_ms": timeline["entrySkipMs"],
        "overlap_ms": timeline["durationMs"], "strategy": timeline["strategy"],
    }


def evaluate(command, timeout, batch, responses, version, minimum, maximum):
    try:
        subprocess.run(command, check=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"status": "timeout"}
    except (OSError, subprocess.CalledProcessError):
        return {"status": "evaluator_unavailable"}
    try:
        return rank(batch, read(responses), version, min_confidence=minimum, max_uncertainty=maximum)
    except ModelVersionMismatch:
        return {"status": "model_version_mismatch"}
    except (OSError, TypeError, ValueError, KeyError, AttributeError):
        return {"status": "invalid_response"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path)
    parser.add_argument("a", type=Path)
    parser.add_argument("b", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--budget-seconds", type=int, default=180)
    parser.add_argument("--top-k", type=int, nargs="+", default=[4, 8, 16, 32])
    parser.add_argument("--model-version")
    parser.add_argument("--evaluator", type=Path)
    parser.add_argument("--evaluator-python", type=Path)
    parser.add_argument("--evaluator-source", type=Path)
    parser.add_argument("--checkpoint", type=Path)
    parser.add_argument("--min-confidence", type=float)
    parser.add_argument("--max-uncertainty", type=float)
    args = parser.parse_args()
    if args.top_k != sorted(set(args.top_k)) or not all(1 <= k <= 32 for k in args.top_k):
        parser.error("Top-K values must be unique and strictly increasing in 1..32")
    native = (args.evaluator_python, args.evaluator_source, args.checkpoint)
    if any(native) and (not all(native) or args.evaluator):
        parser.error("pass all native evaluator options, or a single --evaluator wrapper")
    evaluator = bool(args.evaluator or args.evaluator_python)
    if not 1 <= args.budget_seconds <= 3_600 or evaluator != bool(args.model_version):
        parser.error("set a 1..3600 second budget and pair --evaluator with --model-version")
    if evaluator:
        bounded_number(args.min_confidence, "min confidence")
        bounded_number(args.max_uncertainty, "max uncertainty")
    args.output.mkdir(parents=True)
    deadline = time.monotonic() + args.budget_seconds
    rounds = []
    previous = None
    mutation = None
    tried_mutations = set()
    for k in args.top_k:
        remaining = deadline - time.monotonic()
        if remaining < 2:
            break
        command = [args.engine, "--automix-candidates", args.a, args.b,
                   args.output, str(k), str(math.floor(remaining))]
        if mutation:
            plan = args.output / f"mutation-k{k}.json"
            write(plan, mutation)
            command.append(plan)
        try:
            subprocess.run(
                command,
                check=True,
                timeout=remaining,
            )
        except subprocess.TimeoutExpired:
            break
        requests = read(args.output / "evaluation-requests.json")
        ids = {request["candidate_id"] for request in requests}
        if ids == previous:
            break
        previous = ids
        engine_report = read(args.output / "engine-report.json")
        row = {
            "top_k": k,
            "candidates": len(requests),
            "technical_pass": sum(item["technical"]["passed"] for item in engine_report["items"]),
            "selection": engine_report["provisional_selection"],
            "mutation": mutation,
            "selection_type": "deterministic_technical_only",
        }
        if evaluator:
            remaining = deadline - time.monotonic()
            responses = args.output / f"responses-k{k}.json"
            positional = [args.output / "evaluation-requests.json", responses, args.model_version]
            if args.evaluator_python:
                adapter = Path(__file__).with_name("automix_v3_evaluator_adapter.py")
                evaluation_command = [args.evaluator_python, adapter, *positional,
                                      "--evaluator-source", args.evaluator_source, "--checkpoint", args.checkpoint]
            else:
                evaluation_command = [args.evaluator, *positional]
            ranked = evaluate(
                evaluation_command,
                max(0, remaining), args.output, responses, args.model_version,
                args.min_confidence, args.max_uncertainty,
            )
            write(args.output / f"ranked-k{k}.json", ranked)
            row["evaluator_status"] = ranked["status"]
            winner = ranked.get("selected_candidate_id")
            if winner:
                row["selection"] = winner
                row["selection_type"] = "learned"
                mutation = mutation_for(winner, ranked["recommended_changes"], engine_report["items"])
        write(args.output / f"requests-k{k}.json", requests)
        write(args.output / f"engine-k{k}.json", engine_report)
        rounds.append(row)
        write(args.output / "search-report.json", {
            "evaluator": "learned" if evaluator else "deterministic_technical_only",
            "model_version": args.model_version,
            "rounds": rounds,
        })
        if evaluator:
            key = json.dumps(mutation, sort_keys=True)
            if not winner or not mutation or key in tried_mutations:
                break
            tried_mutations.add(key)
    if not rounds:
        raise SystemExit("No search round completed within the time budget")


if __name__ == "__main__":
    main()

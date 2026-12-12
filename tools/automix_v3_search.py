"""Run bounded shortlist widening and optionally rank with a pinned evaluator."""

import argparse
import json
import math
from pathlib import Path
import subprocess
import time

from automix_v3_rank import rank, read


def write(path, result):
    path.write_text(json.dumps(result, indent=2), encoding="utf-8")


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
    args = parser.parse_args()
    if args.top_k != sorted(set(args.top_k)) or not all(1 <= k <= 32 for k in args.top_k):
        parser.error("Top-K values must be unique and strictly increasing in 1..32")
    if not 1 <= args.budget_seconds <= 3_600 or bool(args.evaluator) != bool(args.model_version):
        parser.error("set a 1..3600 second budget and pair --evaluator with --model-version")
    args.output.mkdir(parents=True)
    deadline = time.monotonic() + args.budget_seconds
    rounds = []
    previous = None
    for k in args.top_k:
        remaining = deadline - time.monotonic()
        if remaining < 2:
            break
        try:
            subprocess.run(
                [args.engine, "--automix-candidates", args.a, args.b, args.output, str(k), str(math.floor(remaining))],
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
        }
        if args.evaluator:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            responses = args.output / f"responses-k{k}.json"
            try:
                subprocess.run([
                    args.evaluator, args.output / "evaluation-requests.json", responses, args.model_version,
                ], check=True, timeout=remaining)
            except subprocess.TimeoutExpired:
                break
            ranked = rank(args.output, read(responses), args.model_version)
            write(args.output / f"ranked-k{k}.json", ranked)
            row["selection"] = ranked["selected_candidate_id"]
        write(args.output / f"requests-k{k}.json", requests)
        write(args.output / f"engine-k{k}.json", engine_report)
        rounds.append(row)
        write(args.output / "search-report.json", {
            "evaluator": "learned" if args.evaluator else "deterministic_technical_only",
            "model_version": args.model_version,
            "rounds": rounds,
        })
    if not rounds:
        raise SystemExit("No search round completed within the time budget")


if __name__ == "__main__":
    main()

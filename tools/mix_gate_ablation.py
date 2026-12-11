"""Single-gate counterfactuals from planner diagnostics. No production gate changes."""
import csv
from collections import Counter
import json
from pathlib import Path
import sys


def main():
    gates = ("weak_tail", "weak_head", "tonal_conflict", "unstable_tempo",
             "missing_analysis", "missing_tempo", "stretch_rejected")
    evaluate = {g: {g} for g in gates}
    evaluate["grid_confidence_both"] = {"weak_tail", "weak_head"}
    counts = Counter()
    combinations = Counter()
    with Path(sys.argv[1]).open(encoding="utf-8-sig", newline="") as source:
        for row in csv.DictReader(source):
            if row["missing_tempo"] == "true" or row["stretch_rejected"] == "true":
                continue
            counts["estimated_tempo_compatible"] += 1
            flags = {g for g in gates if row[g] == "true"}
            combinations["+".join(sorted(flags)) or "eligible"] += 1
            if not flags:
                counts["normal_eligible"] += 1
            for name, removed in evaluate.items():
                if flags and flags.issubset(removed):
                    counts["additional_if_removed:" + name] += 1
            if not flags:
                counts["phrase:" + row["phrase_status"]] += 1
    report = {"counts": dict(counts), "blocker_combinations": dict(combinations),
              "phrase_diagnostics": "First failing stage after beat prerequisites, where sufficient evidence exists.",
              "scope": "Within estimated compatible tempos; no listening-quality inference."}
    Path(sys.argv[2]).write_text(json.dumps(report, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()

"""Select and render a deterministic blind follow-up on the fixed source manifest."""
import argparse
import csv
import json
from pathlib import Path

from render_planner_ab import render
from blind_mix import prepare, write_session


def read(path):
    with path.open(encoding="utf-8-sig", newline="") as source:
        return list(csv.DictReader(source))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("decisions", type=Path)
    parser.add_argument("sources", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    mp3 = {r["id"].zfill(6)+".mp3": r for r in read(Path("docs/fma-track-manifest.csv"))}
    flac = {r["id"]+".flac": r for r in read(Path("docs/house-lossless-measurements.csv"))}
    tracks = mp3 | flac
    rows = read(args.decisions)
    used = set()
    labels = []

    def select(tag, pred):
        def priority(r):
            source, target = tracks[r["from"]], tracks[r["to"]]
            return (source["split"] != target["split"],
                    source["split"] != "held-out",
                    sum(file in used for file in (r["from"], r["to"])), r["from"], r["to"])
        valid = [r for r in rows if (r["from"], r["to"]) not in chosen and pred(r)]
        if valid:
            row = min(valid, key=priority)
            chosen[(row["from"], row["to"])] = row
            used.update((row["from"], row["to"]))
            labels.append(tag)

    chosen = {}
    select("pilot_reverse", lambda r: (r["from"],r["to"]) == ("113927.mp3","082834.mp3"))
    for index in range(2):
        select(f"beat_match_{index+1}", lambda r: r["strategy"] == "BEAT_MATCH" and
               (r["from"],r["to"]) != ("082834.mp3","113927.mp3"))
    for index in range(2):
        select(f"adaptive_fade_{index+1}", lambda r: r["strategy"] == "ADAPTIVE_FADE" and r["from"] in mp3 and r["to"] in mp3)
    select("tempo_mismatch", lambda r: r["stretch_rejected"] == "true" and r["strategy"] == "SHORT_EQUAL_POWER_FALLBACK")
    select("key_conflict", lambda r: r["tonal_conflict"] == "true" and r["stretch_rejected"] == "false")
    select("cross_genre", lambda r: tracks[r["from"]]["genre"] != tracks[r["to"]]["genre"] and r["strategy"] == "ADAPTIVE_FADE")
    select("flac16_to_flac24", lambda r: flac.get(r["from"],{}).get("bit_depth") == "16" and flac.get(r["to"],{}).get("bit_depth") == "24")
    select("flac24_to_flac16", lambda r: flac.get(r["from"],{}).get("bit_depth") == "24" and flac.get(r["to"],{}).get("bit_depth") == "16")
    select("lossless_to_lossy", lambda r: r["from"] in flac and r["to"] in mp3)
    select("lossy_to_lossless", lambda r: r["from"] in mp3 and r["to"] in flac)
    if len(chosen) != 12:
        raise ValueError(f"Expected 12 cases, selected {len(chosen)}")

    args.output.mkdir(parents=True, exist_ok=True)
    cases, report = [], []
    for index, ((a,b), row) in enumerate(chosen.items(), start=1):
        source, target = tracks[a], tracks[b]
        genre = " → ".join((source["genre"], target["genre"]))
        quality = " → ".join("FLAC " + tracks[entry]["bit_depth"] + "-bit" if entry in flac else "MP3" for entry in (a,b))
        variants = [("fixed crossfade", 4.0, 0.0, 1.0), (row["strategy"] + " offline reference",
                    float(row["overlap_ms"])/1000, float(row["entry_ms"])/1000, float(row["stretch_ratio"]))]
        names, measures = [], []
        for position, (name, overlap, cue, ratio) in enumerate(variants):
            filename = f"{index:02d}-{position}.flac"
            lufs, peak = render(args.sources/a, args.sources/b, args.output/filename, overlap, cue, ratio)
            names.append(filename)
            measures.append(dict(strategy=name, overlap_s=overlap, cue_s=cue, ratio=ratio, dbtp=peak, lufs=lufs))
        attribution = " · ".join(f"{r['title']} — {r['artist']} ({r['provider']} {r['id']}, {r['license']}, "
                                  f"{r.get('source', 'https://github.com/mdeff/fma')})" for r in (source,target))
        pair = f"{Path(a).stem}-{Path(b).stem}"
        cases.append(prepare(dict(pair=pair, genre=genre, quality=quality, attribution=attribution+" · Trích đoạn và phối lại",
                                  strategy_a=variants[0][0], file_a=names[0], strategy_b=variants[1][0], file_b=names[1]),args.output))
        report.append(dict(pair=pair, cohort=labels[index-1], genre=genre, quality=quality, variants=measures))
        print(index, labels[index-1], pair, flush=True)
    write_session(cases, args.output/"listening.html")
    (args.output/"measurements.json").write_text(json.dumps(report, indent=2),encoding="utf-8")


if __name__ == "__main__":
    main()

"""Fetch a small official Groove MIDI Dataset subset via verified HTTP ranges.

Audio and MIDI stay outside Git. Source: Google LLC, CC BY 4.0.
"""
import argparse
from collections import defaultdict
import csv
import io
from pathlib import Path
import random
from urllib.request import Request, urlopen
import zipfile

from fma_manifest import RangeFile


class GrooveArchive(RangeFile):
    def __init__(self):
        self.url = "https://storage.googleapis.com/magentadata/datasets/groove/groove-v1.0.0.zip"
        with urlopen(Request(self.url, method="HEAD"), timeout=40) as r:
            self.size = int(r.headers["Content-Length"])
        self.pos = self.start = 0
        self.block = b""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(GrooveArchive()) as z:
        name = next(n for n in z.namelist() if n.endswith("/info.csv"))
        prefix = name.removesuffix("info.csv")
        rows = list(csv.DictReader(io.TextIOWrapper(io.BytesIO(z.read(name)),encoding="utf-8-sig")))
        rng = random.Random(1204)
        eligible = [r for r in rows if 12 <= float(r["duration"]) <= 40 and r.get("audio_filename")]
        rng.shuffle(eligible)
        groups = defaultdict(list)
        for row in eligible:
            groups[row["split"]].append(row)
        records = []
        for split, limit in (("train",6),("validation",6),("test",12)):
            candidates = groups.get(split) or groups.get("valid" if split == "validation" else split, [])
            # Include every available non-4/4 performance in this small, frozen slice first.
            candidates.sort(key=lambda r: r["time_signature"] == "4-4" or r["time_signature"] == "4/4")
            artists = defaultdict(int)
            for row in candidates:
                if artists[row["drummer"]] >= 4:
                    continue
                pair = dict(split=split, bpm=row["bpm"], meter=row["time_signature"], drummer=row["drummer"],
                            style=row["style"], source_audio=row["audio_filename"], source_midi=row["midi_filename"])
                tag = f"groove-{len(records):02d}"
                for field, suffix in (("audio", ".wav"),("midi", ".mid")):
                    filename = tag + suffix
                    path = args.output / filename
                    if not path.exists():
                        path.write_bytes(z.read(prefix + pair["source_" + field]))
                    pair[field] = filename
                records.append(pair)
                artists[row["drummer"]] += 1
                print(tag, split, pair["meter"], pair["bpm"], flush=True)
                if sum(r["split"] == split for r in records) >= limit:
                    break
        with (args.output/"manifest.csv").open("w",encoding="utf-8",newline="") as f:
            writer = csv.DictWriter(f,fieldnames=list(records[0]))
            writer.writeheader()
            writer.writerows(records)


if __name__ == "__main__":
    main()

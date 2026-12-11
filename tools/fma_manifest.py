"""Build a reproducible, rights-filtered FMA benchmark manifest via HTTP ranges.

python tools/fma_manifest.py manifest.csv [--audio-dir PATH]
The optional audio directory should be outside the checkout. Keep source MP3s unchanged.
"""
import argparse
import ast
import csv
import hashlib
import io
import json
import os
import re
import urllib.request
import zipfile
from pathlib import Path


class RangeFile(io.RawIOBase):
    """Seekable HTTPS archive. Refuse a server that ignores the range request."""

    def __init__(self, name):
        self.url = "https://os.unil.cloud.switch.ch/fma/" + name
        with urllib.request.urlopen(urllib.request.Request(self.url, method="HEAD"), timeout=40) as r:
            self.size = int(r.headers["Content-Length"])
        self.pos = 0
        self.block = b""
        self.start = 0

    def seek(self, offset, whence=0):
        self.pos = [0, self.pos, self.size][whence] + offset
        if self.pos < 0:
            raise OSError("negative archive offset")
        return self.pos

    def tell(self):
        return self.pos

    def seekable(self):
        return True

    def read(self, n=-1):
        end = self.size if n < 0 else min(self.pos + n, self.size)
        if end <= self.pos:
            return b""
        if self.pos < self.start or end > self.start + len(self.block):
            last = min(self.size, max(end, self.pos + 262144)) - 1
            req = urllib.request.Request(self.url, headers={"Range": f"bytes={self.pos}-{last}"})
            with urllib.request.urlopen(req, timeout=90) as r:
                if r.status != 206 or not r.headers.get("Content-Range","").startswith(f"bytes {self.pos}-{last}/"):
                    raise IOError("Expected exact partial content")
                self.block = r.read()
                self.start = self.pos
        out = self.block[self.pos-self.start:end-self.start]
        self.pos += len(out)
        return out


GROUPS = {"Pop":["pop"], "EDM":["dance","electronic"], "House":["house"],
          "Techno":["techno"], "Hip-hop / Rap":["hip-hop","hip hop","rap"],
          "R&B":["rhythm and blues","r&b","soul-rnb"], "Rock":["rock"],
          "Metal":["metal"], "Jazz":["jazz"], "Classical":["classical"],
          "Acoustic / Ballad":["acoustic","folk"], "Lo-fi":["lo-fi","lofi"]}


def select():
    with zipfile.ZipFile(RangeFile("fma_metadata.zip")) as archive:
        def rows(name):
            return io.TextIOWrapper(io.BytesIO(archive.read("fma_metadata/" + name)), encoding="utf-8-sig", newline="")
        with rows("genres.csv") as src:
            genres = {int(g["genre_id"]):g["title"] for g in csv.DictReader(src)}
        candidates = {g:[] for g in GROUPS}
        with rows("tracks.csv") as src:
            reader = csv.reader(src)
            columns = list(zip(next(reader), next(reader)))
            next(reader)
            for r in reader:
                def field(group, key):
                    return r[columns.index((group, key))]
                license = field("track","license")
                named_license = re.fullmatch(r"(?:Attribution(?:-ShareAlike)? [1-4]\.\d[\w .()-]*|CC0 1\.0 Universal)", license, re.I)
                if not named_license and not re.search(r"creativecommons.org/(licenses/by(-sa)?/[\d.]+|publicdomain/zero/[\d.]+)/?",license,re.I):
                    continue
                tags = [genres.get(i,"") for i in ast.literal_eval(field("track","genres"))]
                track_tags = ast.literal_eval(field("track","tags") or "[]")
                for group, patterns in GROUPS.items():
                    if any(p in tag.casefold() for tag in tags for p in patterns) or (
                            group == "House" and any(re.search(r"\bhouse\b", tag, re.I) for tag in track_tags)):
                        candidates[group].append(dict(id=r[0],title=field("track","title"),
                            artist=field("artist","name"),artist_id=field("artist","id"),genre=group,
                            tags="|".join(tags + track_tags),license=license,provider="FMA",bitrate_reported=field("track","bit_rate")))
    used=set()
    chosen=[]
    for group in sorted(GROUPS,key=lambda g:len(candidates[g])):
        count=0
        for row in sorted(candidates[group], key=lambda r:hashlib.sha256(r["id"].encode()).digest()):
            sig = re.sub(r"\W","",row["artist"].casefold()+row["title"].casefold())
            if row["id"] in used or sig in used:
                continue
            used.update((sig,row["id"]))
            bucket=int.from_bytes(hashlib.sha256(row["artist_id"].encode()).digest()[:2],"big")%10
            row["split"]="tuning" if bucket<6 else "validation" if bucket<8 else "held-out"
            chosen.append(row)
            count+=1
            if count==20:
                break
    return chosen


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest",type=Path)
    parser.add_argument("--audio-dir",type=Path)
    args=parser.parse_args()
    tracks=select()
    if not tracks:
        raise ValueError("No eligible recordings in the source metadata")
    with args.manifest.open("w",encoding="utf-8",newline="") as f:
        writer=csv.DictWriter(f,fieldnames=list(tracks[0]))
        writer.writeheader()
        writer.writerows(tracks)
    print(json.dumps({g:sum(t["genre"]==g for t in tracks) for g in GROUPS}))
    if args.audio_dir:
        args.audio_dir.mkdir(parents=True,exist_ok=True)
        with zipfile.ZipFile(RangeFile("fma_full.zip")) as archive:
            for t in tracks:
                num=t["id"].zfill(6)
                dest=args.audio_dir/(num+".mp3")
                if not dest.exists():
                    data=archive.read(f"fma_full/{num[:3]}/{num}.mp3")
                    tmp=dest.with_suffix(".partial")
                    tmp.write_bytes(data)
                    os.replace(tmp,dest)


if __name__=="__main__":
    main()

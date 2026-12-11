"""Collect original House FLAC releases from the Internet Archive netlabels collection.

python tools/netlabel_sources.py AUDIO_DIR manifest.csv
Checks the release licence, original-file marker, exact genre tags and catalogue
checksum. Checks technical format by decoding the saved file with FFmpeg.
"""
import argparse
import csv
import hashlib
import json
import re
import shutil
from collections import Counter
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode, urlsplit
from urllib.request import urlopen

from measure_mix_sources import measure


def fetch_json(url):
    with urlopen(url, timeout=30) as source:
        return json.load(source)


def eligible(url):
    uri = urlsplit(url or "")
    return uri.hostname == "creativecommons.org" and re.fullmatch(
        r"/(?:licenses/by(?:-sa)?/[1-4]\.\d|publicdomain/zero/1\.0)/?", uri.path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    query = urlencode({"q": 'subject:"House" AND collection:netlabels AND format:"Flac"',
                       "fl[]": ["identifier", "licenseurl"], "rows": 800, "output": "json"}, doseq=True)
    catalogue = fetch_json("https://archive.org/advancedsearch.php?" + query)["response"]["docs"]
    records = []
    artists = Counter()
    checksums = set()
    for release in sorted(catalogue, key=lambda r:r["identifier"]):
        if not eligible(release.get("licenseurl")):
            continue
        release_id = release["identifier"]
        try:
            metadata = fetch_json("https://archive.org/metadata/" + quote(release_id, safe=""))
        except (HTTPError, URLError, TimeoutError):
            continue
        album = metadata["metadata"]
        if not eligible(album.get("licenseurl")):
            continue
        subjects = album.get("subject", [])
        tags = ";".join(subjects) if isinstance(subjects, list) else subjects
        if not re.search(r"(?:^|[;,])\s*(?:deep |tech |acid |progressive |electro )?house\s*(?:[;,]|$)", tags, re.I):
            continue
        for f in metadata.get("files", []):
            if f.get("source") != "original" or not f["name"].lower().endswith(".flac"):
                continue
            digest = f.get("sha1")
            if not digest or digest in checksums or not (0 < int(f.get("size",0)) < 100_000_000):
                continue
            artist = f.get("artist") or album.get("creator")
            if isinstance(artist, list):
                artist = ", ".join(artist)
            if not artist or artists[artist] >= 3:
                continue
            title = f.get("title") or Path(f["name"]).stem
            path = args.directory / ("ia-" + digest + ".flac")
            track_url = "https://archive.org/download/" + quote(release_id,safe="") + "/" + quote(f["name"])
            try:
                if not path.exists():
                    tmp = path.with_suffix(".partial")
                    with urlopen(track_url, timeout=45) as src, tmp.open("wb") as dest:
                        shutil.copyfileobj(src,dest)
                    if hashlib.sha1(tmp.read_bytes()).hexdigest() != digest:
                        raise ValueError("Archive checksum mismatch")
                    tmp.replace(path)
                stats = measure(path)
            except (HTTPError, URLError, TimeoutError) as err:
                print(f"{release_id}: {type(err).__name__}", flush=True)
                break
            artists[artist] += 1
            checksums.add(digest)
            bucket = int(hashlib.sha256(artist.casefold().encode()).hexdigest()[:8],16) % 10
            records.append(dict(id=path.stem, provider="Internet Archive", genre="House", artist=artist,
                                title=title, tags=tags, source=track_url, license=album["licenseurl"],
                                split="tuning" if bucket<6 else "validation" if bucket<8 else "held-out", **stats))
            with args.manifest.open("w",encoding="utf-8",newline="") as dest:
                writer = csv.DictWriter(dest,fieldnames=list(records[0]))
                writer.writeheader()
                writer.writerows(records)
            if len(records) == 20:
                return
    print(f"Found {len(records)} originals meeting the criteria")


if __name__ == "__main__":
    main()

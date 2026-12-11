"""Collect CC BY House tracks via ccMixter's public API. Audio stays outside Git."""
import argparse
import csv
import hashlib
import json
import re
import shutil
from pathlib import Path
from urllib.request import urlopen
from urllib.error import HTTPError
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    rows = []
    seen = set()
    downloads_allowed = True
    def entries():
        for offset in range(0, 150, 8):
            url = f"https://ccmixter.org/api/query?tags=house&lic=by&f=json&limit=8&offset={offset}"
            with urlopen(url, timeout=40) as response:
                page = json.load(response)
            yield from page
            if len(page) < 8:
                return

    for t in entries():
        artist = t["user_name"]
        if artist in seen or "house" not in t["upload_tags"].lower().split(","):
            continue
        if not re.fullmatch(r"https?://creativecommons.org/licenses/by/[1-4]\.\d/", t["license_url"]):
            continue
        files = []
        for f in t["files"]:
            uri = urlsplit(f["download_url"])
            ext = Path(uri.path).suffix.lower()
            if uri.scheme == "https" and uri.hostname == "ccmixter.org" and ext in (".flac",".wav",".mp3"):
                files.append((ext == ".mp3", -int(f["file_rawsize"]), ext, f))
        if not files:
            continue
        _, _, ext, f = min(files, key=lambda entry:entry[:2])
        song_id = "ccm-" + str(t["upload_id"])
        path = args.directory / (song_id + ext)
        if downloads_allowed and not path.exists():
            tmp = path.with_suffix(".partial")
            try:
                with urlopen(f["download_url"], timeout=90) as src, tmp.open("wb") as dest:
                    shutil.copyfileobj(src, dest)
                if tmp.stat().st_size != int(f["file_rawsize"]):
                    raise IOError(f"Incomplete download: {song_id}")
                tmp.replace(path)
            except HTTPError as err:
                if err.code not in (401, 403):
                    raise
                downloads_allowed = False
        seen.add(artist)
        rows.append(dict(id=song_id,title=t["upload_name"],artist=artist,genre="House",
                         provider="ccMixter",license=t["license_url"],source=t["file_page_url"],
                         file=path.name if path.exists() else "",
                         availability="downloaded" if path.exists() else "download_access_denied",
                         sha256=hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else "",
                         split="tuning" if len(rows)<12 else "validation" if len(rows)<16 else "held-out"))
        if len(rows)==20:
            break
    if rows:
        with args.manifest.open("w", encoding="utf-8", newline="") as out:
            writer=csv.DictWriter(out, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
    print(f"Catalogued {len(rows)} House recordings")


if __name__ == "__main__":
    main()

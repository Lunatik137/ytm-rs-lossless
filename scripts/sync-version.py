"""Propagate the root Cargo package version without changing unrelated dependencies."""
import argparse
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def sync(root, check=False):
    cargo = (root / "Cargo.toml").read_text(encoding="utf8")
    version = re.search(r'(?m)^version = "(\d+\.\d+\.\d+)"$', cargo)[1]
    updates = {}
    for path, package in [("Cargo.lock", "ytm-rs"), ("installer_win/Cargo.toml", "ytm-rs-installer"),
                          ("installer_win/Cargo.lock", "ytm-rs-installer")]:
        updates[path] = (rf'(^name = "{package}"\nversion = ")([^"]+)"', None)
    updates["android/app/build.gradle.kts"] = (r'(^\s*versionName = ")([^"]+)"', r'(^\s*versionCode = )(\d+)')
    updates["ios/project.yml"] = (r'(^\s*MARKETING_VERSION: ")([^"]+)"', r'(^\s*CURRENT_PROJECT_VERSION: ")(\d+)')
    changes = {}
    for path, (pattern, counter) in updates.items():
        file = root / path
        text = file.read_text(encoding="utf8")
        updated, count = re.subn(pattern, lambda m: m[1] + version + '"', text, flags=re.M)
        if count != 1:
            raise ValueError(f"Expected one package version in {path}")
        if text == updated:
            continue
        if counter:
            updated, count = re.subn(counter, lambda m: m[1] + str(int(m[2]) + 1), updated, flags=re.M)
            if count != 1:
                raise ValueError(f"Expected one build number in {path}")
        changes[file] = updated
    if check and changes:
        raise SystemExit("Run python scripts/sync-version.py to update " + ", ".join(str(p) for p in changes))
    for file, updated in changes.items():
        file.write_text(updated, encoding="utf8")
    print(f"Spotube {version} - {len(changes)} files updated")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    sync(ROOT, parser.parse_args().check)

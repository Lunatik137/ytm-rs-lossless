"""Check the update identity and launcher entries in an APK manifest."""

import sys
from xml.etree import ElementTree


PACKAGE = "com.ytmrs.lossless"
LAUNCHER = f"{PACKAGE}.MainActivity"
ANDROID_NAME = "{http://schemas.android.com/apk/res/android}name"


def main():
    manifest = ElementTree.parse(sys.stdin.buffer).getroot()
    package = manifest.get("package")
    if package != PACKAGE:
        sys.exit(f"Expected Android package {PACKAGE}, found {package!r}.")

    launcher_entries = []
    for component in manifest.findall("./application/*"):
        if component.tag not in ("activity", "activity-alias"):
            continue
        for intent_filter in component.findall("intent-filter"):
            actions = {node.get(ANDROID_NAME) for node in intent_filter.findall("action")}
            categories = {node.get(ANDROID_NAME) for node in intent_filter.findall("category")}
            if "android.intent.action.MAIN" in actions and "android.intent.category.LAUNCHER" in categories:
                name = component.get(ANDROID_NAME, "")
                launcher_entries.append(f"{package}{name}" if name.startswith(".") else name)
                break

    if launcher_entries != [LAUNCHER]:
        sys.exit(f"Expected only {LAUNCHER} in the launcher, found {launcher_entries!r}.")
    print(f"Verified Android package {PACKAGE} with one launcher entry.")


if __name__ == "__main__":
    main()

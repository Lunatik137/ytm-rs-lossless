#!/usr/bin/env bash
set -euo pipefail

VERSION=""
ARCH="$(uname -m)"
BIN_PATH="target/release/ytm-rs"
EXT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --bin) BIN_PATH="$2"; shift 2 ;;
    --ext-dir) EXT_DIR="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [[ -z "$VERSION" ]]; then
  VERSION="$(sed -nE 's/^version\s*=\s*"([^"]+)".*/\1/p' Cargo.toml | head -n1)"
fi

if [[ ! -f "$BIN_PATH" ]]; then
  echo "Binary not found: $BIN_PATH" >&2
  exit 1
fi

case "$ARCH" in
  aarch64|arm64) ARCH="arm64" ;;
  x86_64|amd64) ARCH="x86_64" ;;
esac

DIST_DIR="$REPO_ROOT/dist"
STAGE="$DIST_DIR/_stage_macos_${ARCH}"
APP_NAME="ytm-rs Lossless.app"
APP_DIR="$STAGE/$APP_NAME"
rm -rf "$STAGE"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp -f "$BIN_PATH" "$APP_DIR/Contents/MacOS/ytm-rs"
chmod 0755 "$APP_DIR/Contents/MacOS/ytm-rs"

# Generate AppIcon.icns cleanly from assets/icon/icon.png using native macOS tools.
ICONSET="$STAGE/AppIcon.iconset"
mkdir -p "$ICONSET"
SRC_PNG="$REPO_ROOT/assets/icon/icon.png"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$SRC_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z "$dbl" "$dbl" "$SRC_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

if [[ -n "$EXT_DIR" && -d "$EXT_DIR" ]]; then
  STARTER="$APP_DIR/Contents/Resources/starter_extensions"
  mkdir -p "$STARTER"
  for d in "$EXT_DIR"/*; do
    [[ -d "$d" ]] || continue
    if [[ -f "$d/manifest.json" && -f "$d/main.js" ]]; then
      id="$(basename "$d")"
      mkdir -p "$STARTER/$id"
      cp -f "$d/manifest.json" "$STARTER/$id/manifest.json"
      cp -f "$d/main.js" "$STARTER/$id/main.js"
    fi
  done
  cat > "$STARTER/extensions.json" <<'JSON'
[
  {"id": "audio.lossless.flac", "enabled": true, "settings": {}},
  {"id": "community.spotiflacbridge", "enabled": true, "settings": {}},
  {"id": "aura.eclipse.tigro", "enabled": true, "settings": {}},
  {"id": "nct.flow.lossless", "enabled": true, "settings": {}},
  {"id": "codeberg.kotazi_dev.lossless", "enabled": true, "settings": {}}
]
JSON
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>ytm-rs Lossless</string>
  <key>CFBundleExecutable</key>
  <string>ytm-rs</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.vtungo7.ytm-rs-lossless</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>ytm-rs Lossless</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.music</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>ytm-rs Jam</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>ytm-rs</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Ad-hoc signature required on Apple Silicon macOS so binaries are allowed to launch cleanly.
codesign --force --deep --sign - "$APP_DIR"

ZIP_OUT="$DIST_DIR/ytm-rs-exp-${VERSION}-macos-${ARCH}.app.zip"
rm -f "$ZIP_OUT"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_OUT"
echo "Created $ZIP_OUT"

DMG_STAGE="$STAGE/dmg_root"
mkdir -p "$DMG_STAGE"
cp -R "$APP_DIR" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"

DMG_OUT="$DIST_DIR/ytm-rs-exp-${VERSION}-macos-${ARCH}.dmg"
rm -f "$DMG_OUT"
hdiutil create -volname "ytm-rs Lossless ${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_OUT" >/dev/null
rm -rf "$STAGE"
echo "Created $DMG_OUT"

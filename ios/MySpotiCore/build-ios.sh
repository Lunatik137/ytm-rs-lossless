#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
core_dir="$PWD"
python3 ../../scripts/sync-version.py
export CARGO_TARGET_DIR="$core_dir/target"
export IPHONEOS_DEPLOYMENT_TARGET=16.0
export LIBCLANG_PATH="${LIBCLANG_PATH:-$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib}"

case "$(uname -m)" in
  arm64) simulator=aarch64-apple-ios-sim ;;
  x86_64) simulator=x86_64-apple-ios ;;
  *) echo "Unsupported Mac architecture" >&2; exit 1 ;;
esac
rustup toolchain install stable --profile minimal
rustup target add --toolchain stable aarch64-apple-ios "$simulator"

build_slice() {
  local target="$1" sdk="$2"
  local sdk_path clang
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  clang="$(xcrun --sdk "$sdk" --find clang)"
  env SDKROOT="$sdk_path" CC="$clang" BINDGEN_EXTRA_CLANG_ARGS="-isysroot $sdk_path" cargo +stable build --locked --release --target "$target"
}

build_slice aarch64-apple-ios iphoneos
build_slice "$simulator" iphonesimulator

mkdir -p "$core_dir/../Frameworks"
staging="$(mktemp -d "$core_dir/target/xcframework.XXXXXX")"
xcframework_args=(
  -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libspotube_myspoti.a" -headers "$core_dir/include"
  -library "$CARGO_TARGET_DIR/$simulator/release/libspotube_myspoti.a" -headers "$core_dir/include"
  -output "$staging/SpotubeMySpoti.xcframework"
)
xcodebuild -create-xcframework "${xcframework_args[@]}"

destination="$core_dir/../Frameworks/SpotubeMySpoti.xcframework"
if [ -d "$destination" ]; then
  mv "$destination" "$staging/previous.xcframework"
fi
mv "$staging/SpotubeMySpoti.xcframework" "$destination"

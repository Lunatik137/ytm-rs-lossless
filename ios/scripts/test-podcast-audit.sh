#!/bin/sh
# Standalone DEBUG XCTest with SwiftPM; no network dependencies, Xcode, or app credentials.
set -eu
ios=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/Sources/YtmRsLossless" "$tmp/Tests/AuditTests"
src="$tmp/Sources/YtmRsLossless"
cp "$ios/Sources/Data/PodcastAuditCore.swift" "$ios/Sources/Data/PodcastPreviewCue.swift" "$src/"
cp "$ios/Sources/Player/PodcastAuditTranscripts.swift" "$src/"
cp "$ios/Tests/PodcastAuditCoreTests.swift" "$ios/Tests/PodcastAuditTranscriptTests.swift" "$tmp/Tests/AuditTests/"
# Exercise the production parser and lyric types unchanged, without importing the
# app's AVFoundation, authentication, and other iOS-only adapters into this target.
{
    printf 'import Foundation\n'
    awk '/^struct LyricWord:/{copy=1} /^struct LyricsResponse:/{copy=0} copy' "$ios/Sources/Data/Models.swift"
} > "$src/LyricTypes.swift"
{
    printf 'import Foundation\nenum SpotifyEngine {\n'
    awk '/^    static func parsePodcastTranscript\(/{copy=1} /^    func setPodcastLibrary\(/{copy=0} copy' "$ios/Sources/Data/SpotifyEngine.swift"
    printf '}\n'
} > "$src/SpotifyTranscriptParser.swift"
{ printf 'import CoreFoundation\n'; cat "$ios/Sources/Data/JsonSafe.swift"; } > "$src/JsonSafe.swift"
cat > "$tmp/Package.swift" <<'PKG'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "SpotubeAuditFixtures", targets: [
    .target(name: "YtmRsLossless", swiftSettings: [.define("DEBUG")]),
    .testTarget(name: "AuditTests", dependencies: ["YtmRsLossless"], swiftSettings: [.define("DEBUG")])
])
PKG
swift test --package-path "$tmp" -c debug

#!/bin/sh
# Run only synthetic, offline recovery/paging/cache tests. No app build or credentials.
set -eu
ios=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
src="$tmp/Sources/YtmRsLossless"
tests="$tmp/Tests/OfflineTests"
mkdir -p "$src" "$tests"
for file in SpotifyRequestCooldown SpotifyCatalogCache PodcastPage PodcastTranscriptDisk PodcastPreviewCue PodcastTranscriptDisplay; do
    cp "$ios/Sources/Data/$file.swift" "$src/"
done
cp "$ios/Tests/SpotifyOfflinePolicyTests.swift" "$ios/Tests/PodcastTranscriptDisplayTests.swift" "$tests/"
{
    printf 'import Foundation\n'
    awk '/^struct PodcastPlaybackProgress:/ { copy=1 } copy { print } /^}/ { copy=0 }' "$ios/Sources/Data/SpotifyPodcasts.swift"
} > "$src/PodcastPlaybackProgress.swift"
{
    printf 'import Foundation\n'
    awk '/^struct LyricWord:/ { copy=1 } /^struct LyricsResponse:/ { copy=0 } copy' "$ios/Sources/Data/Models.swift"
} > "$src/ValueTypes.swift"
{
    printf 'import XCTest\nimport Foundation\n@testable import YtmRsLossless\nfinal class LocalTranscriptPolicyTests: XCTestCase {\n'
    awk '/^    func testTranscriptDisk(RefreshesExpiryAndClearsClips|EvictsOldestAndRejectsCorruptData)\(/ { copy=1 } copy { print } /^    \}/ { copy=0 }' "$ios/Tests/SpotifyPodcastTests.swift"
    awk '/^    func testTranscriptFailuresSeparateQuotaFromTransportAndMissing\(/ { copy=1 } copy { print } /^    \}/ { copy=0 }' "$ios/Tests/SpotifyRecoveryTests.swift"
    printf '}\n'
} > "$tests/LocalTranscriptPolicyTests.swift"
# Include the original iOS XCTest methods exercising these shared sources. The
# rest of that file depends on the UI and is deliberately not substituted.
{
    printf 'import XCTest\nimport Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n@testable import YtmRsLossless\nfinal class ExistingRecoveryTests: XCTestCase {\n'
    awk '/^    func test(IndependentSpotifyRequestBudgets|EpisodeRecoveryHonorsQuotaAndLongestHostDelay|RetryAfterBlocksRepeatRequestsUntilDeadline|SpotifyCooldownKeepsLongestDeadlineAndReadsHTTPDates|SpotifySearchSharesPendingRequestsOnlyWithinSession|SpotifyBackoffAndQuota|CatalogDiskRecoveryExpiryAndInvalidation|CatalogLRUAndBackgroundMemoryLimit|SpotifySearchFailureDoesNotPoisonRetry|SpotifyCancellationDoesNotCancelAnotherListener|CatalogRejectsOversizedReplacement|Spotify429BlocksOtherPathsOnlyOnSameHost)\(/ { copy=1 } copy { print } /^    \}/ { copy=0 }' "$ios/Tests/SpotifyPlaylistLoadingTests.swift"
    printf '}\n'
} > "$tests/ExistingRecoveryTests.swift"
cat > "$tmp/Package.swift" <<'MANIFEST'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "OfflinePolicy", platforms: [.macOS(.v13)],
    targets: [.target(name: "YtmRsLossless"), .testTarget(name: "OfflineTests", dependencies: ["YtmRsLossless"])])
MANIFEST
swift test --package-path "$tmp" --jobs 2

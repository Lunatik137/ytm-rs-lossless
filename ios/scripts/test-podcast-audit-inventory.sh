#!/usr/bin/env bash
# Linux fixture runner. Apple-only storage/playback and Spotify network calls
# are stubs; the real DEBUG inventory/pagination code and payload parsers run.
set -euo pipefail
if [[ "$(uname -s)" != Linux ]]; then
    echo "Run PodcastAuditInventoryTests in the debug Xcode test scheme on macOS."
    exit 1
fi
IOS="$(cd "$(dirname "$0")/.." && pwd)"
S="$IOS/Sources"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
SWIFT="${SWIFTC:-swiftc}"
{ printf 'import Foundation\nimport FoundationNetworking\n#if DEBUG\n'; sed -n '/^extension SpotifyEngine {$/,/^#endif$/p' "$S/Data/SpotifyEngine.swift"; } > "$T/EngineExtension.swift"
{ printf 'import Foundation\n#if DEBUG\n'; sed -n '/^extension PlayerStore {$/,/^#endif$/p' "$S/Player/PlayerStore.swift"; } > "$T/PlayerExtension.swift"
{ printf 'import FoundationNetworking\n'; cat "$S/Data/SpotifyRequestCooldown.swift"; printf '\n'; cat "$S/Data/SpotifyPublicPodcasts.swift"; } > "$T/SpotifyPublicPodcasts.swift"
{ printf 'import CoreFoundation\n'; cat "$S/Data/JsonSafe.swift"; } > "$T/JsonSafe.swift"
cat > "$T/Stubs.swift" <<'SWIFT_SOURCE'
import Foundation
import FoundationNetworking

enum ArtworkURL {
    static func remote(_ value: String?) -> URL? { value.flatMap(URL.init(string:)) }
}
final class SpotifyEngine {
    let http = URLSession.shared
    var spDc: String? = nil
    var isSignedIn = false
    func credentials() -> (cookie: String?, generation: Int) { (nil, 0) }
    func podcastEndpoint(_ path: String, query: [URLQueryItem]) throws -> URL { throw URLError(.badURL) }
    func webApiRequest(_ url: URL, forAccount account: String? = nil) async throws -> Data { throw URLError(.badURL) }
    func libraryVariables(filter: String, offset: Int = 0) -> [String: Any] { [:] }
    func pathfinder(_ operation: String, variables: [String: Any], forAccount account: String? = nil) async throws -> [String: Any] { [:] }
    func homePayload(facet: String) async throws -> [String: Any] { [:] }
    func podcastSearch(_ query: String, types: String, offset: Int) async throws -> [String: Any] { [:] }
}
struct PersonalPlaylist { var id = UUID(); var title = ""; var episodes: [SpotifyPodcastEpisode] = [] }
struct PersonalLibrary { var playlists: [PersonalPlaylist] = [] }
enum PlatformMode { case SPOTIFY, YOUTUBE }
struct CollectionDetail { var platform = PlatformMode.SPOTIFY; var playlistEpisodes: [SpotifyPodcastEpisode]?; var kind = ""; var id = ""; var title = "" }
struct SearchResponse { var query = ""; var podcasts: SpotifyPodcastMatches? }
struct PodcastPlaybackQueue { var upcoming: [SpotifyPodcastEpisode] = [] }
struct PodcastVideoSelection { var episode: SpotifyPodcastEpisode }
struct PodcastShortsSelection { var episodes: [SpotifyPodcastEpisode] }
@MainActor final class PlayerStore {
    let spotify = SpotifyEngine()
    let spotifyPodcasts = SpotifyPodcastStore()
    var spotifyPersonalLibrary = PersonalLibrary()
    var podcastEpisode: SpotifyPodcastEpisode?
    var podcastPlaybackEpisode: SpotifyPodcastEpisode?
    var podcastEpisodePlaylist: [SpotifyPodcastEpisode]?
    var podcastVideo: PodcastVideoSelection?
    var podcastShorts: PodcastShortsSelection?
    var podcastShow: SpotifyPodcastShow?
    var collectionDetail: CollectionDetail?
    var platform = PlatformMode.SPOTIFY
    var searchResults: SearchResponse?
    var searchQuery = ""
}

@MainActor final class SpotifyPodcastStore {
    var sessionID = UUID()
    var signedIn = false
    var latest: [SpotifyPodcastEpisode] = []
    var listeningHistory: [SpotifyPodcastListeningEntry] = []
    var playbackQueue = PodcastPlaybackQueue()
    var playbackQueueOffset: Int?
    var feed: SpotifyPodcastFeed?
    var followed: [SpotifyPodcastShow]?
}
SWIFT_SOURCE
cat > "$T/main.swift" <<'SWIFT_SOURCE'
import XCTest
XCTMain([
    testCase([
        ("testNextOffsetUsesProviderRowsNotUsableResults", PodcastAuditInventoryTests.testNextOffsetUsesProviderRowsNotUsableResults),
        ("testDamagedRowsKeepOtherItemsWithoutClaimingComplete", PodcastAuditInventoryTests.testDamagedRowsKeepOtherItemsWithoutClaimingComplete),
        ("testEmptyPageBeforeAdvertisedEndAndBackwardsCursorAreIncomplete", PodcastAuditInventoryTests.testEmptyPageBeforeAdvertisedEndAndBackwardsCursorAreIncomplete),
        ("testMalformedNextAndUnconfirmedShortPageAreIncomplete", PodcastAuditInventoryTests.testMalformedNextAndUnconfirmedShortPageAreIncomplete),
        ("testRelativeSearchNextUsesOffsetWithoutExportingQuery", PodcastAuditInventoryTests.testRelativeSearchNextUsesOffsetWithoutExportingQuery),
        ("testHomeSectionWithMoreItemsReportsItsOwnTitleAndPartialCoverage", PodcastAuditInventoryTests.testHomeSectionWithMoreItemsReportsItsOwnTitleAndPartialCoverage)
    ])
])
SWIFT_SOURCE
"$SWIFT" -swift-version 5 -D DEBUG -enable-testing -module-name YtmRsLossless -emit-library -emit-module \
    -emit-module-path "$T/YtmRsLossless.swiftmodule" -o "$T/libYtmRsLossless.so" \
    "$T/Stubs.swift" "$T/EngineExtension.swift" "$T/PlayerExtension.swift" "$T/SpotifyPublicPodcasts.swift" \
    "$S/Data/SpotifyPodcasts.swift" "$T/JsonSafe.swift" "$S/Data/PodcastAuditCore.swift" "$S/Data/PodcastAuditInventory.swift"
"$SWIFT" -swift-version 5 -D DEBUG -I "$T" -L "$T" -lYtmRsLossless -o "$T/test" \
    "$T/main.swift" "$IOS/Tests/PodcastAuditInventoryTests.swift"
LD_LIBRARY_PATH="$T${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$T/test"

import XCTest
@testable import YtmRsLossless

final class SpotifyRecoveryTests: XCTestCase {
    private let show = SpotifyPodcastShow(id: String(repeating: "A", count: 22), title: "Test", publisher: "Studio", artwork: nil)

    func testRSSOnlyAcceptsDistinctSpotifyEpisodeLinks() throws {
        let id = String(repeating: "B", count: 22)
        let xml = """
        <rss xmlns:itunes="urn:itunes"><channel>
        <item><title>First</title><link>https://open.spotify.com/episode/\(id)?si=123</link><itunes:duration>01:30</itunes:duration></item>
        <item><title>Duplicate</title><link>https://open.spotify.com/episode/\(id)</link></item>
        <item><title>Other</title><link>https://example.org/episode/\(show.id)</link></item>
        <item><title>Wrong type</title><link>https://open.spotify.com/show/\(show.id)</link></item>
        </channel></rss>
        """
        let rows = PublisherTranscript(show: show).parseEpisodes(Data(xml.utf8))
        XCTAssertEqual(rows.map(\.id), [id])
        XCTAssertEqual(rows.first?.durationMs, 90000)
        XCTAssertEqual(rows.first?.show?.id, show.id)
    }

    func testLocalFallbackSeparatesShowsAndPreservesCursor() {
        func item(_ n: Int, _ program: SpotifyPodcastShow?) -> SpotifyPodcastEpisode {
            .init(id: String(repeating: "B", count: 21) + String(n), title: "Test", description: "",
                  artwork: nil, durationMs: 60000, releaseDate: "2026-01-0\(n)", explicit: false, show: program)
        }
        let a = item(1, show), b = item(2, show)
        let other = SpotifyPodcastShow(id: "other", title: show.title, publisher: show.publisher, artwork: nil)
        let items = SpotifyPodcastPage<SpotifyPodcastEpisode>.localItems(showID: show.id,
            sources: [[a, item(3, other)], [a, b, item(4, nil)]])
        XCTAssertEqual(items, [b, a])
        let page = SpotifyPodcastPage(items: items, nextOffset: 27)
        XCTAssertEqual(page.prefixPage(1, offset: 20).nextOffset, 21)
        XCTAssertEqual(page.prefixPage(20, offset: 20).nextOffset, 27)
    }

    func testTranscriptFailuresSeparateQuotaFromTransportAndMissing() {
        func failure(_ status: Int, quota: Bool = false) -> TranscriptFailure? {
            TranscriptFailure(NSError(domain: "SpotifyEngine", code: status, userInfo: ["quota": quota]))
        }
        XCTAssertEqual(failure(401), .authentication)
        XCTAssertEqual(failure(403), .restricted)
        XCTAssertNil(failure(404))
        XCTAssertEqual(failure(429), .limited)
        XCTAssertEqual(failure(429, quota: true), .quota)
        XCTAssertEqual(failure(503), .temporary)
        XCTAssertEqual(TranscriptFailure(URLError(.notConnectedToInternet)), .offline)
    }

    func testNestedCaptionsAcceptSecondsAndMilliseconds() {
        let json = #"{"data":{"transcript":{"cues":[{"start":1.5,"end":2,"text":"one"},{"start_ms":"2200","end_ms":3500,"text":"two"}]}}}"#
        let lines = SpotifyEngine.parsePodcastTranscript(data: Data(json.utf8))
        XCTAssertEqual(lines.map(\.start), [1.5, 2.2])
        XCTAssertEqual(lines.map(\.end), [2, 3.5])
    }
}

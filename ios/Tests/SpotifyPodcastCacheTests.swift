import Foundation
import XCTest
@testable import YtmRsLossless

final class SpotifyPodcastCacheTests: XCTestCase {
    func testScrollingKeepsVisibleFeedUntilRefreshAndNeverCrossesSessions() {
        let session = UUID()
        var snapshot = PodcastFeedSnapshot()
        let first = SpotifyPodcastEpisode(id: "first", title: "First", description: "",
                                         artwork: nil, durationMs: 500, releaseDate: "", explicit: false, show: nil)
        let cached = SpotifyPodcastFeed(episodes: [first])
        let fresh = SpotifyPodcastFeed(episodes: [first], fromHome: true)
        snapshot.capture(nil, session: session)
        XCTAssertFalse(snapshot.isPinned(to: session))
        snapshot.capture(cached, session: session)
        XCTAssertEqual(snapshot.displayed(fresh, session: session)?.fromHome, false)
        XCTAssertNil(snapshot.displayed(nil, session: UUID()))
        snapshot.receive(fresh, session: session, browsing: true, previewing: false)
        XCTAssertEqual(snapshot.displayed(fresh, session: session), cached)
        snapshot.receive(fresh, session: session, browsing: false, previewing: true)
        XCTAssertEqual(snapshot.displayed(fresh, session: session), cached)
        snapshot.receive(fresh, session: session, browsing: false, previewing: false)
        XCTAssertEqual(snapshot.displayed(cached, session: session)?.fromHome, true)
    }

    @MainActor
    func testRecommendationChecksBypassFreshCacheAndThrottleRapidEvents() async {
        var date = Date.now
        let refresh = PodcastRefresh(now: { date })
        refresh.invalidate(fetchedAt: date)
        var attempts = 0
        let check: @MainActor () async -> Bool = {
            attempts += 1
            return true
        }
        await refresh.load(force: false, maxAge: 0, operation: check)
        XCTAssertEqual(attempts, 1)
        date.addTimeInterval(29)
        await refresh.load(force: false, maxAge: 0, operation: check)
        XCTAssertEqual(attempts, 1)
        date.addTimeInterval(1)
        await refresh.load(force: false, maxAge: 0, operation: check)
        XCTAssertEqual(attempts, 2)
    }

    func testPersonalFeedRestoresOnlyForMatchingSessionAndSurvivesPublicRefresh() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Discovery.json")
        let cache = SpotifyPodcastCache(file: file)
        let episode = SpotifyPodcastEpisode(id: "personal", title: "Personal", description: "",
                                            artwork: nil, durationMs: 500, releaseDate: "", explicit: false, show: nil)
        let home = SpotifyPodcastFeed(episodes: [episode], fromHome: true)
        let charts = SpotifyPodcastFeed(shows: [SpotifyPodcastShow(id: "public", title: "Public", publisher: "", artwork: nil)])
        cache.write(.init(feed: charts, fetchedAt: .now))
        XCTAssertNil(cache.personalizedFeed(for: "first"))
        cache.savePersonalized(home, for: "first")
        cache.savePersonalized(charts, for: "first")
        cache.savePersonalized(SpotifyPodcastFeed(fromHome: true), for: "first")

        let restored = SpotifyPodcastCache(file: file)
        XCTAssertEqual(restored.personalizedFeed(for: "first"), home)
        XCTAssertNil(restored.personalizedFeed(for: "second"))
        XCTAssertEqual(restored.read()?.feed, charts)
        restored.clearPersonalized()
        XCTAssertNil(restored.personalizedFeed(for: "first"))
        XCTAssertEqual(restored.read()?.feed, charts)
    }

    func testCacheKeepsPublicEpisodesWhenRefreshOnlyHasShows() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = SpotifyPodcastCache(file: folder.appendingPathComponent("Discovery.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let show = SpotifyPodcastShow(id: "show", title: "Public show", publisher: "Publisher", artwork: nil)
        let episode = SpotifyPodcastEpisode(id: "episode", title: "An episode", description: "",
                                            artwork: nil, durationMs: 500, releaseDate: "", explicit: false, show: show)
        cache.write(.init(feed: SpotifyPodcastFeed(shows: [show], episodes: [episode]), fetchedAt: date))
        cache.write(.init(feed: SpotifyPodcastFeed(shows: [show]), fetchedAt: date.addingTimeInterval(900)))
        cache.write(.init(feed: SpotifyPodcastFeed(shows: [show], fromHome: true), fetchedAt: date.addingTimeInterval(900)))
        let cached = try XCTUnwrap(cache.read())

        XCTAssertEqual(cached.feed.episodes, [episode])
        XCTAssertEqual(cached.fetchedAt, date)
    }

    @MainActor
    func testLeavingAndReturningJoinsTheOriginalLoad() async {
        let refresh = PodcastRefresh()
        var count = 0
        var result: String?
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (released, signalReleased) = AsyncStream<Void>.makeStream()

        let firstView = Task {
            await refresh.load(force: false) {
                count += 1
                signalEntered.yield()
                for await _ in released { break }
                result = Task.isCancelled ? nil : "Loaded"
                return result != nil
            }
        }
        for await _ in entered { break }
        firstView.cancel()
        let secondView = Task {
            await refresh.load(force: false) {
                count += 1
                return true
            }
        }
        signalReleased.yield()
        signalReleased.finish()
        signalEntered.finish()
        await secondView.value
        await firstView.value

        XCTAssertEqual(count, 1)
        XCTAssertEqual(result, "Loaded")
    }

    @MainActor
    func testAutomaticRefreshWaitsForExpiryAndManualRefreshBypassesIt() async {
        var date = Date(timeIntervalSince1970: 1_000)
        let refresh = PodcastRefresh(now: { date })
        var count = 0
        let load: @MainActor () async -> Bool = {
            count += 1
            return true
        }
        refresh.invalidate(fetchedAt: date)
        date.addTimeInterval(899)
        await refresh.load(force: false, operation: load)
        XCTAssertEqual(count, 0)

        date.addTimeInterval(1)
        await refresh.load(force: false, operation: load)
        await refresh.load(force: false, operation: load)
        XCTAssertEqual(count, 1)

        await refresh.load(force: true, operation: load)
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testFailedRefreshDoesNotMarkContentFresh() async {
        var date = Date(timeIntervalSince1970: 1_000)
        let refresh = PodcastRefresh(now: { date })
        var count = 0
        let load: @MainActor () async -> Bool = {
            count += 1
            return false
        }
        await refresh.load(force: false, operation: load)
        await refresh.load(force: false, operation: load)
        XCTAssertEqual(count, 1)

        date.addTimeInterval(30)
        await refresh.load(force: false, operation: load)
        XCTAssertEqual(count, 2)
    }

    func testScrollAnchorUsesFirstVisibleEpisode() {
        let frames = [
            "above": CGRect(x: 0, y: -300, width: 300, height: 200),
            "anchor": CGRect(x: 0, y: -50, width: 300, height: 150),
            "center": CGRect(x: 0, y: 140, width: 300, height: 240),
        ]
        XCTAssertEqual(PodcastFeedFocus.scrollAnchor(in: frames, viewportHeight: 500), "anchor")
        XCTAssertEqual(PodcastFeedFocus.episode(in: frames, viewportHeight: 500), "center")
    }
}

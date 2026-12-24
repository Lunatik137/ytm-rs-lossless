import Foundation
import XCTest
@testable import YtmRsLossless

final class SpotifyOfflinePolicyTests: XCTestCase {
    private typealias Page = SpotifyPodcastPage<Int>

    func testCachedSubsetRetainsBlockedCursor() {
        XCTAssertEqual(Page(items: [1, 2, 3], nextOffset: 9).prefixPage(1, offset: 9).nextOffset, 9)
        XCTAssertEqual(Page(items: [1, 2, 3], nextOffset: 12).prefixPage(1, offset: 9).nextOffset, 10)
        XCTAssertEqual(Page(items: [1, 2, 3], nextOffset: nil).prefixPage(0, offset: 9).nextOffset, 9)
    }

    func testUsableLocalPageIsOrderedAndDoesNotGuessEnd() {
        let partial = Page.cachedPrefix(ids: [1, 2, 3], rows: [3, 1, 2], id: \.self, total: nil, limit: 3)
        XCTAssertEqual(partial?.items, [1, 2, 3])
        XCTAssertEqual(partial?.nextOffset, 3)
        XCTAssertNil(Page.cachedPrefix(ids: [1, 2, 3], rows: [1, 2, 3], id: \.self, total: 20, limit: 20))
        let complete = Page.cachedPrefix(ids: [1, 2, 3], rows: [2, 1, 3], id: \.self, total: 3, limit: 20)
        XCTAssertEqual(complete?.items, [1, 2, 3]); XCTAssertNil(complete?.nextOffset)
    }

    func testMissingOrDuplicatedRowsCannotAdvanceLocalCursor() {
        XCTAssertNil(Page.cachedPrefix(ids: [1, 2, 3], rows: [1, 3], id: \.self, total: 3, limit: 3))
        XCTAssertNil(Page.cachedPrefix(ids: [1, 1, 3], rows: [1, 3], id: \.self, total: 3, limit: 3))
    }

    func testDenialsAndDisconnectionNeverUseRemoteFallback() {
        for code in [401, 403, 429] {
            XCTAssertTrue(SpotifyRequestCooldown.requiresLocalOnly(after: NSError(domain: "HTTP", code: code)))
        }
        XCTAssertTrue(SpotifyRequestCooldown.requiresLocalOnly(after: CancellationError()))
        XCTAssertTrue(SpotifyRequestCooldown.requiresLocalOnly(after: URLError(.notConnectedToInternet)))
        XCTAssertTrue(SpotifyRequestCooldown.requiresLocalOnly(after: URLError(.userAuthenticationRequired)))
    }

    func testLongRetryAfterIsNotShortenedOrAutomaticallyScheduled() async throws {
        let gate = SpotifyRequestCooldown()
        let now = Date()
        let delay: TimeInterval = 2 * 365 * 24 * 3600
        let error = await gate.limited(host: "api.spotify.com", retryAfter: String(Int(delay)), now: now)
        XCTAssertEqual(SpotifyRequestCooldown.deadline(for: error), now.addingTimeInterval(delay))
        XCTAssertFalse(SpotifyRequestCooldown.canRetry(error))
        let scheduled = await gate.waitForEpisodeRetry()
        XCTAssertFalse(scheduled)
        do { try await gate.check(host: "api.spotify.com", now: now.addingTimeInterval(delay - 1)); XCTFail() }
        catch { XCTAssertEqual((error as NSError).code, 429) }
    }

    func testExplicitQuotaWithoutResetDoesNotRetryAfterAnInventedHour() async {
        let gate = SpotifyRequestCooldown()
        let now = Date()
        for header in [nil, "invalid"] as [String?] {
            let error = await gate.limited(host: "example.invalid", retryAfter: header, now: now, quota: true)
            XCTAssertFalse(SpotifyRequestCooldown.canRetry(error))
            do { try await gate.check(host: "example.invalid", now: now.addingTimeInterval(86400)); XCTFail() }
            catch { XCTAssertEqual((error as NSError).code, 429) }
        }
    }

    func testCancelledScreenReturnsEvenIfUnderlyingWorkIsStillCleaningUp() async throws {
        actor Signal {
            private(set) var opened = false
            private var listeners: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if !opened { await withCheckedContinuation { listeners.append($0) } }
            }
            func open() {
                opened = true
                let pending = listeners; listeners.removeAll()
                pending.forEach { $0.resume() }
            }
        }
        let shared = SpotifySearchCache<Int>(), started = Signal(), release = Signal(), finished = Signal()
        let screen = Task { try await shared.result(query: "fixture", generation: 1) {
            await started.open(); await release.wait(); await finished.open()
            return 1
        } }
        await started.wait()
        // A failing implementation must still let the test terminate.
        let watchdog = Task { try await Task.sleep(for: .seconds(2)); await release.open() }
        defer { watchdog.cancel() }
        screen.cancel()
        do { _ = try await screen.value; XCTFail("Cancelled caller received a result") } catch is CancellationError {}
        let alreadyFinished = await finished.opened
        XCTAssertFalse(alreadyFinished)
        let replacement = try await shared.result(query: "fixture", generation: 1) { 2 }
        XCTAssertEqual(replacement, 2)
        await release.open(); await finished.wait()
    }

    func testPublicAPIPacingAndAdaptiveBackoff() {
        let api = "api.spotify.com"
        XCTAssertEqual(SpotifyRequestCooldown.spacingMilliseconds(host: api, intent: .playback, penalty: 0), 1000)
        XCTAssertEqual(SpotifyRequestCooldown.spacingMilliseconds(host: api, intent: .background, penalty: 0), 2000)
        XCTAssertEqual(SpotifyRequestCooldown.spacingMilliseconds(host: api, intent: .suggestion, penalty: 1), 4000)
        XCTAssertEqual(SpotifyRequestCooldown.spacingMilliseconds(host: api, intent: .search, penalty: 55), 8000)
    }

    func testInvalidCacheAgeAndUnsafePathsDoNotTouchDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SpotifyCatalogCache(directory: root)
        for key in ["", ".", "..", "../other", "nested/path", "nested\\path"] {
            await cache.write(23, group: .home, key: key, revision: 0)
            let found = await cache.read(Int.self, group: .home, key: key, age: 60)
            XCTAssertNil(found)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        await cache.write(23, group: .home, key: "valid", revision: 0)
        let invalid = await cache.read(Int.self, group: .home, key: "valid", age: -1)
        XCTAssertNil(invalid)
    }

    func testDiskEvictsInRecencyOrderEvenForUnequalSizes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SpotifyCatalogCache(directory: root, memoryLimit: 100, diskLimit: 10)
        await cache.write("x", group: .home, key: "older", revision: 0) // 3 bytes
        await cache.write("12345", group: .home, key: "recent", revision: 0) // 7
        await cache.write("abc", group: .home, key: "newest", revision: 0) // 5
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("home").path)
        XCTAssertEqual(files, ["newest"])
    }
}

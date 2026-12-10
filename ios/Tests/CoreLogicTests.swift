import XCTest
@testable import YtmRsLossless

final class CoreLogicTests: XCTestCase {

    func testAppSettingsClampsOutOfRangeValues() {
        let raw = AppSettings(
            playbackSpeed: 5.0,
            eqBandsMb: [-5000, 0, 5000],
            bassBoostStrength: 2500,
            lyricsTextScale: 0.2,
            lyricsOffsetMs: -9000
        )
        let clamped = raw.clamped()
        XCTAssertEqual(clamped.playbackSpeed, 2.0, accuracy: 0.001)
        XCTAssertEqual(clamped.bassBoostStrength, 1000)
        XCTAssertEqual(Double(clamped.lyricsTextScale), 0.7, accuracy: 0.001)
        XCTAssertEqual(clamped.lyricsOffsetMs, -2000)
        XCTAssertEqual(clamped.eqBandsMb, [0, 0, 0, 0, 0])
    }

    func testAppSettingsRoundTripsJson() throws {
        let original = AppSettings(
            qualityMode: .YTM_ONLY,
            eqEnabled: true,
            eqPreset: .VOCAL,
            lyricsTranslateLang: "vi",
            themePreset: .OCEAN
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testJsonSafeHandlesNSNullAndMismatchedTypes() {
        let raw = """
        {
          "avatarImage": null,
          "images": {"items": [null, {"sources": [{"url": null, "width": 300}]}]},
          "ownerV2": {"data": null},
          "yrc": null,
          "performer": null,
          "count": "not-an-int",
          "flag": true
        }
        """
        let obj = JsonSafe.parseObject(Data(raw.utf8))
        XCTAssertNotNil(obj)
        XCTAssertNil(JsonSafe.dict(obj?["avatarImage"]))
        let items = JsonSafe.array(JsonSafe.dict(obj?["images"])?["items"])
        XCTAssertEqual(items?.count, 2)
        XCTAssertNil(JsonSafe.dict(items?.first))
        XCTAssertNil(JsonSafe.dict(JsonSafe.dict(obj?["ownerV2"])?["data"]))
        XCTAssertNil(JsonSafe.dict(obj?["yrc"]))
        XCTAssertNil(JsonSafe.dict(obj?["performer"]))
        XCTAssertNil(JsonSafe.string(obj?["images"]))
        XCTAssertNil(JsonSafe.int(obj?["count"]))
        XCTAssertNil(JsonSafe.int(obj?["flag"]))
        XCTAssertEqual(JsonSafe.bool(obj?["flag"]), true)
    }

    func testLosslessMatchingVietnameseAndIsrc() {
        let target = TrackItem(
            id: "sp:123",
            title: "Đừng Làm Trái Tim Anh Đau (feat. Sơn Tùng M-TP)",
            artist: "Sơn Tùng M-TP",
            durationSec: 278,
            spotify: true,
            isrc: "VN0123456789"
        )
        let isrcScore = LosslessMatching.scoreMatch(
            target: target,
            candTitle: "Other",
            candArtist: "Other",
            candDurSec: 200,
            candIsrc: "VN0123456789"
        )
        XCTAssertEqual(isrcScore, 1.0, accuracy: 0.001)

        let titleScore = LosslessMatching.scoreMatch(
            target: target,
            candTitle: "Dung Lam Trai Tim Anh Dau",
            candArtist: "Son Tung M-TP",
            candDurSec: 279,
            candIsrc: nil
        )
        XCTAssertGreaterThan(titleScore, 0.90)
        XCTAssertEqual(LosslessMatching.normalizeDurationSec(278_400), 278)
    }

    func testLyricsParserLrcYrcAndTtml() {
        let lrc = "[00:12.50]Hello\n[00:16.00]World"
        let lrcLines = LyricsParser.finalizeLines(LyricsParser.parseLrc(lrc), songDurMs: 30_000)
        XCTAssertEqual(lrcLines.count, 3) // intro + 2 lines
        XCTAssertTrue(lrcLines[0].instrumental)
        XCTAssertEqual(lrcLines[1].text, "Hello")

        let yrc = "[1000,2000](1000,500,0)Hi (1500,1500,0)there"
        let yrcLines = LyricsParser.parseYrc(yrc, songDurMs: 10_000)
        XCTAssertEqual(yrcLines.count, 1)
        XCTAssertEqual(yrcLines[0].words.count, 2)
        XCTAssertEqual(yrcLines[0].words[0].text, "Hi ")

        let ttml = """
        <p begin="1.0s" end="4.0s" ttm:agent="v2">
          <span begin="1.0s" end="2.0s">Secret </span>
          <span begin="2.0s" end="3.5s">night</span>
        </p>
        """
        let ttmlLines = LyricsParser.parseTtml(ttml, songDurMs: 10_000)
        XCTAssertEqual(ttmlLines.count, 1)
        XCTAssertEqual(ttmlLines[0].agent, "v2")
        XCTAssertEqual(ttmlLines[0].words.count, 2)
    }

    func testResolvedAudioQualityBadge() {
        let hiRes = ResolvedAudio(codec: "FLAC", lossless: true, bitDepth: 24, sampleRate: 48000)
        XCTAssertEqual(hiRes.qualityBadge(), "FLAC 24b/48.0k")

        let aac = ResolvedAudio(codec: "AAC", lossless: false, bitrateKbps: 128)
        XCTAssertEqual(aac.qualityBadge(), "AAC 128k")

        let offline = ResolvedAudio(codec: "FLAC", lossless: true, bitDepth: 16, sampleRate: 44100, isLocal: true)
        XCTAssertEqual(offline.qualityBadge(), "FLAC 16b/44.1k · Offline")
    }

    func testSpotifyStrictChunkUrlScanner() {
        let fakeJs = #"e=>({101:"search",102:"home-page"}[e]+"."+{"101":"a1b2c3d4","102":"deadbeef"}[e]+".js")"#
        let urls = SpotifyEngine.parseStrictChunkUrls(fakeJs)
        XCTAssertTrue(urls.contains("https://open.spotifycdn.com/cdn/build/web-player/search.a1b2c3d4.js"))
        XCTAssertTrue(urls.contains("https://open.spotifycdn.com/cdn/build/web-player/home-page.deadbeef.js"))
    }

    func testMergeLikedTracksPreservesLocalAndExcludesUnliked() {
        let local = [
            TrackItem(id: "yt:new1", title: "Local New", artist: "A"),
            TrackItem(id: "yt:dup", title: "Dup Local", artist: "B")
        ]
        let remote = [
            TrackItem(id: "yt:dup", title: "Dup Remote", artist: "B"),
            TrackItem(id: "yt:removed", title: "Removed", artist: "C"),
            TrackItem(id: "yt:keep", title: "Keep", artist: "D")
        ]
        let merged = PlayerStore.mergeLikedTracks(remote: remote, local: local, unlikedIds: ["yt:removed"])
        XCTAssertEqual(merged.map { $0.id }, ["yt:new1", "yt:dup", "yt:keep"])
        XCTAssertEqual(merged[1].title, "Dup Local")
    }

    func testYtmThumbUpscalerUpgradesGoogleAndYtimgUrls() {
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/abc=w60-h60-l90-rj", px: 720),
            "https://lh3.googleusercontent.com/abc=w720-h720-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://yt3.ggpht.com/abc=s88-c-k-c0x00ffffff-no-rj", px: 720),
            "https://yt3.ggpht.com/abc=w720-h720-p-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://lh3.googleusercontent.com/x=w1440-h600-p-l90-rj", px: 720),
            "https://lh3.googleusercontent.com/x=w720-h720-l90-rj"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://i.ytimg.com/vi/abc123/mqdefault.jpg?sqp=-oaymwEW", px: 720),
            "https://i.ytimg.com/vi/abc123/hqdefault.jpg"
        )
        XCTAssertEqual(
            YtmEngine.upscaleThumb("https://i.scdn.co/image/ab67616d0000b2731234", px: 720),
            "https://i.scdn.co/image/ab67616d0000b2731234"
        )
    }

    func testJioSaavnDesEcbAndFoldedQueriesAndQqMusicBackwardCompat() throws {
        XCTAssertEqual(
            LosslessMatching.saavnDecryptUrl("iPPGVzyogeiPwpro65A0eUaQggN+8+J4mELBR5ZydMKU+KewMUhPxQ=="),
            "https://aac.saavncdn.com/123/test_96.mp4"
        )
        XCTAssertNil(LosslessMatching.saavnDecryptUrl("   "))
        XCTAssertNil(LosslessMatching.saavnDecryptUrl("not-valid-base64!!!"))

        let vnTrack = TrackItem(id: "sp:xr", title: "x\u{01B0}\u{01A1}ng r\u{1ED3}ng (intro)", artist: "Dangrangto, DONAL")
        let queries = LosslessMatching.buildQueries(vnTrack)
        XCTAssertTrue(queries.contains("x\u{01B0}\u{01A1}ng r\u{1ED3}ng (intro) Dangrangto"))
        XCTAssertTrue(queries.contains("xuong rong intro dangrangto"))

        let legacyJson = #"{"qualityMode":"AUTO_LOSSLESS","sourceQobuzHiRes":true}"#
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJson.utf8))
        XCTAssertTrue(decoded.sourceQqMusic)
        XCTAssertTrue(AudioSourceId.allCases.contains(.QQ_MUSIC))
    }

    @MainActor
    func testSearchHistoryRecordsQueriesTracksAndDeletesIndividually() {
        let t1 = TrackItem(id: "sp:1", title: "SECRET", artist: "TINH HA")
        let t2 = TrackItem(id: "yt:2", title: "Exit Sign", artist: "HIEUTHUHAI")

        var entries = PlayerStore.recordSearchQuery([], query: "secret")
        entries = PlayerStore.recordSearchTrack(entries, track: t1)
        entries = PlayerStore.recordSearchTrack(entries, track: t2)
        entries = PlayerStore.recordSearchQuery(entries, query: "SECRET")

        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].query, "SECRET")
        XCTAssertEqual(entries[1].track?.id, "yt:2")
        XCTAssertEqual(entries[2].track?.id, "sp:1")

        let afterTrackRemove = PlayerStore.removeSearchEntry(entries, entry: RecentSearchEntry(track: t1))
        XCTAssertEqual(afterTrackRemove.count, 2)
        XCTAssertEqual(afterTrackRemove[0].query, "SECRET")
        XCTAssertEqual(afterTrackRemove[1].track?.id, "yt:2")

        let afterQueryRemove = PlayerStore.removeSearchEntry(afterTrackRemove, entry: RecentSearchEntry(query: "secret"))
        XCTAssertEqual(afterQueryRemove.count, 1)
        XCTAssertEqual(afterQueryRemove[0].track?.id, "yt:2")
    }
}

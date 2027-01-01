import Foundation

final class LyricsEngine {
    private let http: URLSession
    private let ytm: YtmEngine
    private let spotify: SpotifyEngine?

    init(session: URLSession, ytm: YtmEngine, spotify: SpotifyEngine? = nil) {
        self.http = session
        self.ytm = ytm
        self.spotify = spotify
    }

    func fetch(track: TrackItem) async -> LyricsResponse {
        let cleanTitle = stripFeat(cleanTitleForSearch(track.title))
        let cleanArtist = firstArtist(track.artist)
        guard !cleanTitle.isEmpty else { return LyricsResponse() }

        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        let cloudCacheKey = track.youtubeVideoID.map { "yt:\($0)" } ?? track.id
        if track.requiresExactYouTubeVideo, let videoID = track.youtubeVideoID {
            // Fast path: check Cloudflare KV first (~100ms, 0 AI calls)
            if let cached = await withTimeout(2.5, op: {
                await LyricsCloudClient.shared.fetchCachedLyrics(key: "yt:\(videoID)", songDurMs: songDurMs)
            }), !cached.isEmpty {
                let plain = cached.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                return LyricsParser.stripCreditLines(
                    LyricsResponse(lines: cached, plain: plain, source: "Cloud Lyrics", isWordSynced: cached.contains { !$0.words.isEmpty })
                )
            }
            let cap: (lines: [LyricLine], isManual: Bool) = await withTimeout(5.0) {
                await self.ytm.videoCaptions(for: videoID, songDurMs: songDurMs)
            } ?? (lines: [], isManual: false)
            if cap.lines.contains(where: { !$0.instrumental }) {
                let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                let src = cap.isManual ? "YouTube Captions Manual" : "YouTube Captions"
                return LyricsParser.stripCreditLines(
                    LyricsResponse(lines: cap.lines, plain: plain, source: src, isWordSynced: false)
                )
            }
        }

        enum LyricsRaceEvent {
            case response(LyricsResponse?)
            case graceDone
        }

        // Race all providers concurrently with fast timeouts & smart early-exit so a slow provider
        // never stalls lyrics display once a complete synced source has already responded.
        var candidates: [LyricsResponse] = await withTaskGroup(of: LyricsRaceEvent.self) { group in
            group.addTask {
                .response(await self.withTimeout(1.5) {
                    guard let cached = await LyricsCloudClient.shared.fetchCachedLyrics(key: cloudCacheKey, songDurMs: songDurMs),
                          !cached.isEmpty else { return nil }
                    let plain = cached.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                    return LyricsResponse(lines: cached, plain: plain, source: "Cloud Lyrics", isWordSynced: cached.contains { !$0.words.isEmpty })
                })
            }
            group.addTask { .response(await self.withTimeout(2.6) { await self.fetchUnison(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist) }) }
            group.addTask { .response(await self.withTimeout(2.6) { await self.fetchSpotify(track: track) }) }
            group.addTask { .response(await self.withTimeout(2.4) { await self.fetchNct(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist) }) }
            group.addTask { .response(await self.withTimeout(2.6) { await self.fetchNetease(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist) }) }
            group.addTask { .response(await self.withTimeout(2.6) { await self.fetchLrclib(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist) }) }
            group.addTask { .response(await self.withTimeout(2.8) { await self.fetchYouTubeMusic(track) }) }

            var collected: [LyricsResponse] = []
            var graceStarted = false

            while let event = await group.next() {
                switch event {
                case .graceDone:
                    group.cancelAll()
                    return collected
                case .response(let maybeResp):
                    guard let resp = maybeResp,
                          !resp.lines.isEmpty || !(resp.plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        continue
                    }
                    collected.append(resp)
                    let fullSynced = resp.lines.contains(where: { !$0.instrumental && $0.startMs > 0 })
                        && !self.isSeverelyTruncated(resp, songDurMs: songDurMs)
                    let isRefAlignedCloud = resp.source == "Cloud Lyrics"
                        && LyricsCloudClient.shared.readMemoryLyricsQuality(key: cloudCacheKey) == "ref-aligned"
                    if isRefAlignedCloud || (resp.isWordSynced && fullSynced && resp.source != "Cloud Lyrics") {
                        group.cancelAll()
                        return collected
                    }
                    if fullSynced && resp.source != "YouTube Captions" && !graceStarted {
                        graceStarted = true
                        group.addTask {
                            try? await Task.sleep(nanoseconds: 450_000_000)
                            return .graceDone
                        }
                    }
                }
            }
            return collected
        }

        if var cloud = candidates.first(where: { $0.source == "Cloud Lyrics" && !$0.lines.isEmpty && !isSeverelyTruncated($0, songDurMs: songDurMs) }) {
            let quality = LyricsCloudClient.shared.readMemoryLyricsQuality(key: cloudCacheKey)
            if quality != "ref-aligned" {
                // If an older legacy/ASR-only Cloud entry exists AND we also have accurate human-written plain lyrics
                // (e.g. YouTube Music / LRCLIB), show the synced Cloud lines immediately while triggering a background
                // upgrade to `ref-aligned` so misheard words are permanently fixed in KV.
                if let humanPlain = candidates.first(where: {
                    $0.source != "Cloud Lyrics" && $0.source != "YouTube Captions"
                        && !($0.plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })?.plain {
                    cloud.plain = humanPlain
                    cloud.isSynthesizedPlain = true
                }
            }
            return cloud
        }

        let hasSynced = candidates.contains { $0.lines.contains(where: { !$0.instrumental && $0.startMs > 0 }) && !isSeverelyTruncated($0, songDurMs: songDurMs) }
        if !hasSynced {
            if let retimed = await withTimeout(3.0, op: {
                await self.fetchOriginalRetimed(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist)
            }), !retimed.lines.isEmpty {
                candidates.append(retimed)
            }
        }
        let hasSyncedAfterRetimed = candidates.contains { $0.lines.contains(where: { !$0.instrumental && $0.startMs > 0 }) && !isSeverelyTruncated($0, songDurMs: songDurMs) }
        // Only search YouTube for captions if this track doesn't already have a YouTube video ID
        // (when track.youtubeVideoID != nil, fetchYouTubeMusic already ran in the parallel race above).
        if !hasSyncedAfterRetimed && track.youtubeVideoID == nil {
            if let fallbackYtm = await withTimeout(5.0, op: {
                await self.fetchYouTubeMusicBySearch(track: track, cleanTitle: cleanTitle, cleanArtist: cleanArtist)
            }), !fallbackYtm.lines.isEmpty || !(fallbackYtm.plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                candidates.append(fallbackYtm)
            }
        }

        guard var best = candidates.max(by: { scoreResponse($0, songDurMs: songDurMs) < scoreResponse($1, songDurMs: songDurMs) }) else {
            if let transcribed = await transcribeMissingTrackLyrics(track: track, songDurMs: songDurMs) {
                return transcribed
            }
            return LyricsResponse()
        }
        let effectiveDurMs = songDurMs > 0 ? songDurMs : (best.reportedDurationMs ?? 0)
        let hasHumanPlain = !(best.plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && best.source != "YouTube Captions"
            && best.source != "Cloud Lyrics"
        // Do NOT stall 10-15s running Groq Whisper ASR when accurate human-written lyrics already exist
        // (Whisper mishears Vietnamese rap/slang and adds massive latency). Only transcribe when no human
        // lyrics exist or when a synced source is severely truncated with no full plain fallback.
        let needsAudioSync = (best.lines.isEmpty && !hasHumanPlain)
            || (isSeverelyTruncated(best, songDurMs: effectiveDurMs) && !hasHumanPlain)
        if needsAudioSync,
           let transcribed = await transcribeMissingTrackLyrics(track: track, songDurMs: effectiveDurMs) {
            let bestCount = best.lines.filter { !$0.instrumental }.count
            let newCount = transcribed.lines.filter { !$0.instrumental }.count
            if best.lines.isEmpty || newCount > bestCount {
                return transcribed
            }
        }
        if best.source == "YouTube Captions", !best.lines.isEmpty {
            let cacheKey = track.youtubeVideoID.map { "yt:\($0)" } ?? track.id
            if let cached = await withTimeout(2.0, op: {
                await LyricsCloudClient.shared.fetchCachedLyrics(key: cacheKey, songDurMs: songDurMs)
            }), !cached.isEmpty {
                best.lines = cached
                best.plain = cached.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                best.source = "Cloud Lyrics"
                best.isWordSynced = cached.contains { !$0.words.isEmpty }
            }
        }
        if best.lines.isEmpty, let plain = best.plain {
            let synthesized = LyricsParser.synthesizePlainLines(plain, songDurMs: songDurMs)
            if !synthesized.isEmpty {
                best.lines = synthesized
                best.isSynthesizedPlain = true
            }
        }
        return LyricsParser.stripCreditLines(best)
    }

    /// Background forced-alignment: sends accurate human-written plain lyrics (`referenceLyrics`)
    /// alongside lightweight track audio to the Cloudflare Worker so Whisper extracts word timings
    /// and Gemini aligns the original text verbatim, caching `quality: "ref-aligned"` in KV.
    func alignPlainLyricsInBackground(
        track: TrackItem,
        plainLyrics: String,
        activeAudio: ResolvedAudio? = nil
    ) async -> LyricsResponse? {
        let durSec = max(track.effectiveDurationSec, Int((activeAudio?.durationMs ?? 0) / 1000))
        guard durSec >= 20, durSec <= 600 else { return nil }
        let refLines = plainLyrics
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard refLines.count >= 3 else { return nil }
        let songDurMs = Int64(durSec) * 1000
        return await transcribeMissingTrackLyrics(
            track: track,
            songDurMs: songDurMs,
            referenceLyrics: refLines,
            activeAudio: activeAudio
        )
    }

    private func fetchSpotify(track: TrackItem) async -> LyricsResponse? {
        guard track.isSpotify, let spotify, spotify.isSignedIn else { return nil }
        return await spotify.fetchTrackLyrics(trackId: track.spotifyTrackId,
                                              durationMs: Int64(track.effectiveDurationSec) * 1000)
    }

    func upgradeAsrLyricsFromAudio(track: TrackItem, fallbackAsrLines: [LyricLine] = []) async -> LyricsResponse? {
        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        // When YouTube ASR captions already exist, polish them directly via Gemini (2-3s, keeps fine line-level
        // timestamps and avoids Whisper singing/outro hallucinations on heavy instrumentals).
        if !fallbackAsrLines.isEmpty {
            let cacheKey = track.youtubeVideoID.map { "yt:\($0)" } ?? track.id
            if let polished = await LyricsCloudClient.shared.polishYouTubeAsrLyrics(
                key: cacheKey,
                title: track.title,
                artist: track.artist,
                lines: fallbackAsrLines,
                songDurMs: songDurMs
            ), !polished.isEmpty {
                let plain = polished.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                return LyricsResponse(lines: polished, plain: plain, source: "Cloud Lyrics", isWordSynced: polished.contains { !$0.words.isEmpty })
            }
        }
        // Only fall back to full-audio Whisper transcription when no usable captions exist.
        return await transcribeMissingTrackLyrics(track: track, songDurMs: songDurMs)
    }

    private func transcribeMissingTrackLyrics(
        track: TrackItem,
        songDurMs: Int64,
        referenceLyrics: [String]? = nil,
        activeAudio: ResolvedAudio? = nil
    ) async -> LyricsResponse? {
        let knownVideoID = track.youtubeVideoID ?? activeAudio?.resolvedVideoId
        let cacheKey = track.youtubeVideoID.map { "yt:\($0)" } ?? track.id
        var aliasKey: String? = (track.youtubeVideoID == nil && knownVideoID != nil) ? "yt:\(knownVideoID!)" : nil
        var effectiveReferenceLyrics = referenceLyrics
        let hasRef = (effectiveReferenceLyrics?.count ?? 0) >= 3
        // Check Cloudflare KV first (primary key, then YouTube alias key) — 0 tokens if already cached at desired quality.
        for lookupKey in [cacheKey, aliasKey].compactMap({ $0 }) {
            if let cached = await LyricsCloudClient.shared.fetchCachedLyrics(key: lookupKey, songDurMs: songDurMs),
               !cached.isEmpty {
                let quality = LyricsCloudClient.shared.readMemoryLyricsQuality(key: lookupKey)
                if !hasRef || quality == "ref-aligned" {
                    let plain = cached.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                    let hasWords = cached.contains { !$0.words.isEmpty }
                    return LyricsResponse(lines: cached, plain: plain, source: "Cloud Lyrics", isWordSynced: hasWords)
                }
            }
        }

        // Only transcribe tracks up to 10 minutes long so audio stays within Worker upload limits.
        let effDurSec = max(track.effectiveDurationSec, Int((activeAudio?.durationMs ?? 0) / 1000))
        guard effDurSec <= 600 else { return nil }

        var audioData: Data? = nil
        var filename = "track.m4a"
        var uploadMime = "audio/mp4"
        var resolvedVideoID = knownVideoID

        // Path 1: Reuse the exact non-HLS stream already resolved & playing in PlayerStore when within Worker size limit.
        if let active = activeAudio, !active.url.isEmpty, !active.isHls {
            if active.isLocal {
                let fileURL = URL(fileURLWithPath: active.url)
                if let local = try? Data(contentsOf: fileURL), !local.isEmpty, local.count <= 15_500_000 {
                    audioData = local
                    let ext = fileURL.pathExtension.lowercased()
                    if ext == "mp3" { filename = "track.mp3"; uploadMime = "audio/mpeg" }
                    else if ext == "webm" { filename = "track.webm"; uploadMime = "audio/webm" }
                    else if ext == "ogg" || ext == "opus" { filename = "track.ogg"; uploadMime = "audio/ogg" }
                    else if ext == "flac" { filename = "track.flac"; uploadMime = "audio/flac" }
                }
            } else if !active.lossless, let streamURL = URL(string: active.url) {
                if let downloaded = await downloadAudioFast(url: streamURL, headers: active.httpHeaders),
                   !downloaded.data.isEmpty, downloaded.data.count <= 15_500_000 {
                    audioData = downloaded.data
                    let mime = (downloaded.mimeType ?? active.codec).lowercased()
                    if mime.contains("webm") { filename = "track.webm"; uploadMime = "audio/webm" }
                    else if mime.contains("mpeg") || mime.contains("mp3") { filename = "track.mp3"; uploadMime = "audio/mpeg" }
                }
            }
        }

        // Path 2: Use known YouTube videoId (from track OR LosslessResolver's `resolvedVideoId`, even when streaming HLS/FLAC)
        // to fetch direct M4A/WebM audio for Groq Whisper.
        if audioData == nil {
            if resolvedVideoID == nil {
                for query in LosslessMatching.buildQueries(track).prefix(3) {
                    guard let res = try? await ytm.search(query) else { continue }
                    let pool = res.tracks + res.videos
                    if let hit = pool.first(where: { cand in
                        LosslessMatching.scoreMatch(target: track, candTitle: cand.title, candArtist: cand.artist, candDurSec: cand.effectiveDurationSec) >= 0.75
                            || LosslessMatching.scoreYouTubeFallback(target: track, candTitle: cand.title, candArtist: cand.artist, candDurSec: cand.effectiveDurationSec) > 0
                    })?.youtubeVideoID {
                        resolvedVideoID = hit
                        break
                    }
                }
            }
            if track.youtubeVideoID == nil, let vid = resolvedVideoID {
                aliasKey = "yt:\(vid)"
            }
            guard let videoID = resolvedVideoID,
                  let direct = await ytm.resolveDirectAudioForTranscription(videoId: videoID),
                  let downloaded = await downloadAudioFast(url: direct.url, headers: direct.headers),
                  !downloaded.data.isEmpty, downloaded.data.count <= 15_500_000 else { return nil }
            audioData = downloaded.data
            let mime = (downloaded.mimeType ?? direct.mimeType).lowercased()
            if mime.contains("webm") {
                filename = "track.webm"
                uploadMime = "audio/webm"
            }
        }

        // Last-chance official reference lyrics check: never run blind Whisper ASR when YouTube Music
        // has official human-written plain lyrics for the resolved videoId.
        if (effectiveReferenceLyrics?.count ?? 0) < 3, let vid = resolvedVideoID {
            if let official = await withTimeout(2.5, op: { try? await self.ytm.lyrics(for: vid) }) {
                let refLines = official
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if refLines.count >= 3 {
                    effectiveReferenceLyrics = refLines
                }
            }
        }

        guard let finalAudio = audioData, !finalAudio.isEmpty else { return nil }
        guard let lines = await LyricsCloudClient.shared.transcribeTrackAudio(
            key: cacheKey,
            aliasKey: aliasKey,
            title: track.title,
            artist: track.artist,
            audioData: finalAudio,
            filename: filename,
            mimeType: uploadMime,
            songDurMs: songDurMs,
            referenceLyrics: effectiveReferenceLyrics
        ), !lines.isEmpty else { return nil }

        let plain = lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
        let hasWords = lines.contains { !$0.words.isEmpty }
        return LyricsResponse(lines: lines, plain: plain, source: "Cloud Lyrics", isWordSynced: hasWords)
    }

    /// Downloads audio quickly for Whisper transcription.
    /// YouTube `googlevideo.com` aggressively throttles single-shot GETs without `&range=` to ~30 KB/s
    /// (40s+ timeout for a 1.3 MB song), whereas 512 KB `&range=start-end` chunks finish in <0.5s.
    private func downloadAudioFast(url: URL, headers: [String: String]) async -> (data: Data, mimeType: String?)? {
        let isGoogleVideo = (url.host ?? "").lowercased().contains("googlevideo.com")
        if isGoogleVideo {
            var headReq = URLRequest(url: url, timeoutInterval: 10)
            headReq.httpMethod = "HEAD"
            for (k, v) in headers { headReq.setValue(v, forHTTPHeaderField: k) }
            if let (_, resp) = try? await http.data(for: headReq),
               let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) {
                let total = Int(httpResp.expectedContentLength)
                let mime = httpResp.mimeType
                if total > 0 && total <= 15_500_000 {
                    let chunkSize = 512 * 1024
                    var combined = Data()
                    combined.reserveCapacity(total)
                    var start = 0
                    let baseStr = url.absoluteString
                    let sep = baseStr.contains("?") ? "&" : "?"
                    var failed = false
                    while start < total {
                        let end = min(total - 1, start + chunkSize - 1)
                        guard let chunkURL = URL(string: "\(baseStr)\(sep)range=\(start)-\(end)") else {
                            failed = true
                            break
                        }
                        var cReq = URLRequest(url: chunkURL, timeoutInterval: 12)
                        for (k, v) in headers { cReq.setValue(v, forHTTPHeaderField: k) }
                        guard let (cData, cResp) = try? await http.data(for: cReq),
                              let cHttp = cResp as? HTTPURLResponse, (200...299).contains(cHttp.statusCode),
                              !cData.isEmpty else {
                            failed = true
                            break
                        }
                        combined.append(cData)
                        start += cData.count
                    }
                    if !failed && !combined.isEmpty {
                        return (combined, mime)
                    }
                }
            }
        }
        var req = URLRequest(url: url, timeoutInterval: 35)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await http.data(for: req),
              let httpResp = resp as? HTTPURLResponse, (200...299).contains(httpResp.statusCode),
              !data.isEmpty, data.count <= 15_500_000 else { return nil }
        return (data, httpResp.mimeType)
    }

    private func fetchYouTubeMusic(_ track: TrackItem) async -> LyricsResponse? {
        guard let videoID = track.youtubeVideoID else { return nil }
        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        async let captions = ytm.videoCaptions(for: videoID, songDurMs: songDurMs)
        async let plainLyrics = try? ytm.lyrics(for: videoID)
        let cap = await captions
        let officialPlain = await plainLyrics
        // Only prefer YouTube Captions over official YouTube Music plain lyrics when captions are manually authored.
        // Auto-generated ASR captions mishear Vietnamese/rap words; official plain lyrics + `ref-aligned` AI produces 100% accurate text + timing.
        if cap.isManual && cap.lines.contains(where: { !$0.instrumental }) {
            let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
            return LyricsResponse(lines: cap.lines, plain: plain, source: "YouTube Captions Manual", isWordSynced: false)
        }
        if let text = officialPlain, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return LyricsResponse(plain: text, source: "YouTube Music")
        }
        if cap.lines.contains(where: { !$0.instrumental }) {
            let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
            return LyricsResponse(lines: cap.lines, plain: plain, source: "YouTube Captions", isWordSynced: false)
        }
        return nil
    }

    private func fetchYouTubeMusicBySearch(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        if let existingID = track.youtubeVideoID {
            let cap = await ytm.videoCaptions(for: existingID, songDurMs: Int64(track.effectiveDurationSec) * 1000)
            if cap.lines.contains(where: { !$0.instrumental }) {
                let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                let src = cap.isManual ? "YouTube Captions Manual" : "YouTube Captions"
                return LyricsParser.stripCreditLines(
                    LyricsResponse(lines: cap.lines, plain: plain, source: src, isWordSynced: false)
                )
            }
            return nil
        }
        let query = [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty,
              let response = try? await ytm.search(query) else { return nil }
        let results = response.tracks + response.videos
        guard !results.isEmpty else { return nil }
        let wantTitle = LosslessMatching.norm(cleanTitle)
        let wantDur = track.effectiveDurationSec
        let matches = results.filter { item in
            guard item.youtubeVideoID != nil else { return false }
            let t = LosslessMatching.norm(stripFeat(cleanTitleForSearch(item.title)))
            let titleOk = !wantTitle.isEmpty && (t == wantTitle || t.contains(wantTitle) || wantTitle.contains(t))
            let durOk = wantDur <= 0 || item.effectiveDurationSec <= 0 || abs(item.effectiveDurationSec - wantDur) <= 15
            return titleOk && durOk && !hasLyricsVersionConflict(track.title, item.title)
        }
        // Check official YouTube Music plain lyrics FIRST (fast, ~0.5s, 100% verbatim human text)
        // before spending seconds fetching auto-generated YouTube Captions.
        for item in matches.prefix(3) {
            if let videoID = item.youtubeVideoID,
               let text = try? await ytm.lyrics(for: videoID),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return LyricsResponse(plain: text, source: "YouTube Music")
            }
        }
        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        var asrFallback: LyricsResponse? = nil
        for item in matches.prefix(2) {
            guard let videoID = item.youtubeVideoID else { continue }
            let cap = await ytm.videoCaptions(for: videoID, songDurMs: songDurMs)
            if cap.isManual && cap.lines.contains(where: { !$0.instrumental }) {
                let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                return LyricsResponse(lines: cap.lines, plain: plain, source: "YouTube Captions Manual", isWordSynced: false)
            }
            if asrFallback == nil && cap.lines.contains(where: { !$0.instrumental }) {
                let plain = cap.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
                asrFallback = LyricsResponse(lines: cap.lines, plain: plain, source: "YouTube Captions", isWordSynced: false)
            }
        }
        return asrFallback
    }

    private func scoreResponse(_ resp: LyricsResponse, songDurMs: Int64 = 0) -> Int {
        let vocalLines = resp.lines.filter { !$0.instrumental }
        let tier: Int
        if resp.isWordSynced && !vocalLines.isEmpty {
            tier = 300
        } else if vocalLines.contains(where: { $0.startMs > 0 }) {
            if resp.source == "YouTube Captions Manual" { tier = 250 }
            else if resp.source == "YouTube Captions" { tier = 180 }
            else { tier = 200 }
        } else {
            tier = 100
        }
        let bias: Int
        if resp.source?.hasPrefix("Unison") == true { bias = 30 }
        else if resp.source == "Spotify" { bias = 25 }
        else if resp.source == "NCT" { bias = 22 }
        else if resp.source?.hasPrefix("NetEase") == true { bias = 20 }
        else if resp.source == "YouTube Music" { bias = 40 }
        else if resp.source?.hasPrefix("YouTube Captions") == true { bias = 15 }
        else if resp.source == "Original · Retimed" { bias = 8 }
        else { bias = 10 }

        let penalty = isSeverelyTruncated(resp, songDurMs: songDurMs) ? 120 : 0
        return tier + bias - penalty
    }

    private func isSeverelyTruncated(_ resp: LyricsResponse, songDurMs: Int64) -> Bool {
        let effDurMs = songDurMs > 0 ? songDurMs : (resp.reportedDurationMs ?? 0)
        guard effDurMs >= 75_000 else { return false }
        let vocalLines = resp.lines.filter { !$0.instrumental }
        guard !vocalLines.isEmpty,
              let lastStart = vocalLines.last?.startMs else { return false }
        let coverage = Double(lastStart) / Double(effDurMs)
        return (vocalLines.count < 16 && coverage < 0.55) || coverage < 0.48
    }

    private func fetchNct(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        let wantTitle = LosslessMatching.norm(cleanTitle)
        let wantArtist = LosslessMatching.norm(cleanArtist)
        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        let queries = [
            [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " "),
            cleanArtist.isEmpty ? "" : cleanTitle
        ].filter { !$0.isEmpty }
        var triedUrls = Set<String>()

        for (qIdx, q) in queries.enumerated() {
            guard let sUrl = URL(string: "https://www.nhaccuatui.com/ajax/search?q=\(enc(q))") else { continue }
            var sReq = URLRequest(url: sUrl, timeoutInterval: 6)
            sReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            sReq.setValue("https://www.nhaccuatui.com/", forHTTPHeaderField: "Referer")
            guard let (sData, sResp) = try? await http.data(for: sReq),
                  let code = (sResp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let root = JsonSafe.parseObject(sData),
                  let dataObj = JsonSafe.dict(root["data"]) else { continue }
            let songs = JsonSafe.dictArray(dataObj["song"])
            guard !songs.isEmpty else { continue }

            let ranked = songs.compactMap { item -> (String, Int)? in
                guard let urlStr = JsonSafe.string(item["url"]),
                      urlStr.hasPrefix("https://www.nhaccuatui.com/bai-hat/"),
                      !triedUrls.contains(urlStr) else { return nil }
                let rawName = JsonSafe.string(item["name"]) ?? ""
                let t = LosslessMatching.norm(stripFeat(cleanTitleForSearch(rawName)))
                guard !wantTitle.isEmpty,
                      t == wantTitle || (qIdx == 0 && (t.contains(wantTitle) || wantTitle.contains(t))) else { return nil }
                guard !hasLyricsVersionConflict(track.title, rawName) else { return nil }
                let singer = LosslessMatching.norm(JsonSafe.string(item["singer"]) ?? "")
                let slug = LosslessMatching.norm(urlStr)
                let artistHit = wantArtist.isEmpty || singer.contains(wantArtist) || slug.contains(wantArtist)
                let distinctiveTitle = cleanTitle.split(whereSeparator: \.isWhitespace).count >= 4
                guard artistHit || (t == wantTitle && distinctiveTitle) else { return nil }
                let score = (t == wantTitle ? 100 : 50) + (artistHit ? 60 : 0)
                return (urlStr, score)
            }.sorted { $0.1 > $1.1 }

            for (songUrlStr, _) in ranked.prefix(2) {
                triedUrls.insert(songUrlStr)
                guard let pageUrl = URL(string: songUrlStr) else { continue }
                var pReq = URLRequest(url: pageUrl, timeoutInterval: 6)
                pReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                guard let (pData, pResp) = try? await http.data(for: pReq),
                      let pCode = (pResp as? HTTPURLResponse)?.statusCode, (200...299).contains(pCode),
                      let html = String(data: pData, encoding: .utf8),
                      let lrcUrlStr = Self.extractNctLrcUrl(from: html),
                      let lrcUrl = URL(string: lrcUrlStr) else { continue }
                var lReq = URLRequest(url: lrcUrl, timeoutInterval: 6)
                lReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                guard let (lData, lResp) = try? await http.data(for: lReq),
                      let lCode = (lResp as? HTTPURLResponse)?.statusCode, (200...299).contains(lCode),
                      let decoded = LyricsParser.decodeNctLrc(lData) else { continue }
                let parsed = LyricsParser.parseLrc(decoded)
                guard parsed.count >= 4 else { continue }
                if songDurMs > 0, let lastStart = parsed.last?.startMs, lastStart > songDurMs + 10_000 {
                    continue
                }
                let lines = LyricsParser.finalizeLines(parsed, songDurMs: songDurMs)
                if lines.contains(where: { !$0.instrumental }) {
                    let plain = lines.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
                    return LyricsResponse(lines: lines, plain: plain, source: "NCT", isWordSynced: false)
                }
            }
        }
        return nil
    }

    private static func extractNctLrcUrl(from html: String) -> String? {
        let normalized = html.replacingOccurrences(of: "\\/", with: "/")
        let pattern = #"https://lyric\.nct\.vn/[^"'\s<>]+\.lrc"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = normalized as NSString
        guard let match = regex.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range)
    }

    private func fetchUnison(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        let durSec = track.effectiveDurationSec
        var urlStr = "https://unison.betterlyrics.org/lyrics?song=\(enc(cleanTitle))"
        if !track.isSpotify && !track.id.isEmpty {
            urlStr += "&v=\(enc(track.id))"
        }
        if !cleanArtist.isEmpty {
            urlStr += "&artist=\(enc(cleanArtist))"
        }
        if durSec > 0 { urlStr += "&duration=\(durSec)" }
        if let album = track.album, !album.isEmpty {
            urlStr += "&album=\(enc(album))"
        }

        guard let obj = await requestJsonObject(urlStr),
              let data = JsonSafe.dict(obj["data"]),
              let raw = JsonSafe.string(data["lyrics"]), !raw.isEmpty else {
            return nil
        }
        let format = (JsonSafe.string(data["format"]) ?? "").lowercased()
        let songDurMs = Int64(durSec) * 1000

        switch format {
        case "ttml":
            let parsed = LyricsParser.parseTtml(raw, songDurMs: songDurMs)
            let wordSynced = parsed.contains { $0.words.count > 1 || ($0.words.count == 1 && $0.words[0].durMs > 0) }
            let plain = parsed.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
            return LyricsResponse(
                lines: parsed,
                plain: plain.isEmpty ? nil : plain,
                source: wordSynced ? "Unison · Word-Sync" : "Unison",
                isWordSynced: wordSynced
            )
        case "lrc":
            let lines = LyricsParser.finalizeLines(LyricsParser.parseLrc(raw), songDurMs: songDurMs)
            let plain = lines.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
            return LyricsResponse(
                lines: lines,
                plain: plain.isEmpty ? nil : plain,
                source: "Unison",
                isWordSynced: false
            )
        case "plain":
            return LyricsResponse(plain: raw, source: "Unison")
        default:
            return nil
        }
    }

    private func fetchNetease(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        let queries = [
            [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " "),
            cleanArtist.isEmpty ? "" : cleanTitle
        ].filter { !$0.isEmpty }
        let wantTitle = LosslessMatching.norm(cleanTitle)
        let wantArtist = LosslessMatching.norm(cleanArtist)
        let wantDurMs = Int64(track.effectiveDurationSec) * 1000
        var triedIds = Set<String>()

        for (qIdx, q) in queries.enumerated() {
            guard let sUrl = URL(string: "https://music.163.com/api/cloudsearch/pc?s=\(enc(q))&type=1&limit=8") else { continue }
            var sReq = URLRequest(url: sUrl)
            sReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
            sReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

            guard let (sData, sResp) = try? await http.data(for: sReq),
                  let code = (sResp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let sJson = JsonSafe.parseObject(sData) else { continue }
            let songs = JsonSafe.dictArray(JsonSafe.dict(sJson["result"])?["songs"])
            guard !songs.isEmpty else { continue }

            let ranked = songs.compactMap { s -> (String, Int64, Int64)? in
                guard let id = JsonSafe.string(s["id"]), !triedIds.contains(id) else { return nil }
                let rawSongName = JsonSafe.string(s["name"]) ?? ""
                let t = LosslessMatching.norm(rawSongName)
                let arts = JsonSafe.dictArray(s["ar"] ?? s["artists"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: " ")
                let dt = JsonSafe.int64(s["dt"]) ?? 0
                let exactTitle = t == wantTitle
                guard exactTitle || (qIdx == 0 && (t.contains(wantTitle) || wantTitle.contains(t))) else { return nil }
                guard !hasLyricsVersionConflict(track.title, rawSongName) else { return nil }
                let durDiff = (wantDurMs > 0 && dt > 0) ? abs(wantDurMs - dt) : 0
                let maxDurDiff: Int64 = isSpecialVersionTitle(track.title) ? 5_000 : 10_000
                guard durDiff <= maxDurDiff else { return nil }
                let artistHit = wantArtist.isEmpty || LosslessMatching.norm(arts).contains(wantArtist)
                let distinctiveTitle = cleanTitle.split(whereSeparator: \.isWhitespace).count >= 4
                guard artistHit || (exactTitle && distinctiveTitle) else { return nil }
                let artistBonus: Int64 = artistHit ? 1000 : 0
                let titleBonus: Int64 = exactTitle ? 500 : 0
                let tightDurBonus: Int64 = durDiff <= 5_000 ? 300 : 0
                return (id, artistBonus + titleBonus + tightDurBonus - durDiff, dt)
            }.sorted { $0.1 > $1.1 }

            for (songId, _, dt) in ranked.prefix(3) {
                triedIds.insert(songId)
                let effDur = wantDurMs > 0 ? wantDurMs : dt
                if var resp = await fetchNeteaseLyric(songId: songId, songDurMs: effDur) {
                    if dt > 0 { resp.reportedDurationMs = dt }
                    return resp
                }
            }
        }
        return nil
    }

    private func fetchNeteaseLyric(songId: String, songDurMs: Int64) async -> LyricsResponse? {
        guard let lUrl = URL(string: "https://music.163.com/api/song/lyric/v1?id=\(songId)&lv=-1&tv=-1&rv=-1&yv=-1") else { return nil }
        var lReq = URLRequest(url: lUrl)
        lReq.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        lReq.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        guard let (lData, lResp) = try? await http.data(for: lReq),
              let lCode = (lResp as? HTTPURLResponse)?.statusCode, (200...299).contains(lCode),
              let lyrJson = JsonSafe.parseObject(lData) else { return nil }

        let yrcRaw = JsonSafe.string(JsonSafe.dict(lyrJson["yrc"])?["lyric"]) ?? ""
        let lrcRaw = JsonSafe.string(JsonSafe.dict(lyrJson["lrc"])?["lyric"]) ?? ""

        if !yrcRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let yrcLines = LyricsParser.parseYrc(yrcRaw, songDurMs: songDurMs)
            if yrcLines.contains(where: { !$0.instrumental }) {
                let plain = yrcLines.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
                return LyricsResponse(lines: yrcLines, plain: plain, source: "NetEase · Word-Sync", isWordSynced: true)
            }
        }
        if !lrcRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LyricsParser.parseLrc(lrcRaw).filter { line in
                let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return !t.contains("纯音乐") && !t.contains("请欣赏")
            }
            let lines = LyricsParser.finalizeLines(parsed, songDurMs: songDurMs)
            if lines.contains(where: { !$0.instrumental }) {
                let plain = lines.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
                return LyricsResponse(lines: lines, plain: plain, source: "NetEase", isWordSynced: false)
            }
        }
        return nil
    }

    private func fetchLrclib(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        let songDurMs = Int64(track.effectiveDurationSec) * 1000
        var baseGetUrl = "https://lrclib.net/api/get?track_name=\(enc(cleanTitle))"
        if !cleanArtist.isEmpty { baseGetUrl += "&artist_name=\(enc(cleanArtist))" }
        if track.effectiveDurationSec > 0 { baseGetUrl += "&duration=\(track.effectiveDurationSec)" }

        var getUrls: [String] = []
        if let album = track.album, !album.isEmpty {
            getUrls.append(baseGetUrl + "&album_name=\(enc(album))")
        }
        getUrls.append(baseGetUrl)

        var fallbackPlain: LyricsResponse?
        for url in getUrls {
            if let obj = await requestJsonObject(url) {
                let parsed = parseLrclibObject(obj, songDurMs: songDurMs)
                if !parsed.lines.isEmpty { return parsed }
                if fallbackPlain == nil, !(parsed.plain ?? "").isEmpty { fallbackPlain = parsed }
            }
        }

        let wantTitle = LosslessMatching.norm(cleanTitle)
        let wantArtist = LosslessMatching.norm(cleanArtist)
        let distinctiveTitle = cleanTitle.split(whereSeparator: \.isWhitespace).count >= 4
        let searchUrls = [
            "https://lrclib.net/api/search?q=\(enc([cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ")))",
            cleanArtist.isEmpty ? nil : "https://lrclib.net/api/search?track_name=\(enc(cleanTitle))"
        ].compactMap { $0 }

        for (idx, searchUrl) in searchUrls.enumerated() {
            guard let arr = await requestJsonArray(searchUrl) else { continue }
            let list = arr.compactMap { JsonSafe.dict($0) }.filter { item in
                let hasText = !(JsonSafe.string(item["syncedLyrics"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !(JsonSafe.string(item["plainLyrics"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard hasText else { return false }
                let t = LosslessMatching.norm(JsonSafe.string(item["trackName"]) ?? "")
                let a = LosslessMatching.norm(JsonSafe.string(item["artistName"]) ?? "")
                let artistHit = wantArtist.isEmpty || a.contains(wantArtist) || wantArtist.contains(a)
                if idx > 0 {
                    return !wantTitle.isEmpty && t == wantTitle && (artistHit || distinctiveTitle)
                }
                return artistHit || (t == wantTitle && distinctiveTitle)
            }
            guard !list.isEmpty else { continue }
            let maxDurDiff: Int64 = isSpecialVersionTitle(track.title) ? 5_000 : 8_000
            let filtered = list.filter { item in
                let candName = JsonSafe.string(item["trackName"]) ?? JsonSafe.string(item["name"]) ?? ""
                if !candName.isEmpty, hasLyricsVersionConflict(track.title, candName) {
                    return false
                }
                let d = Int64((JsonSafe.double(item["duration"]) ?? 0) * 1000.0)
                return songDurMs <= 0 || d <= 0 || abs(d - songDurMs) <= maxDurDiff
            }
            let pool = filtered
            let best = pool.min { a, b in
                let sa: Int64 = ((JsonSafe.string(a["syncedLyrics"]) ?? "").isEmpty ? 100_000 : 0)
                    + (songDurMs > 0 ? abs(Int64((JsonSafe.double(a["duration"]) ?? 0) * 1000) - songDurMs) : 0)
                let sb: Int64 = ((JsonSafe.string(b["syncedLyrics"]) ?? "").isEmpty ? 100_000 : 0)
                    + (songDurMs > 0 ? abs(Int64((JsonSafe.double(b["duration"]) ?? 0) * 1000) - songDurMs) : 0)
                return sa < sb
            }
            if let best = best {
                let parsed = parseLrclibObject(best, songDurMs: songDurMs)
                if !parsed.lines.isEmpty { return parsed }
                if fallbackPlain == nil, !(parsed.plain ?? "").isEmpty { fallbackPlain = parsed }
            }
        }
        return fallbackPlain
    }

    private func fetchOriginalRetimed(track: TrackItem, cleanTitle: String, cleanArtist: String) async -> LyricsResponse? {
        let editDurSec = Double(track.effectiveDurationSec)
        guard editDurSec >= 30, !cleanArtist.isEmpty,
              let parsed = LyricsSpeedEdit.parseOriginalTitle(cleanTitle) else { return nil }
        let origTitle = parsed.originalTitle
        let edit = parsed.edit
        let query = [origTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty,
              let arr = await requestJsonArray("https://lrclib.net/api/search?q=\(enc(query))") else {
            return nil
        }

        let wantTitle = LosslessMatching.norm(origTitle)
        let wantArtist = LosslessMatching.norm(cleanArtist)
        var candidates: [(durSec: Double, lines: [LyricLine], plain: String)] = []

        for raw in arr {
            guard let item = JsonSafe.dict(raw) else { continue }
            if (item["instrumental"] as? Bool) == true { continue }
            guard let synced = JsonSafe.string(item["syncedLyrics"]),
                  !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let candTitle = LosslessMatching.norm(JsonSafe.string(item["trackName"]) ?? "")
            let candArtist = LosslessMatching.norm(JsonSafe.string(item["artistName"]) ?? "")
            guard candTitle == wantTitle,
                  candArtist == wantArtist || candArtist.contains(wantArtist) || wantArtist.contains(candArtist) else {
                continue
            }
            guard let origDurSec = JsonSafe.double(item["duration"]), origDurSec >= 30,
                  edit.ratio(editDurationSec: editDurSec, originalDurationSec: origDurSec) != nil else {
                continue
            }
            let origDurMs = Int64((origDurSec * 1000.0).rounded())
            let finalized = LyricsParser.finalizeLines(LyricsParser.parseLrc(synced), songDurMs: origDurMs)
            guard finalized.contains(where: { !$0.instrumental }) else { continue }
            let plain = finalized.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
            let resp = LyricsResponse(lines: finalized, plain: plain, source: "Original · Retimed", isWordSynced: false)
            guard !isSeverelyTruncated(resp, songDurMs: origDurMs) else { continue }
            candidates.append((origDurSec, finalized, plain))
        }
        guard !candidates.isEmpty else { return nil }

        // Consensus duration cluster (matching Desktop's from_lrclib_original):
        // pick the duration with the most uploads within ±1s.
        let near: (Double, Double) -> Bool = { abs($0 - $1) <= 1.0 }
        let bestCenter = candidates.reversed().max { a, b in
            let countA = candidates.filter { near($0.durSec, a.durSec) }.count
            let countB = candidates.filter { near($0.durSec, b.durSec) }.count
            return countA < countB
        }?.durSec ?? candidates[0].durSec

        guard let chosen = candidates.first(where: { near($0.durSec, bestCenter) }),
              let ratio = edit.ratio(editDurationSec: editDurSec, originalDurationSec: chosen.durSec) else {
            return nil
        }
        let scaled = LyricsSpeedEdit.scaleLines(chosen.lines, ratio: ratio)
        return LyricsResponse(lines: scaled, plain: chosen.plain, source: "Original · Retimed", isWordSynced: false)
    }

    private func parseLrclibObject(_ obj: [String: Any], songDurMs: Int64) -> LyricsResponse {
        let synced = JsonSafe.string(obj["syncedLyrics"])
        let plainRaw = JsonSafe.string(obj["plainLyrics"])
        let plain = (plainRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? plainRaw : nil
        let lrclibDurMs = Int64(((JsonSafe.double(obj["duration"]) ?? 0) * 1000.0).rounded())
        let effDurMs = songDurMs > 0 ? songDurMs : lrclibDurMs
        let lines = (synced?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? LyricsParser.finalizeLines(LyricsParser.parseLrc(synced!), songDurMs: effDurMs)
            : []
        let fallbackPlain = lines.filter { !$0.instrumental }.map { $0.text }.joined(separator: "\n")
        return LyricsResponse(
            lines: lines,
            plain: plain ?? (fallbackPlain.isEmpty ? nil : fallbackPlain),
            source: "LRCLIB",
            isWordSynced: false,
            reportedDurationMs: lrclibDurMs > 0 ? lrclibDurMs : nil
        )
    }

    func translateLines(_ lines: [LyricLine], targetLang: String) async -> [LyricLine] {
        guard !lines.isEmpty, targetLang != "off" else { return lines }
        let sungIndices = lines.indices.filter { !lines[$0].instrumental && !lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !sungIndices.isEmpty else { return lines }

        var translatedMap: [Int: String] = [:]
        for start in stride(from: 0, to: sungIndices.count, by: 18) {
            let chunk = Array(sungIndices[start..<min(start + 18, sungIndices.count)])
            let joined = chunk.map { lines[$0].text }.joined(separator: "\n")
            let batch = await requestTranslateBatch(text: joined, targetLang: targetLang, expectedCount: chunk.count)
            for (pos, lineIdx) in chunk.enumerated() {
                if let tr = batch[pos], !tr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   tr.compare(lines[lineIdx].text, options: .caseInsensitive) != .orderedSame {
                    translatedMap[lineIdx] = tr
                }
            }
        }
        return lines.enumerated().map { idx, line in
            var copy = line
            copy.translation = translatedMap[idx]
            return copy
        }
    }

    private func requestTranslateBatch(text: String, targetLang: String, expectedCount: Int) async -> [String?] {
        let urlStr = "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=\(enc(targetLang))&dt=t&q=\(enc(text))"
        guard let url = URL(string: urlStr) else { return Array(repeating: nil, count: expectedCount) }
        var req = URLRequest(url: url)
        req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await http.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
              let root = JsonSafe.parseArray(data),
              let segments = JsonSafe.array(root.first) else {
            return Array(repeating: nil, count: expectedCount)
        }
        let full = segments.compactMap { seg -> String? in
            guard let arr = JsonSafe.array(seg) else { return nil }
            return JsonSafe.string(arr.first)
        }.joined()
        let split = full.components(separatedBy: "\n")
        return (0..<expectedCount).map { i in i < split.count ? split[i].trimmingCharacters(in: .whitespacesAndNewlines) : nil }
    }

    private func requestJsonObject(_ urlStr: String) async -> [String: Any]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("ytm-rs-lossless-ios/0.4.6", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await http.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else { return nil }
        return JsonSafe.parseObject(data)
    }

    private func requestJsonArray(_ urlStr: String) async -> [Any]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("ytm-rs-lossless-ios/0.4.6", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await http.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else { return nil }
        return JsonSafe.parseArray(data)
    }

    private func withTimeout<T>(_ seconds: TimeInterval, op: @escaping () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func isSpecialVersionTitle(_ title: String) -> Bool {
        let padded = " " + LosslessMatching.norm(title) + " "
        let markers = ["remix", "bootleg", "speed up", "sped up", "super sped up", "ultra sped up",
                       "slowed", "super slowed", "ultra slowed", "mega slowed", "extra slowed", "extreme slowed",
                       "reverb", "bass boosted", "nightcore", "live", "acoustic", "lofi", "lo fi",
                       "cover", "mashup", "8d", "instrumental", "karaoke", "edm", "vinahouse",
                       "parody", "nhac che", "nonstop"]
        return markers.contains { padded.contains(" " + $0 + " ") }
    }

    private func hasLyricsVersionConflict(_ lhs: String, _ rhs: String) -> Bool {
        let markers = ["remix", "bootleg", "speed up", "sped up", "super sped up", "ultra sped up",
                       "slowed", "super slowed", "ultra slowed", "mega slowed", "extra slowed", "extreme slowed",
                       "reverb", "bass boosted", "nightcore", "live", "acoustic", "lofi", "lo fi",
                       "cover", "mashup", "8d", "instrumental", "karaoke", "edm", "vinahouse",
                       "parody", "nhac che", "nonstop"]
        let a = " " + LosslessMatching.norm(lhs) + " "
        let b = " " + LosslessMatching.norm(rhs) + " "
        for marker in markers {
            let needle = " " + marker + " "
            if a.contains(needle) != b.contains(needle) { return true }
        }
        return false
    }

    private func cleanTitleForSearch(_ title: String) -> String {
        let s = LosslessMatching.cleanTitle(title)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stripFeat(_ title: String) -> String {
        LosslessMatching.stripFeaturing(title)
    }

    private func firstArtist(_ artist: String) -> String {
        for sep in [",", "&", "feat.", "ft.", " và "] {
            if let r = artist.range(of: sep, options: .caseInsensitive) {
                return String(artist[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return artist.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func enc(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

enum LyricsSpeedEdit: Equatable {
    case slowed
    case spedUp

    static func fromMarker(_ raw: String) -> LyricsSpeedEdit? {
        var marker = raw
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        for sep in [" + ", "+", " & ", " and "] {
            if let range = marker.range(of: sep) {
                let tail = marker[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if tail == "reverb" || tail == "bass boosted" {
                    marker = String(marker[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        switch marker {
        case "slowed down", "slowed", "super slowed", "ultra slowed", "mega slowed", "extra slowed", "extreme slowed", "daycore":
            return .slowed
        case "sped up", "speed up", "super sped up", "ultra sped up", "nightcore":
            return .spedUp
        default:
            return nil
        }
    }

    func ratio(editDurationSec: Double, originalDurationSec: Double) -> Double? {
        guard editDurationSec > 0, originalDurationSec > 0 else { return nil }
        let r = editDurationSec / originalDurationSec
        let range: ClosedRange<Double> = self == .slowed ? 1.02...2.2 : 0.45...0.98
        return range.contains(r) ? r : nil
    }

    static func parseOriginalTitle(_ title: String) -> (originalTitle: String, edit: LyricsSpeedEdit)? {
        let brackets: [(Character, Character)] = [
            ("(", ")"), ("[", "]"), ("{", "}"), ("<", ">"),
            ("（", "）"), ("［", "］"), ("｛", "｝"), ("＜", "＞"),
            ("【", "】"), ("「", "」"), ("『", "』"), ("〈", "〉"), ("《", "》"), ("〔", "〕"), ("⟨", "⟩")
        ]
        var idx = title.startIndex
        while idx < title.endIndex {
            let ch = title[idx]
            if let (_, close) = brackets.first(where: { $0.0 == ch }) {
                let innerStart = title.index(after: idx)
                if let closeIdx = title[innerStart...].firstIndex(of: close) {
                    let marker = String(title[innerStart..<closeIdx])
                    if let edit = fromMarker(marker) {
                        let before = title[..<idx].trimmingCharacters(in: .whitespacesAndNewlines)
                        let after = title[title.index(after: closeIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                        let original = [before, after].filter { !$0.isEmpty }.joined(separator: " ")
                        if !original.isEmpty { return (original, edit) }
                    }
                }
            }
            idx = title.index(after: idx)
        }
        for dash in [" - ", " – ", " — ", "-", "–", "—"] {
            if let range = title.range(of: dash) {
                let lead = title[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = title[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !lead.isEmpty, !tail.isEmpty else { continue }
                if let edit = fromMarker(lead) { return (tail, edit) }
                if let edit = fromMarker(tail) { return (lead, edit) }
            }
        }
        return nil
    }

    static func scaleLines(_ lines: [LyricLine], ratio: Double) -> [LyricLine] {
        func scale(_ ms: Int64) -> Int64 { Int64((Double(ms) * ratio).rounded()) }
        return lines.map { line in
            var copy = line
            copy.startMs = max(0, scale(line.startMs))
            copy.endMs = max(copy.startMs + 1, scale(line.endMs))
            copy.words = line.words.map { w in
                var wc = w
                wc.startMs = max(0, scale(w.startMs))
                wc.durMs = max(1, scale(w.durMs))
                return wc
            }
            return copy
        }
    }
}

enum LyricsParser {
    private final class TtmlSpanFrame {
        let isBg: Bool
        let startMs: Int64?
        let endMs: Int64?
        var buf = ""

        init(isBg: Bool, startMs: Int64?, endMs: Int64?) {
            self.isBg = isBg
            self.startMs = startMs
            self.endMs = endMs
        }
    }

    static func parseTtml(_ xml: String, songDurMs: Int64) -> [LyricLine] {
        var out: [LyricLine] = []
        guard let pRegex = try? NSRegularExpression(pattern: #"<p\b([^>]*)>(.*?)</p>"#, options: [.dotMatchesLineSeparators, .caseInsensitive]),
              let tagRegex = try? NSRegularExpression(pattern: #"<(/?)([A-Za-z0-9:_-]+)([^>]*)>"#, options: [.dotMatchesLineSeparators]) else {
            return []
        }

        let nsXml = xml as NSString
        for pMatch in pRegex.matches(in: xml, range: NSRange(location: 0, length: nsXml.length)) {
            let pAttrs = nsXml.substring(with: pMatch.range(at: 1))
            let pBody = nsXml.substring(with: pMatch.range(at: 2))
            let pStart = parseTtmlTimeMs(extractXmlAttr(pAttrs, localName: "begin")) ?? 0
            let pEnd = parseTtmlTimeMs(extractXmlAttr(pAttrs, localName: "end")) ?? 0
            let pAgent = extractXmlAttr(pAttrs, localName: "agent")

            var pWords: [LyricWord] = []
            var pPlainBuf = ""
            var stack: [TtmlSpanFrame] = []
            var skipDepth = 0
            let nsBody = pBody as NSString
            var cursor = 0

            func appendTextSegment(_ rawSeg: String) {
                guard !rawSeg.isEmpty, skipDepth == 0 else { return }
                let seg = decodeXmlEntities(rawSeg)
                if let activeTimed = stack.last(where: { $0.startMs != nil }) {
                    activeTimed.buf += seg
                } else {
                    if seg.contains(where: { $0.isWhitespace }) && !pWords.isEmpty {
                        let lastIdx = pWords.count - 1
                        if !pWords[lastIdx].text.hasSuffix(" ") {
                            pWords[lastIdx].text += " "
                        }
                    }
                    pPlainBuf += seg
                }
            }

            for m in tagRegex.matches(in: pBody, range: NSRange(location: 0, length: nsBody.length)) {
                if m.range.location > cursor {
                    appendTextSegment(nsBody.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
                }
                cursor = m.range.location + m.range.length

                let isClosing = nsBody.substring(with: m.range(at: 1)) == "/"
                let rawTag = nsBody.substring(with: m.range(at: 2))
                let tagLocal = rawTag.split(separator: ":").last.map { String($0).lowercased() } ?? rawTag.lowercased()
                let attrs = nsBody.substring(with: m.range(at: 3))
                let selfClosing = attrs.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/")

                if tagLocal == "br" {
                    appendTextSegment(" ")
                    continue
                }
                guard tagLocal == "span" else { continue }

                if !isClosing {
                    if skipDepth > 0 {
                        if !selfClosing { skipDepth += 1 }
                        continue
                    }
                    let role = extractXmlAttr(attrs, localName: "role") ?? ""
                    if role.compare("x-translation", options: .caseInsensitive) == .orderedSame ||
                        role.compare("x-roman", options: .caseInsensitive) == .orderedSame {
                        if !selfClosing { skipDepth = 1 }
                        continue
                    }
                    let frameIsBg = (role.compare("x-bg", options: .caseInsensitive) == .orderedSame) || (stack.last?.isBg == true)
                    let ws = parseTtmlTimeMs(extractXmlAttr(attrs, localName: "begin"))
                    let we = parseTtmlTimeMs(extractXmlAttr(attrs, localName: "end"))
                    if !selfClosing {
                        stack.append(TtmlSpanFrame(isBg: frameIsBg, startMs: ws, endMs: we))
                    }
                } else {
                    if skipDepth > 0 {
                        skipDepth -= 1
                        continue
                    }
                    if let popped = stack.popLast() {
                        let wTxt = popped.buf
                        if let ws = popped.startMs, !wTxt.isEmpty {
                            let dur = (popped.endMs.map { $0 >= ws ? $0 - ws : 250 }) ?? 250
                            pWords.append(LyricWord(startMs: ws, durMs: dur, text: wTxt, isBg: popped.isBg))
                        } else if !wTxt.isEmpty {
                            pPlainBuf += wTxt
                        }
                    }
                }
            }
            if cursor < nsBody.length {
                appendTextSegment(nsBody.substring(from: cursor))
            }

            let mainWords = pWords.filter { !$0.isBg }
            let fullText: String
            if !mainWords.isEmpty {
                fullText = mainWords.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !pWords.isEmpty {
                fullText = pWords.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                fullText = pPlainBuf.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if !fullText.isEmpty {
                let realStart: Int64 = (pStart == 0 ? (mainWords.first?.startMs ?? pWords.first?.startMs) : nil) ?? pStart
                let fallbackEnd: Int64 = pWords.last.map { $0.startMs + $0.durMs } ?? 0
                let realEnd: Int64 = pEnd > realStart ? pEnd : fallbackEnd
                out.append(LyricLine(startMs: realStart, endMs: realEnd, text: fullText, words: pWords, agent: pAgent))
            }
        }
        return finalizeLines(out.sorted { $0.startMs < $1.startMs }, songDurMs: songDurMs)
    }

    static func parseLrc(_ lrc: String) -> [LyricLine] {
        guard let regex = try? NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]"#) else {
            return []
        }
        var out: [LyricLine] = []
        for rawLine in lrc.components(separatedBy: .newlines) {
            let ns = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let text = regex.stringByReplacingMatches(in: rawLine, range: NSRange(location: 0, length: ns.length), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            for m in matches {
                let minVal = Int64(ns.substring(with: m.range(at: 1))) ?? 0
                let secVal = Int64(ns.substring(with: m.range(at: 2))) ?? 0
                var msFrac: Int64 = 0
                if m.range(at: 3).location != NSNotFound {
                    let frac = ns.substring(with: m.range(at: 3))
                    let f = Int64(frac) ?? 0
                    switch frac.count {
                    case 1: msFrac = f * 100
                    case 2: msFrac = f * 10
                    case 3: msFrac = f
                    default: msFrac = 0
                    }
                }
                let startMs = (minVal * 60 + secVal) * 1000 + msFrac
                out.append(LyricLine(startMs: startMs, text: text))
            }
        }
        return out.sorted { $0.startMs < $1.startMs }
    }

    static func parseYrc(_ raw: String, songDurMs: Int64) -> [LyricLine] {
        guard let wordRegex = try? NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)([^(]*)"#) else {
            return []
        }
        var out: [LyricLine] = []
        for lineRaw in raw.components(separatedBy: .newlines) {
            let trimmed = lineRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") else { continue }
            let head = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let body = String(trimmed[trimmed.index(after: closeIdx)...])
            guard let comma = head.firstIndex(of: ",") else { continue }
            let startStr = String(head[..<comma])
            let durStr = String(head[head.index(after: comma)...])
            guard let startMs = Int64(startStr), let rawDur = Int64(durStr), startMs <= 86_400_000 else { continue }
            let durMs = max(rawDur, 0)

            let nsBody = body as NSString
            let words = wordRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length)).compactMap { m -> LyricWord? in
                guard let ws = Int64(nsBody.substring(with: m.range(at: 1))) else { return nil }
                let wd = Int64(nsBody.substring(with: m.range(at: 2))) ?? 0
                let wt = nsBody.substring(with: m.range(at: 3))
                return wt.isEmpty ? nil : LyricWord(startMs: ws, durMs: wd, text: wt)
            }
            let fullText = words.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fullText.isEmpty else { continue }
            out.append(LyricLine(startMs: startMs, endMs: startMs + durMs, text: fullText, words: words))
        }
        return finalizeLines(out.sorted { $0.startMs < $1.startMs }, songDurMs: songDurMs)
    }

    static func finalizeLines(_ rawLines: [LyricLine], songDurMs: Int64) -> [LyricLine] {
        guard !rawLines.isEmpty else { return [] }
        let withTiming: [LyricLine] = rawLines.enumerated().map { idx, line in
            let nextStart = (idx + 1 < rawLines.count) ? rawLines[idx + 1].startMs : nil
            let wordCount = max(1, line.text.split(whereSeparator: \.isWhitespace).count)
            let charCount = max(1, line.text.count)
            let estimatedVocalMs = min(max(Int64(wordCount) * 380 + Int64(charCount) * 45, 1_400), 6_200)
            let hasExplicitEnd = line.endMs > line.startMs
            let lastWordEnd: Int64? = line.words.map { $0.startMs + $0.durMs }.max()
            let effectiveEnd: Int64
            let wordSweepEnd: Int64
            if hasExplicitEnd {
                if let lwe = lastWordEnd, lwe > line.startMs, line.endMs - lwe >= 4_500 {
                    // Explicit endMs was stretched across a long instrumental outro/interlude past the last word.
                    effectiveEnd = lwe + 400
                    wordSweepEnd = lwe
                } else if line.words.isEmpty && (line.endMs - line.startMs) > estimatedVocalMs + 5_000 {
                    effectiveEnd = line.startMs + estimatedVocalMs
                    wordSweepEnd = effectiveEnd
                } else {
                    effectiveEnd = line.endMs
                    wordSweepEnd = line.endMs
                }
            } else if let ns = nextStart, ns > line.startMs {
                let gap = ns - line.startMs
                if gap > estimatedVocalMs + 5_000 {
                    // Long instrumental break before the next LRC line: end vocal sweep naturally
                    // so words don't crawl across 15-30s of music and instrumental dots appear.
                    effectiveEnd = line.startMs + estimatedVocalMs
                    wordSweepEnd = effectiveEnd
                } else {
                    effectiveEnd = ns
                    let pacedSpan = min(estimatedVocalMs, max(Int64((Double(gap) * 0.86).rounded()), min(gap, 800)))
                    wordSweepEnd = min(ns, line.startMs + pacedSpan)
                }
            } else if songDurMs > line.startMs {
                effectiveEnd = min(songDurMs, line.startMs + estimatedVocalMs)
                wordSweepEnd = effectiveEnd
            } else {
                effectiveEnd = line.startMs + estimatedVocalMs
                wordSweepEnd = effectiveEnd
            }
            var copy = line
            copy.endMs = effectiveEnd
            if copy.words.isEmpty {
                copy.words = synthesizeWords(text: line.text, startMs: line.startMs, endMs: wordSweepEnd)
            }
            return copy
        }

        var out: [LyricLine] = []
        if let firstStart = withTiming.first?.startMs, firstStart >= 3000 {
            out.append(LyricLine(startMs: 0, endMs: firstStart, instrumental: true))
        }
        for i in withTiming.indices {
            let cur = withTiming[i]
            out.append(cur)
            if i + 1 < withTiming.count {
                let next = withTiming[i + 1]
                if next.startMs - cur.endMs >= 4000 {
                    out.append(LyricLine(startMs: cur.endMs, endMs: next.startMs, instrumental: true))
                }
            }
        }
        // Append trailing outro `• • •` when instrumental music continues after the last vocal line
        // so the karaoke highlight moves cleanly off the final lyric line instead of getting stuck on it.
        if let last = withTiming.last, !last.instrumental {
            if songDurMs > 0 && songDurMs - last.endMs >= 3_500 {
                out.append(LyricLine(startMs: last.endMs, endMs: songDurMs, instrumental: true))
            } else if songDurMs <= 0 {
                out.append(LyricLine(startMs: last.endMs, endMs: last.endMs + 4_000, instrumental: true))
            }
        }
        return out
    }

    static func synthesizeWords(text: String, startMs: Int64, endMs: Int64) -> [LyricWord] {
        LyricWord.estimated(text: text, startMs: startMs, endMs: endMs)
    }

    static func decodeNctLrc(_ data: Data) -> String? {
        guard !data.isEmpty, let raw = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("[") && trimmed.contains("]") { return trimmed }
        let hex = trimmed.filter { !$0.isWhitespace }
        guard hex.count >= 8, hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        let key = Array("Lyr1cjust4nct".utf8)
        var s = Array(0...255).map { UInt8($0) }
        var j = 0
        for i in 0..<256 {
            j = (j + Int(s[i]) + Int(key[i % key.count])) & 0xFF
            s.swapAt(i, j)
        }
        var out = [UInt8](repeating: 0, count: bytes.count)
        var i = 0
        j = 0
        for k in bytes.indices {
            i = (i + 1) & 0xFF
            j = (j + Int(s[i])) & 0xFF
            s.swapAt(i, j)
            let t = (Int(s[i]) + Int(s[j])) & 0xFF
            out[k] = bytes[k] ^ s[t]
        }
        return String(bytes: out, encoding: .utf8)
    }

    static func synthesizePlainLines(_ plain: String, songDurMs: Int64) -> [LyricLine] {
        let rawRows = plain.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var entries: [(text: String, weight: Double, gapBefore: Double)] = []
        var pendingGap = 0.0
        for raw in rawRows {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !entries.isEmpty { pendingGap = min(pendingGap + 18.0, 36.0) }
                continue
            }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("nguồn:") || lower.hasPrefix("source:") { continue }
            let weight = 12.0 + Double(min(trimmed.count, 50))
            entries.append((trimmed, weight, pendingGap))
            pendingGap = 0.0
        }
        guard !entries.isEmpty else { return [] }

        let effectiveDurMs = songDurMs > 10_000 ? songDurMs : max(120_000, Int64(entries.count) * 3_500)
        let introMs: Int64 = effectiveDurMs > 25_000 ? min(8_000, effectiveDurMs / 18) : 0
        let outroMs: Int64 = effectiveDurMs > 25_000 ? effectiveDurMs - min(6_000, effectiveDurMs / 24) : effectiveDurMs
        let spanMs = max(Int64(entries.count) * 1_000, outroMs - introMs)
        let totalWeight = max(1.0, entries.reduce(0.0) { $0 + $1.weight + $1.gapBefore })

        var cursor = 0.0
        var built: [LyricLine] = []
        built.reserveCapacity(entries.count)
        for item in entries {
            cursor += item.gapBefore
            let startMs = introMs + Int64((Double(spanMs) * (cursor / totalWeight)).rounded())
            cursor += item.weight
            let endMs = max(startMs + 600, introMs + Int64((Double(spanMs) * (cursor / totalWeight)).rounded()))
            built.append(LyricLine(startMs: startMs, endMs: min(endMs, effectiveDurMs), text: item.text))
        }
        return finalizeLines(built, songDurMs: effectiveDurMs)
    }

    private static func extractXmlAttr(_ attrs: String, localName: String) -> String? {
        let pattern = #"(?:^|\s)(?:[A-Za-z0-9_-]+:)?\#(localName)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if m.range(at: 1).location != NSNotFound {
            let val = ns.substring(with: m.range(at: 1))
            if !val.isEmpty { return decodeXmlEntities(val) }
        }
        if m.range(at: 2).location != NSNotFound {
            return decodeXmlEntities(ns.substring(with: m.range(at: 2)))
        }
        return nil
    }

    private static func decodeXmlEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
    }

    private static func parseTtmlTimeMs(_ raw: String?) -> Int64? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasSuffix("ms"), let v = Double(raw.dropLast(2)) { return Int64(v) }
        if raw.hasSuffix("s"), let v = Double(raw.dropLast(1)) { return Int64(v * 1000.0) }
        let parts = raw.split(separator: ":").map(String.init)
        switch parts.count {
        case 1:
            return Double(parts[0]).map { Int64($0 * 1000.0) }
        case 2:
            guard let m = Int64(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60_000 + Int64(s * 1000.0)
        case 3:
            guard let h = Int64(parts[0]), let m = Int64(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3_600_000 + m * 60_000 + Int64(s * 1000.0)
        default:
            return nil
        }
    }

    // MARK: - Strip author / songwriter / credit lines from lyrics

    private static let creditTags: Set<String> = [
        "词", "詞", "作词", "作詞", "曲", "作曲", "词曲", "詞曲", "作词作曲", "作詞作曲",
        "编曲", "編曲", "和声", "和聲", "混音", "吉他", "制作人", "製作人", "演唱", "原唱", "翻唱",
        "后期", "後期", "和音", "录音", "錄音", "策划", "策劃", "伴奏", "美工", "海报", "海報", "旁白",
        "작사", "작곡", "편곡",
        "writtenby", "lyricsby", "composedby", "producedby", "arrangedby", "performedby",
        "wordsby", "musicby", "lyricist", "composer", "songwriter", "songwriters",
        "writer", "writers", "author", "producer", "arranger", "mixing", "mastering",
        "vocal", "vocals", "guitar", "bass", "drums", "singer", "artist",
        "sángtác", "sangtac", "tácgiả", "tacgia", "lời", "loi", "lờibàihát", "loibaihat",
        "lờiviệt", "loiviet", "nhạc", "nhac", "nhạcsĩ", "nhacsi", "nhạcvàlời", "nhacvaloi", "nhạc&lời", "nhac&loi",
        "casĩ", "casi", "trìnhbày", "trinhbay", "thểhiện", "thehien", "biểudiễn", "bieudien",
        "hòaâm", "hoàâm", "hoaam", "phốikhí", "phoikhi", "hòaâmphốikhí", "hoaamphoikhi",
        "thuâm", "thuam", "sảnxuất", "sanxuat",
    ]

    private static let creditPrefixesNoColon: [String] = [
        "written by ", "lyrics by ", "composed by ", "produced by ", "arranged by ",
        "music by ", "words by ", "performed by ", "music & lyrics by ", "music and lyrics by ",
        "words & music by ", "words and music by ", "songwriter ", "songwriters ",
        "sáng tác bởi ", "sáng tác ", "tác giả ", "nhạc và lời ", "nhạc & lời ",
        "trình bày bởi ", "trình bày ", "thể hiện ", "hòa âm phối khí ", "hoà âm phối khí ",
    ]

    static func isCreditLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // "Label: names" or "Label：names"
        if let sepIdx = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let label = String(trimmed[..<sepIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(trimmed[trimmed.index(after: sepIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty, !rest.isEmpty {
                let compact = label.lowercased().components(separatedBy: .whitespacesAndNewlines).joined()
                if creditTags.contains(compact) {
                    return true
                }
            }
        }

        // Uncoloned credit prefixes (e.g. "Written by Le Nguyen Hoang Vuong & W/N")
        let lower = trimmed.lowercased()
        return creditPrefixesNoColon.contains { lower.hasPrefix($0) && lower.count > $0.count }
    }

    static func stripCreditLines(_ response: LyricsResponse) -> LyricsResponse {
        var out = response
        out.lines = out.lines.filter { $0.instrumental || !isCreditLine($0.text) }
        if let plain = out.plain, !plain.isEmpty {
            let cleanedPlain = plain
                .components(separatedBy: .newlines)
                .filter { !isCreditLine($0) }
                .joined(separator: "\n")
            out.plain = cleanedPlain.isEmpty ? nil : cleanedPlain
        }
        return out
    }
}

import CommonCrypto
import Foundation

final class LosslessResolver {
    private let ytm: YtmEngine
    private let downloads: DownloadManager
    private let fastSession: URLSession

    private struct CachedResolve {
        let result: ResolveResult
        let expiresAt: Date
    }
    private let cacheLock = NSLock()
    private var resolveCache: [String: CachedResolve] = [:]

    init(ytm: YtmEngine, downloads: DownloadManager) {
        self.ytm = ytm
        self.downloads = downloads
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 3.5
        cfg.timeoutIntervalForResource = 5.0
        self.fastSession = URLSession(configuration: cfg)
    }

    private func cacheKey(track: TrackItem, settings: AppSettings, preferredSource: AudioSourceId, includeExtensions: Bool) -> String {
        "\(track.id)|\(preferredSource.rawValue)|\(settings.qualityMode.rawValue)|\(includeExtensions)|\(settings.preferredSourceOrder.map(\.rawValue).joined(separator: ","))"
    }

    private func cachedResult(for key: String) -> ResolveResult? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = resolveCache[key] else { return nil }
        if entry.expiresAt > Date() { return entry.result }
        resolveCache.removeValue(forKey: key)
        return nil
    }

    private func storeCachedResult(_ result: ResolveResult, for key: String) {
        guard !result.selected.isLocal, !result.selected.url.isEmpty else { return }
        let ttl: TimeInterval = result.selected.sourceId == .YOUTUBE ? 1500 : 900
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if resolveCache.count >= 40 {
            let now = Date()
            resolveCache = resolveCache.filter { $0.value.expiresAt > now }
            if resolveCache.count >= 40, let oldest = resolveCache.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                resolveCache.removeValue(forKey: oldest)
            }
        }
        resolveCache[key] = CachedResolve(result: result, expiresAt: Date().addingTimeInterval(ttl))
    }

    func invalidateCache(for trackId: String) {
        let prefix = "\(trackId)|"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for key in resolveCache.keys where key.hasPrefix(prefix) {
            resolveCache.removeValue(forKey: key)
        }
    }

    func prefetch(track: TrackItem, settings: AppSettings) async {
        guard downloads.localFile(for: track) == nil else { return }
        let key = cacheKey(track: track, settings: settings, preferredSource: .AUTO, includeExtensions: true)
        guard cachedResult(for: key) == nil else { return }
        _ = try? await resolve(track: track, settings: settings, preferredSource: .AUTO, includeExtensions: true)
    }

    func resolve(track: TrackItem, settings: AppSettings, preferredSource: AudioSourceId = .AUTO,
                 includeExtensions: Bool = true) async throws -> ResolveResult {
        let t0 = Date()

        // 1. Offline local file check (0ms)
        if preferredSource == .OFFLINE || preferredSource == .AUTO {
            if let fileUrl = downloads.localFile(for: track) {
                let ext = fileUrl.pathExtension.uppercased()
                let size = (try? FileManager.default.attributesOfItem(atPath: fileUrl.path)[.size] as? NSNumber)?.int64Value
                let audio = ResolvedAudio(
                    url: fileUrl.absoluteString,
                    codec: ext.isEmpty ? "AUDIO" : ext,
                    lossless: ext == "FLAC",
                    sourceLabel: "Offline",
                    sourceId: .OFFLINE,
                    durationMs: Int64(track.effectiveDurationSec) * 1000,
                    isLocal: true,
                    sizeBytes: size,
                    streamHost: "local",
                    resolveMs: 0
                )
                return ResolveResult(
                    selected: audio,
                    candidates: [audio],
                    trace: [ResolveTraceEntry(sourceId: .OFFLINE, sourceName: "Offline", elapsedMs: 0, matched: true, outcome: "File cục bộ (\(ext))")],
                    totalMs: 0
                )
            }
            if preferredSource == .OFFLINE {
                throw NSError(domain: "LosslessResolver", code: -1, userInfo: [NSLocalizedDescriptionKey: "Bài hát chưa được tải về máy"])
            }
        }

        // 1b. Fast in-memory URL cache check (~0ms)
        let key = cacheKey(track: track, settings: settings, preferredSource: preferredSource, includeExtensions: includeExtensions)
        if let hit = cachedResult(for: key) {
            return ResolveResult(selected: hit.selected, candidates: hit.candidates, trace: hit.trace, totalMs: 0)
        }

        // 2. Explicit pinned source
        if preferredSource != .AUTO {
            let pair = await probeSingleSource(track: track, sourceId: preferredSource)
            guard let audio = pair.0 else {
                throw NSError(domain: "LosslessResolver", code: -2, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy luồng từ \(preferredSource.label): \(pair.1.outcome)"])
            }
            let res = ResolveResult(selected: audio, candidates: [audio], trace: [pair.1], totalMs: elapsedMsSince(t0))
            storeCachedResult(res, for: key)
            return res
        }

        if track.requiresExactYouTubeVideo || settings.qualityMode == .YTM_ONLY {
            let ytPair = await probeSingleSource(track: track, sourceId: .YOUTUBE)
            guard let yt = ytPair.0 else {
                throw NSError(domain: "LosslessResolver", code: -3, userInfo: [NSLocalizedDescriptionKey: ytPair.1.outcome])
            }
            let res = ResolveResult(selected: yt, candidates: [yt], trace: [ytPair.1], totalMs: elapsedMsSince(t0))
            storeCachedResult(res, for: key)
            return res
        }

        if !settings.preferredSourceOrder.isEmpty {
            let result = await probeAllSources(track: track, settings: settings, includeExtensions: includeExtensions)
            guard let selected = result.candidates.first else {
                throw URLError(.resourceUnavailable)
            }
            let res = ResolveResult(selected: selected, candidates: result.candidates,
                                    trace: result.trace, totalMs: elapsedMsSince(t0))
            storeCachedResult(res, for: key)
            return res
        }

        // 3. True parallel first-lossless-wins race (including MySpoti/NCT in parallel — no sequential head-of-line stall)
        let raceSpecs: [(AudioSourceId, Double, Bool)] = {
            var list: [(AudioSourceId, Double, Bool)] = []
            if includeExtensions { list.append((.MYSPOTI, 2.8, true)) }
            if settings.sourceQobuzHiRes { list.append((.QOBUZ_HIRES, 3.0, false)) }
            if settings.sourceMonochrome { list.append((.MONOCHROME, 2.8, false)) }
            if settings.sourceNetease { list.append((.NETEASE, 2.2, false)) }
            if settings.sourceQqMusic { list.append((.QQ_MUSIC, 2.2, false)) }
            if settings.sourceJiosaavn { list.append((.JIOSAAVN, 2.0, false)) }
            list.append((.YOUTUBE, 5.5, false))
            return list
        }()

        let losslessSources: Set<AudioSourceId> = [.MYSPOTI, .QOBUZ_HIRES, .MONOCHROME, .NETEASE, .QQ_MUSIC]
        var pendingLossless = Set(raceSpecs.map(\.0).filter { losslessSources.contains($0) })
        let qobuzEnabled = pendingLossless.contains(.QOBUZ_HIRES)

        var collected: [ResolvedAudio] = []
        var trace: [ResolveTraceEntry] = []
        var qobuzFinished = !qobuzEnabled
        var firstLosslessAt: Date? = nil
        var ytAudioFallback: ResolvedAudio? = nil
        var ytOutcome: String = "Không tìm thấy nguồn phát"

        let racedResult: ResolveResult? = await withTaskGroup(of: (AudioSourceId, ResolvedAudio?, ResolveTraceEntry).self) { group in
            for (sid, timeoutSec, losslessOnly) in raceSpecs {
                group.addTask {
                    let inner = Task { await self.probeSingleSource(track: track, sourceId: sid, losslessOnly: losslessOnly) }
                    let pair = await self.awaitWithTimeout(seconds: timeoutSec, task: inner)
                        ?? (nil, ResolveTraceEntry(sourceId: sid, sourceName: sid.label, elapsedMs: Int64(timeoutSec * 1000), matched: false, outcome: "Quá thời gian chờ"))
                    return (sid, pair.0, pair.1)
                }
            }

            while let (sid, audio, entry) = await group.next() {
                trace.append(entry)
                if sid == .QOBUZ_HIRES { qobuzFinished = true }
                pendingLossless.remove(sid)
                if sid == .YOUTUBE {
                    ytAudioFallback = audio
                    ytOutcome = entry.outcome
                }
                if let audio {
                    collected.append(audio)
                    if audio.lossless && firstLosslessAt == nil {
                        firstLosslessAt = Date()
                    }
                    // Instant return on 24-bit Hi-Res or NCT Lossless
                    if audio.lossless && ((audio.bitDepth ?? 16) >= 24 || audio.sourceId == .NCT || audio.sourceId == .MYSPOTI) {
                        group.cancelAll()
                        return ResolveResult(selected: audio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
                    }
                }
                // Return immediately once any FLAC is ready AND either Qobuz already finished
                // or we already waited >= 0.7s after the first FLAC arrived.
                if let bestFlac = pickBestLossless(from: collected),
                   qobuzFinished || (firstLosslessAt.map { Date().timeIntervalSince($0) >= 0.7 } ?? false) {
                    group.cancelAll()
                    return ResolveResult(selected: bestFlac, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
                }
                // All lossless sources finished with no FLAC: return HQ or YouTube immediately if ready
                if pendingLossless.isEmpty {
                    if let bestHq = pickBestHq(from: collected) {
                        group.cancelAll()
                        return ResolveResult(selected: bestHq, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
                    }
                    if let yt = ytAudioFallback {
                        group.cancelAll()
                        return ResolveResult(selected: yt, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
                    }
                }
            }
            return nil
        }

        if let racedResult {
            storeCachedResult(racedResult, for: key)
            return racedResult
        }

        let finalAudio = pickBestLossless(from: collected)
            ?? pickBestHq(from: collected)
            ?? ytAudioFallback
            ?? collected.first
        guard let selected = finalAudio else {
            throw NSError(domain: "LosslessResolver", code: -4, userInfo: [NSLocalizedDescriptionKey: ytOutcome])
        }
        let res = ResolveResult(selected: selected, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
        storeCachedResult(res, for: key)
        return res
    }

    private func sourceTierPriority(_ id: AudioSourceId) -> Int {
        switch id {
        case .QOBUZ_HIRES: return 5
        case .MONOCHROME: return 4
        case .NETEASE: return 3
        case .QQ_MUSIC: return 2
        case .JIOSAAVN: return 1
        default: return 0
        }
    }

    private func pickBestLossless(from items: [ResolvedAudio]) -> ResolvedAudio? {
        items.filter { $0.lossless }.max { a, b in
            if (a.sourceId == .NCT) != (b.sourceId == .NCT) { return b.sourceId == .NCT }
            let ab = (a.bitDepth ?? 16) >= 24 ? 2 : 1
            let bb = (b.bitDepth ?? 16) >= 24 ? 2 : 1
            if ab != bb { return ab < bb }
            let asr = a.sampleRate ?? 44100
            let bsr = b.sampleRate ?? 44100
            if asr != bsr { return asr < bsr }
            return sourceTierPriority(a.sourceId) < sourceTierPriority(b.sourceId)
        }
    }

    private func pickBestHq(from items: [ResolvedAudio]) -> ResolvedAudio? {
        items.filter { ($0.bitrateKbps ?? 0) >= 256 }.max { a, b in
            let ak = a.bitrateKbps ?? 0
            let bk = b.bitrateKbps ?? 0
            if ak != bk { return ak < bk }
            return sourceTierPriority(a.sourceId) < sourceTierPriority(b.sourceId)
        }
    }

    func probeAllSources(track: TrackItem, settings: AppSettings, includeExtensions: Bool = true,
                         excluding excludedSources: Set<AudioSourceId> = []) async -> ResolveResult {
        let t0 = Date()
        let extensions: [AudioSourceId] = includeExtensions ? [.MYSPOTI] : []
        let youtubeOnly = track.requiresExactYouTubeVideo || settings.qualityMode == .YTM_ONLY
        let sources = (youtubeOnly ? [.YOUTUBE] : extensions + settings.orderedSources + [.YOUTUBE])
            .filter { !excludedSources.contains($0) }

        let pairs = await withTaskGroup(of: (Int, (ResolvedAudio?, ResolveTraceEntry)).self) { group in
            for (idx, sid) in sources.enumerated() {
                group.addTask {
                    guard settings.isSourceEnabled(sid) else {
                        return (idx, (nil, ResolveTraceEntry(sourceId: sid, sourceName: sid.label, elapsedMs: 0, matched: false, outcome: "Đã tắt trong Cài đặt")))
                    }
                    let task = Task { await self.probeSingleSource(track: track, sourceId: sid) }
                    let res = await self.awaitWithTimeout(seconds: sid == .MYSPOTI ? 19 : 5.5, task: task)
                        ?? (nil, ResolveTraceEntry(sourceId: sid, sourceName: sid.label, elapsedMs: 5500, matched: false, outcome: "Hết thời gian chờ"))
                    return (idx, res)
                }
            }
            var ordered = Array<(ResolvedAudio?, ResolveTraceEntry)?>(repeating: nil, count: sources.count)
            for await (idx, pair) in group { ordered[idx] = pair }
            return ordered.compactMap { $0 }
        }

        let candidates = pairs.compactMap { $0.0 }
        let trace = pairs.map { $0.1 }
        let selected = pickBestLossless(from: candidates)
            ?? candidates.first
            ?? ResolvedAudio(sourceLabel: "Không tìm thấy", sourceId: .YOUTUBE)
        return ResolveResult(selected: selected, candidates: candidates, trace: trace, totalMs: elapsedMsSince(t0))
    }

    private func probeSingleSource(track: TrackItem, sourceId: AudioSourceId,
                                   losslessOnly: Bool = false) async -> (ResolvedAudio?, ResolveTraceEntry) {
        let t0 = Date()
        var resolved: ResolvedAudio? = nil
        var errorMessage: String? = nil

        do {
            switch sourceId {
            case .NCT:
                resolved = try await MySpoti.resolve(track, losslessOnly: losslessOnly, provider: .NCT)
                if resolved == nil { errorMessage = "Cài và đăng nhập NCT Flow trong kho MySpoti, hoặc thử bài khác." }
            case .MYSPOTI:
                resolved = try await MySpoti.resolve(track, losslessOnly: losslessOnly)
            case .QOBUZ_HIRES:
                resolved = await tryQobuzHiRes(track)
            case .MONOCHROME:
                resolved = await tryMonochromeFlac(track)
            case .NETEASE:
                resolved = await tryNeteaseLosslessOrHq(track)
            case .QQ_MUSIC:
                resolved = await tryQqMusic(track)
            case .JIOSAAVN:
                resolved = await tryJioSaavnHq(track)
            case .YOUTUBE:
                let vid = try await resolveYtmVideoId(track)
                let expectedMs = Int64(track.effectiveDurationSec) * 1000
                var stream = try await ytm.resolveAudioStream(videoId: vid, fallbackMs: expectedMs)
                if track.youtubeVideoID != nil || !PlaybackDuration.isInflated(stream.durationMs, relativeTo: expectedMs) {
                    stream.resolvedVideoId = vid
                    resolved = stream
                }
            case .OFFLINE:
                if let file = downloads.localFile(for: track) {
                    let ext = file.pathExtension.uppercased()
                    let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
                    resolved = ResolvedAudio(
                        url: file.absoluteString,
                        codec: ext.isEmpty ? "FLAC" : ext,
                        lossless: ext == "FLAC",
                        sourceLabel: "Offline",
                        sourceId: .OFFLINE,
                        durationMs: Int64(track.effectiveDurationSec) * 1000,
                        isLocal: true,
                        sizeBytes: size,
                        streamHost: "local"
                    )
                }
            case .AUTO:
                resolved = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        let elapsed = elapsedMsSince(t0)
        if var audio = resolved {
            audio.resolveMs = elapsed
            let outcome = "\(audio.qualityBadge()) (\(audio.streamHost ?? audio.sourceLabel))"
            return (audio, ResolveTraceEntry(sourceId: sourceId, sourceName: sourceId.label, elapsedMs: elapsed, matched: true, outcome: outcome))
        }
        let failOutcome = errorMessage.map { String($0.prefix(64)) } ?? "Không khớp bản ghi"
        return (nil, ResolveTraceEntry(sourceId: sourceId, sourceName: sourceId.label, elapsedMs: elapsed, matched: false, outcome: failOutcome))
    }

    private func resolveYtmVideoId(_ track: TrackItem) async throws -> String {
        if let videoID = track.youtubeVideoID { return videoID }
        let queries = LosslessMatching.buildQueries(track)
        let bareTitle = LosslessMatching.stripFeaturing(LosslessMatching.cleanTitle(track.title))
        let allArtists = LosslessMatching.splitArtists(track.artist)
        var searchQueries: [String] = []
        func appendUnique(_ q: String) {
            let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !searchQueries.contains(where: { $0.compare(trimmed, options: .caseInsensitive) == .orderedSame }) else { return }
            searchQueries.append(trimmed)
        }
        if let first = queries.first { appendUnique(first) }
        // If title contains "Song - Remix/Version", also try core title + primary / secondary artist.
        if let dash = bareTitle.range(of: " - ") {
            let core = String(bareTitle[..<dash.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !core.isEmpty {
                if let a1 = allArtists.first { appendUnique("\(core) \(a1)") }
                if allArtists.count > 1 { appendUnique("\(core) \(allArtists[1])") }
            }
        } else if allArtists.count > 1, !bareTitle.isEmpty {
            appendUnique("\(bareTitle) \(allArtists[1])")
        }
        let bareWordCount = bareTitle.split(whereSeparator: \.isWhitespace).count
        let distinctiveTitle = bareWordCount >= 3
            || LosslessMatching.norm(bareTitle).count >= 10
            || (bareWordCount >= 2 && LosslessMatching.norm(bareTitle).count >= 6)
        if distinctiveTitle { appendUnique(bareTitle) }
        if searchQueries.isEmpty { appendUnique(track.title) }

        let expectedMs = Int64(track.effectiveDurationSec) * 1000
        var bestFallbackOverall: (cand: TrackItem, score: Double)? = nil
        var bestFullVersionOverall: (cand: TrackItem, score: Double)? = nil
        var bestEditionRescueOverall: (cand: TrackItem, score: Double)? = nil
        for query in searchQueries.prefix(4) {
            guard let res = try? await ytm.search(query) else { continue }
            let songIds = Set(res.tracks.map(\.id))
            let pool = res.tracks + res.videos
            guard !pool.isEmpty else { continue }
            let nonInflated = pool.filter { candidate in
                let ms = Int64(candidate.effectiveDurationSec) * 1000
                if expectedMs > 0 && ms > 0 && PlaybackDuration.isInflated(ms, relativeTo: expectedMs) {
                    return false
                }
                return true
            }
            // Tier 1: strict match (exact/OST title + exact artist + duration <= 10s)
            var bestStrict: (cand: TrackItem, score: Double)? = nil
            for cand in nonInflated {
                let s = LosslessMatching.scoreMatch(
                    target: track,
                    candTitle: cand.title,
                    candArtist: cand.artist,
                    candDurSec: cand.effectiveDurationSec
                )
                if s >= 0.75, bestStrict == nil || s > bestStrict!.score {
                    bestStrict = (cand, s)
                }
            }
            if let bestStrict {
                return bestStrict.cand.id
            }
            // Tier 2: safe YouTube fallback (official MVs with intro/outro, remixes, co-artists, label/alias channels)
            for cand in nonInflated {
                let s = LosslessMatching.scoreYouTubeFallback(
                    target: track,
                    candTitle: cand.title,
                    candArtist: cand.artist,
                    candDurSec: cand.effectiveDurationSec
                )
                if s > 0, bestFallbackOverall == nil || s > bestFallbackOverall!.score {
                    bestFallbackOverall = (cand, s)
                }
            }
            if let best = bestFallbackOverall, best.score >= 0.65 {
                return best.cand.id
            }
            // Tier 3: full-version / acronym rescue when Spotify has a shortened/edited cut
            // (e.g. 2:25 cut on Spotify vs 4:05 full official release or acronym title on YTM).
            for cand in pool {
                let s = LosslessMatching.scoreYouTubeFullVersionFallback(
                    target: track,
                    candTitle: cand.title,
                    candArtist: cand.artist,
                    candDurSec: cand.effectiveDurationSec
                )
                if s > 0, bestFullVersionOverall == nil || s > bestFullVersionOverall!.score {
                    bestFullVersionOverall = (cand, s)
                }
                let s4 = LosslessMatching.scoreYouTubeEditionRescue(
                    target: track,
                    candTitle: cand.title,
                    candArtist: cand.artist,
                    candDurSec: cand.effectiveDurationSec,
                    isSong: songIds.contains(cand.id)
                )
                if s4 > 0, bestEditionRescueOverall == nil || s4 > bestEditionRescueOverall!.score {
                    bestEditionRescueOverall = (cand, s4)
                }
            }
        }
        if let bestFallbackOverall {
            return bestFallbackOverall.cand.id
        }
        if let bestFullVersionOverall {
            return bestFullVersionOverall.cand.id
        }
        if let bestEditionRescueOverall {
            return bestEditionRescueOverall.cand.id
        }
        throw NSError(domain: "LosslessResolver", code: -5, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy bản ghi khớp trên YouTube Music: '\(track.title)'"])
    }

    // MARK: - Providers

    private func tryQobuzHiRes(_ track: TrackItem) async -> ResolvedAudio? {
        var queries: [String] = []
        if let isrc = track.isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !isrc.isEmpty {
            queries.append(isrc)
        }
        for q in LosslessMatching.buildQueries(track).prefix(3) where !queries.contains(q) {
            queries.append(q)
        }
        guard !queries.isEmpty else { return nil }

        var seenIds = Set<String>()
        var rankedAll: [(String, Double, Int, Int, Int)] = []

        for q in queries {
            let encQ = urlEnc(q)
            guard let url = URL(string: "https://arcod.xyz/api/search?q=\(encQ)&limit=20") else { continue }
            var req = URLRequest(url: url)
            req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await fastSession.data(for: req),
                  let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let root = JsonSafe.parseObject(data) else { continue }
            let items = JsonSafe.dictArray(
                JsonSafe.dict(JsonSafe.dict(root["data"])?["tracks"])?["items"]
            )
            for obj in items {
                guard let rawId = JsonSafe.string(obj["id"]) else { continue }
                let id = rawId.hasPrefix("tidal:") ? String(rawId.dropFirst(6)) : rawId
                guard !id.isEmpty, seenIds.insert(id).inserted else { continue }
                let baseTitle = JsonSafe.string(obj["title"]) ?? ""
                let version = JsonSafe.string(obj["version"])
                let fullTitle = (version?.isEmpty == false) ? "\(baseTitle) (\(version!))" : baseTitle
                let artist = JsonSafe.string(JsonSafe.dict(obj["performer"])?["name"])
                    ?? JsonSafe.string(JsonSafe.dict(obj["artist"])?["name"])
                    ?? JsonSafe.string(obj["artist"])
                    ?? JsonSafe.string(JsonSafe.dict(obj["composer"])?["name"])
                    ?? ""
                let dur = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["duration"]) ?? 0)
                let candIsrc = JsonSafe.string(obj["isrc"])
                let sc = LosslessMatching.scoreMatch(target: track, candTitle: fullTitle, candArtist: artist, candDurSec: dur, candIsrc: candIsrc)
                if sc >= 0.75 {
                    let catBits = JsonSafe.int(obj["maximum_bit_depth"]) ?? 16
                    let catRateKhz = JsonSafe.double(obj["maximum_sampling_rate"]) ?? 44.1
                    let catRateHz = catRateKhz < 1000.0 ? Int(catRateKhz * 1000.0) : Int(catRateKhz)
                    rankedAll.append((id, sc + (catBits >= 24 ? 0.05 : 0.0), dur, catBits, catRateHz))
                }
            }
            if rankedAll.contains(where: { $0.1 >= 0.90 }) { break }
        }

        let sorted = rankedAll.sorted { $0.1 > $1.1 }
        for (id, _, durSec, catBits, catRate) in sorted.prefix(3) {
            for qTier in ["27", "7", "6"] {
                guard let streamUrl = URL(string: "https://arcod.xyz/api/player/stream/\(id)?quality=\(qTier)") else { continue }
                var req = URLRequest(url: streamUrl)
                req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                guard let (data, resp) = try? await fastSession.data(for: req),
                      let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                      let root = JsonSafe.parseObject(data) else { continue }
                let streamData = JsonSafe.dict(root["data"]) ?? root
                if JsonSafe.bool(streamData["sample"]) == true ||
                    JsonSafe.bool(streamData["preview"]) == true ||
                    JsonSafe.bool(streamData["encrypted"]) == true {
                    continue
                }
                guard let candUrl = JsonSafe.string(streamData["url"])
                        ?? JsonSafe.string(streamData["streamUrl"])
                        ?? JsonSafe.string(streamData["downloadUrl"]),
                      candUrl.hasPrefix("https://"),
                      !candUrl.localizedCaseInsensitiveContains(".mpd") else { continue }

                if let probed = await probeFlacHeader(
                    urlStr: candUrl,
                    fallbackBits: catBits,
                    fallbackRate: catRate,
                    durSec: durSec > 0 ? durSec : track.effectiveDurationSec,
                    sourceId: .QOBUZ_HIRES,
                    sourceLabel: "Qobuz Hi-Res"
                ) {
                    return probed
                }
            }
        }
        return nil
    }

    private func tryMonochromeFlac(_ track: TrackItem) async -> ResolvedAudio? {
        let queries = LosslessMatching.buildQueries(track)
        guard !queries.isEmpty else { return nil }

        let bases = ["https://apiv2.monochrome.st/default", "https://tracks.monochrome.st"]
        for base in bases {
            var seenIds = Set<String>()
            var rankedAll: [(String, Double, Int)] = []

            for q in queries.prefix(2) {
                let encQ = urlEnc(q)
                guard let url = URL(string: "\(base)/search/tracks?q=\(encQ)&limit=12") else { continue }
                var req = URLRequest(url: url)
                req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                guard let (data, resp) = try? await fastSession.data(for: req),
                      let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                      let anyJson = JsonSafe.parseAny(data) else { continue }

                let candidates: [[String: Any]]
                if let dict = JsonSafe.dict(anyJson) {
                    candidates = JsonSafe.dictArray(dict["tracks"] ?? dict["items"] ?? dict["data"] ?? dict["results"])
                } else {
                    candidates = JsonSafe.dictArray(anyJson)
                }

                for obj in candidates {
                    if JsonSafe.bool(obj["playable"]) == false { continue }
                    let id = JsonSafe.string(obj["id"])
                        ?? JsonSafe.string(obj["trackId"])
                        ?? JsonSafe.string(obj["track_id"])
                        ?? ""
                    guard !id.isEmpty, seenIds.insert(id).inserted else { continue }
                    let title = JsonSafe.string(obj["title"]) ?? ""
                    let artistsJoined = JsonSafe.dictArray(obj["artists"])
                        .compactMap { JsonSafe.string($0["name"]) }
                        .joined(separator: ", ")
                    let artist = JsonSafe.string(obj["artist"])
                        ?? (!artistsJoined.isEmpty ? artistsJoined : nil)
                        ?? (JsonSafe.array(obj["artistNames"])?.compactMap { JsonSafe.string($0) }.joined(separator: ", "))
                        ?? JsonSafe.string(obj["artistName"])
                        ?? ""
                    let dur = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["duration"]) ?? JsonSafe.int(obj["duration_sec"]) ?? 0)
                    let candIsrc = JsonSafe.string(obj["isrc"])
                    let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artist, candDurSec: dur, candIsrc: candIsrc)
                    if sc >= 0.75 { rankedAll.append((id, sc, dur)) }
                }
                if rankedAll.contains(where: { $0.1 >= 0.90 }) { break }
            }

            let sorted = rankedAll.sorted { $0.1 > $1.1 }
            for (id, _, durSec) in sorted.prefix(2) {
                let trackUrlStr = "\(base)/track/\(id)"
                if let direct = await probeFlacHeader(
                    urlStr: trackUrlStr,
                    fallbackBits: 16,
                    fallbackRate: 44100,
                    durSec: durSec > 0 ? durSec : track.effectiveDurationSec,
                    sourceId: .MONOCHROME,
                    sourceLabel: "Monochrome FLAC"
                ) {
                    return direct
                }
                if let trackUrl = URL(string: trackUrlStr) {
                    var req = URLRequest(url: trackUrl)
                    req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    if let (data, resp) = try? await fastSession.data(for: req),
                       let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                       let root = JsonSafe.parseObject(data) {
                        let dataObj = JsonSafe.dict(root["data"]) ?? root
                        if let candUrl = JsonSafe.string(dataObj["url"])
                            ?? JsonSafe.string(dataObj["streamUrl"])
                            ?? JsonSafe.string(dataObj["downloadUrl"]),
                           candUrl.hasPrefix("http"),
                           let probed = await probeFlacHeader(
                               urlStr: candUrl,
                               fallbackBits: 16,
                               fallbackRate: 44100,
                               durSec: durSec > 0 ? durSec : track.effectiveDurationSec,
                               sourceId: .MONOCHROME,
                               sourceLabel: "Monochrome FLAC"
                           ) {
                            return probed
                        }
                    }
                }
            }
        }
        return nil
    }

    private func probeFlacHeader(
        urlStr: String,
        fallbackBits: Int,
        fallbackRate: Int,
        durSec: Int,
        sourceId: AudioSourceId,
        sourceLabel: String
    ) async -> ResolvedAudio? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        guard let (head, resp) = try? await fastSession.data(for: req),
              let httpResp = resp as? HTTPURLResponse,
              (200...299).contains(httpResp.statusCode) || httpResp.statusCode == 206 else {
            return nil
        }

        let finalUrl = httpResp.url?.absoluteString ?? urlStr
        let ctype = httpResp.value(forHTTPHeaderField: "Content-Type") ?? ""
        let bytes = Array(head)
        let hasMagic = bytes.count >= 4 && bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43 // "fLaC"
        guard hasMagic || ctype.localizedCaseInsensitiveContains("flac") else { return nil }

        let sizeBytes = parseTotalBytesFromHeaders(
            contentRange: httpResp.value(forHTTPHeaderField: "Content-Range"),
            contentLength: httpResp.value(forHTTPHeaderField: "Content-Length")
        )

        var sampleRate = min(max(fallbackRate, 8000), 384_000)
        var bitDepth = min(max(fallbackBits, 16), 32)
        var channels = 2
        if hasMagic && bytes.count >= 22 {
            let b18 = Int(bytes[18])
            let b19 = Int(bytes[19])
            let b20 = Int(bytes[20])
            let b21 = Int(bytes[21])
            let parsedSr = (b18 << 12) | (b19 << 4) | (b20 >> 4)
            let parsedCh = ((b20 >> 1) & 0x07) + 1
            let parsedBps = (((b20 & 0x01) << 4) | (b21 >> 4)) + 1
            if (8000...384_000).contains(parsedSr) { sampleRate = parsedSr }
            if (1...8).contains(parsedCh) { channels = parsedCh }
            if (8...32).contains(parsedBps) { bitDepth = parsedBps }
        }

        return ResolvedAudio(
            url: finalUrl,
            codec: "FLAC",
            lossless: true,
            bitDepth: bitDepth,
            sampleRate: sampleRate,
            sourceLabel: sourceLabel,
            sourceId: sourceId,
            durationMs: Int64(durSec) * 1000,
            isHls: false,
            sizeBytes: sizeBytes,
            channels: channels,
            streamHost: URL(string: finalUrl)?.host?.lowercased()
        )
    }

    private func tryNeteaseLosslessOrHq(_ track: TrackItem) async -> ResolvedAudio? {
        let queries = LosslessMatching.buildQueries(track)
        guard !queries.isEmpty else { return nil }

        var seenIds = Set<String>()
        var rankedAll: [(String, Double, Int)] = []

        // 1. Primary fast catalog search: music.163.com cloudsearch (~430ms)
        for q in queries.prefix(2) {
            let encQ = urlEnc(q)
            guard let url = URL(string: "https://music.163.com/api/cloudsearch/pc?s=\(encQ)&type=1&limit=10&offset=0") else { continue }
            var req = URLRequest(url: url)
            req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await fastSession.data(for: req),
                  let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let root = JsonSafe.parseObject(data) else { continue }

            let songs = JsonSafe.dictArray(JsonSafe.dict(root["result"])?["songs"])
            for obj in songs {
                let id = JsonSafe.string(obj["id"]) ?? ""
                guard !id.isEmpty, seenIds.insert(id).inserted else { continue }
                let title = JsonSafe.string(obj["name"]) ?? ""
                let artistList = JsonSafe.dictArray(obj["ar"] ?? obj["artists"])
                let artists = artistList.compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
                let durSec = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["dt"]) ?? JsonSafe.int(obj["duration"]) ?? 0)
                let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artists, candDurSec: durSec)
                if sc >= 0.75 { rankedAll.append((id, sc, durSec)) }
            }
            if rankedAll.contains(where: { $0.1 >= 0.88 }) { break }
        }

        // 2. Fallback catalog search via GDStudio
        if rankedAll.isEmpty {
            for q in queries.prefix(2) {
                let encQ = urlEnc(q)
                guard let url = URL(string: "https://music-api.gdstudio.xyz/api.php?types=search&source=netease&name=\(encQ)&count=8&pages=1") else { continue }
                var req = URLRequest(url: url)
                req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
                guard let (data, resp) = try? await fastSession.data(for: req),
                      let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                      let arr = JsonSafe.parseArray(data) else { continue }

                for obj in arr.compactMap({ JsonSafe.dict($0) }) {
                    let id = JsonSafe.string(obj["id"]) ?? ""
                    guard !id.isEmpty, seenIds.insert(id).inserted else { continue }
                    let title = JsonSafe.string(obj["name"]) ?? ""
                    let artists = (JsonSafe.array(obj["artist"])?.compactMap { JsonSafe.string($0) }.joined(separator: ", ")) ?? ""
                    let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artists, candDurSec: 0)
                    if sc >= 0.75 { rankedAll.append((id, sc, 0)) }
                }
                if rankedAll.contains(where: { $0.1 >= 0.88 }) { break }
            }
        }

        let topCandidates = rankedAll.sorted { $0.1 > $1.1 }.prefix(2)
        for (bestId, _, candDurSec) in topCandidates {
            let durSec = candDurSec > 0 ? candDurSec : track.effectiveDurationSec
            for br in [999, 320] {
                guard let url = URL(string: "https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id=\(bestId)&br=\(br)") else { continue }
                var req = URLRequest(url: url)
                req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
                guard let (data, resp) = try? await fastSession.data(for: req),
                      let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                      let obj = JsonSafe.parseObject(data),
                      var streamUrl = JsonSafe.string(obj["url"]) else { continue }
                if streamUrl.lowercased().hasPrefix("http://") {
                    streamUrl = "https://" + streamUrl.dropFirst(7)
                }
                guard streamUrl.hasPrefix("https://") else { continue }
                let size = JsonSafe.int64(obj["size"]) ?? 0
                let actualBr = JsonSafe.int(obj["br"]) ?? br
                if (1...600_000).contains(size) { continue }
                if durSec > 65 && size > 0 && actualBr > 0 {
                    let estSec = Double(size) * 8.0 / (Double(actualBr) * 1000.0)
                    if estSec < 48.0 { continue }
                }
                let isFlac = streamUrl.localizedCaseInsensitiveContains(".flac") || actualBr >= 740
                if isFlac {
                    if let probed = await probeFlacHeader(
                        urlStr: streamUrl,
                        fallbackBits: 16,
                        fallbackRate: 44100,
                        durSec: durSec,
                        sourceId: .NETEASE,
                        sourceLabel: "NetEase FLAC"
                    ) {
                        return probed
                    }
                    return ResolvedAudio(
                        url: streamUrl,
                        codec: "FLAC",
                        lossless: true,
                        bitDepth: 16,
                        sampleRate: 44100,
                        sourceLabel: "NetEase FLAC",
                        sourceId: .NETEASE,
                        durationMs: Int64(durSec) * 1000,
                        sizeBytes: size > 0 ? size : nil,
                        streamHost: URL(string: streamUrl)?.host?.lowercased()
                    )
                } else if await probeDirectAudioUrl(streamUrl) {
                    return ResolvedAudio(
                        url: streamUrl,
                        codec: "MP3",
                        lossless: false,
                        bitrateKbps: actualBr > 0 ? actualBr : 320,
                        sourceLabel: "NetEase HQ",
                        sourceId: .NETEASE,
                        durationMs: Int64(durSec) * 1000,
                        sizeBytes: size > 0 ? size : nil,
                        streamHost: URL(string: streamUrl)?.host?.lowercased()
                    )
                }
            }
        }
        return nil
    }

    private func tryQqMusic(_ track: TrackItem) async -> ResolvedAudio? {
        guard let q = LosslessMatching.buildQueries(track).first,
              let musicuUrl = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return nil }
        let guid = "7890123456"

        let searchPayload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": [
                    "grp": 1,
                    "num_per_page": 10,
                    "page_num": 1,
                    "query": q,
                    "search_type": 0
                ]
            ]
        ]
        guard let searchBody = try? JSONSerialization.data(withJSONObject: searchPayload) else { return nil }
        var searchReq = URLRequest(url: musicuUrl)
        searchReq.httpMethod = "POST"
        searchReq.httpBody = searchBody
        searchReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        searchReq.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        searchReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        searchReq.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")

        guard let (sData, sResp) = try? await fastSession.data(for: searchReq),
              let sCode = (sResp as? HTTPURLResponse)?.statusCode, (200...299).contains(sCode),
              let sRoot = JsonSafe.parseObject(sData) else { return nil }

        let songList = JsonSafe.dictArray(
            JsonSafe.dict(
                JsonSafe.dict(
                    JsonSafe.dict(
                        JsonSafe.dict(sRoot["req"])?["data"]
                    )?["body"]
                )?["song"]
            )?["list"]
        )

        var best: (String, String, Int, Double)? = nil
        for obj in songList {
            let mid = JsonSafe.string(obj["mid"]) ?? ""
            guard !mid.isEmpty else { continue }
            let mediaMid = JsonSafe.string(JsonSafe.dict(obj["file"])?["media_mid"]) ?? mid
            let baseTitle = JsonSafe.string(obj["title"]) ?? JsonSafe.string(obj["name"]) ?? ""
            let subTitle = JsonSafe.string(obj["subtitle"])
            let fullTitle = (subTitle?.isEmpty == false) ? "\(baseTitle) (\(subTitle!))" : baseTitle
            let singers = JsonSafe.dictArray(obj["singer"]).compactMap { JsonSafe.string($0["name"]) }.joined(separator: ", ")
            let durSec = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["interval"]) ?? 0)
            let sc = LosslessMatching.scoreMatch(target: track, candTitle: fullTitle, candArtist: singers, candDurSec: durSec)
            if sc >= 0.75 && (best == nil || sc > best!.3) {
                best = (mid, mediaMid, durSec, sc)
            }
        }
        guard let picked = best else { return nil }
        let (mid, mediaMid, durSec, _) = picked

        let tiers: [(String, String, Bool)] = [
            ("F000", ".flac", true),
            ("M800", ".mp3", false),
            ("C400", ".m4a", false)
        ]
        let filenames = tiers.map { "\($0.0)\(mediaMid)\($0.1)" }
        let vkeyPayload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0],
            "req_0": [
                "module": "music.vkey.GetVkey",
                "method": "UrlGetVkey",
                "param": [
                    "uin": "0",
                    "guid": guid,
                    "songmid": Array(repeating: mid, count: filenames.count),
                    "filename": filenames,
                    "songtype": Array(repeating: 0, count: filenames.count),
                    "ctx": 0,
                    "loginflag": 1,
                    "platform": "20"
                ]
            ]
        ]
        guard let vkeyBody = try? JSONSerialization.data(withJSONObject: vkeyPayload) else { return nil }
        var vkeyReq = URLRequest(url: musicuUrl)
        vkeyReq.httpMethod = "POST"
        vkeyReq.httpBody = vkeyBody
        vkeyReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        vkeyReq.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        vkeyReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        vkeyReq.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")

        guard let (vDataBytes, vResp) = try? await fastSession.data(for: vkeyReq),
              let vCode = (vResp as? HTTPURLResponse)?.statusCode, (200...299).contains(vCode),
              let vRoot = JsonSafe.parseObject(vDataBytes),
              let vData = JsonSafe.dict(JsonSafe.dict(vRoot["req_0"])?["data"]) else { return nil }

        let midUrlInfo = JsonSafe.dictArray(vData["midurlinfo"])
        let rawSip = JsonSafe.array(vData["sip"])?.first.flatMap { JsonSafe.string($0) }?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let sipHttps = rawSip.map { $0.lowercased().hasPrefix("http://") ? "https://" + $0.dropFirst(7) : $0 }
        let hostBase = (sipHttps?.hasPrefix("https://") == true) ? sipHttps! : "https://isure.stream.qqmusic.qq.com"

        for i in 0..<min(midUrlInfo.count, tiers.count) {
            let purl = JsonSafe.string(midUrlInfo[i]["purl"]) ?? ""
            guard !purl.isEmpty else { continue }
            let lowPurl = purl.lowercased()
            if lowPurl.contains(".mflac") || lowPurl.contains(".mgg") || lowPurl.contains(".mmp4") || lowPurl.contains(".mnac") {
                continue
            }
            let (_, ext, isFlacTier) = tiers[i]
            let fullUrl: String
            if lowPurl.hasPrefix("http://") {
                fullUrl = "https://" + purl.dropFirst(7)
            } else if lowPurl.hasPrefix("https://") {
                fullUrl = purl
            } else {
                fullUrl = "\(hostBase)/\(purl.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
            }
            let effDur = durSec > 0 ? durSec : track.effectiveDurationSec
            if isFlacTier {
                if let probed = await probeFlacHeader(
                    urlStr: fullUrl,
                    fallbackBits: 16,
                    fallbackRate: 44100,
                    durSec: effDur,
                    sourceId: .QQ_MUSIC,
                    sourceLabel: "QQ Music FLAC"
                ) {
                    return probed
                }
            } else if await probeDirectAudioUrl(fullUrl) {
                return ResolvedAudio(
                    url: fullUrl,
                    codec: ext == ".m4a" ? "AAC" : "MP3",
                    lossless: false,
                    bitrateKbps: ext == ".mp3" ? 320 : 192,
                    sourceLabel: "QQ Music HQ",
                    sourceId: .QQ_MUSIC,
                    durationMs: Int64(effDur) * 1000,
                    streamHost: URL(string: fullUrl)?.host?.lowercased()
                )
            }
        }
        return nil
    }

    private func tryJioSaavnHq(_ track: TrackItem) async -> ResolvedAudio? {
        let queries = LosslessMatching.buildQueries(track)
        guard !queries.isEmpty else { return nil }

        // 1. Direct JioSaavn API + DES-ECB decrypt
        for q in queries.prefix(2) {
            let encQ = urlEnc(q)
            guard let directUrl = URL(string: "https://www.jiosaavn.com/api.php?__call=search.getResults&_format=json&_marker=0&api_version=4&ctx=web6dot0&p=1&n=10&q=\(encQ)") else { continue }
            var req = URLRequest(url: directUrl)
            req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await fastSession.data(for: req),
                  let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let root = JsonSafe.parseObject(data) else { continue }

            let items = JsonSafe.dictArray(root["results"])
            var best: (String, Bool, Int, Double)? = nil
            for obj in items {
                let title = JsonSafe.string(obj["title"]) ?? JsonSafe.string(obj["song"]) ?? ""
                let more = JsonSafe.dict(obj["more_info"])
                let encUrl = JsonSafe.string(more?["encrypted_media_url"]) ?? JsonSafe.string(obj["encrypted_media_url"]) ?? ""
                guard !title.isEmpty, !encUrl.isEmpty else { continue }
                let primaryList = JsonSafe.dictArray(JsonSafe.dict(more?["artistMap"])?["primary_artists"])
                    .compactMap { JsonSafe.string($0["name"]) }
                    .joined(separator: ", ")
                let artist = !primaryList.isEmpty ? primaryList : (JsonSafe.string(obj["primary_artists"]) ?? "")
                let durSec = LosslessMatching.normalizeDurationSec(
                    JsonSafe.int(more?["duration"]) ?? JsonSafe.int(obj["duration"]) ?? 0
                )
                let is320 = (JsonSafe.string(more?["320kbps"])?.lowercased() == "true")
                    || (JsonSafe.bool(more?["320kbps"]) == true)
                    || (JsonSafe.string(obj["320kbps"])?.lowercased() == "true")
                let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artist, candDurSec: durSec)
                if sc >= 0.75 && (best == nil || sc > best!.3) {
                    best = (encUrl, is320, durSec, sc)
                }
            }
            if let hit = best, let decrypted = LosslessMatching.saavnDecryptUrl(hit.0) {
                var urlsToTry: [String] = []
                if hit.1 {
                    let u320 = decrypted
                        .replacingOccurrences(of: "_96.mp4", with: "_320.mp4", options: .caseInsensitive)
                        .replacingOccurrences(of: "_160.mp4", with: "_320.mp4", options: .caseInsensitive)
                        .replacingOccurrences(of: "_96.m4a", with: "_320.m4a", options: .caseInsensitive)
                        .replacingOccurrences(of: "_160.m4a", with: "_320.m4a", options: .caseInsensitive)
                    urlsToTry.append(u320)
                }
                let u160 = decrypted
                    .replacingOccurrences(of: "_96.mp4", with: "_160.mp4", options: .caseInsensitive)
                    .replacingOccurrences(of: "_96.m4a", with: "_160.m4a", options: .caseInsensitive)
                if !urlsToTry.contains(u160) { urlsToTry.append(u160) }
                if !urlsToTry.contains(decrypted) { urlsToTry.append(decrypted) }

                for candUrl in urlsToTry {
                    if await probeDirectAudioUrl(candUrl) {
                        let kbps = candUrl.contains("_320.") ? 320 : (candUrl.contains("_160.") ? 160 : 128)
                        return ResolvedAudio(
                            url: candUrl,
                            codec: "AAC",
                            lossless: false,
                            bitrateKbps: kbps,
                            sourceLabel: "JioSaavn Direct HQ",
                            sourceId: .JIOSAAVN,
                            durationMs: Int64(hit.2 > 0 ? hit.2 : track.effectiveDurationSec) * 1000,
                            streamHost: URL(string: candUrl)?.host?.lowercased()
                        )
                    }
                }
            }
        }

        // 2. Fallback via GDStudio mirror
        let encQ = urlEnc(queries[0])
        guard let searchUrl = URL(string: "https://music-api.gdstudio.xyz/api.php?types=search&source=jiosaavn&name=\(encQ)&count=5&pages=1") else { return nil }
        var searchReq = URLRequest(url: searchUrl)
        searchReq.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await fastSession.data(for: searchReq),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
              let arr = JsonSafe.parseArray(data) else { return nil }

        let best = arr.compactMap({ JsonSafe.dict($0) }).compactMap { obj -> (String, Double)? in
            let id = JsonSafe.string(obj["id"]) ?? ""
            guard !id.isEmpty else { return nil }
            let title = JsonSafe.string(obj["name"]) ?? ""
            let artists = (JsonSafe.array(obj["artist"])?.compactMap { JsonSafe.string($0) }.joined(separator: ", ")) ?? ""
            let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artists, candDurSec: 0)
            return sc >= 0.75 ? (id, sc) : nil
        }.max { $0.1 < $1.1 }

        guard let bestId = best?.0,
              let urlReqUrl = URL(string: "https://music-api.gdstudio.xyz/api.php?types=url&source=jiosaavn&id=\(bestId)&br=320") else { return nil }
        var urlReq = URLRequest(url: urlReqUrl)
        urlReq.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        guard let (uData, uResp) = try? await fastSession.data(for: urlReq),
              let uCode = (uResp as? HTTPURLResponse)?.statusCode, (200...299).contains(uCode),
              let obj = JsonSafe.parseObject(uData),
              let streamUrl = JsonSafe.string(obj["url"]),
              streamUrl.hasPrefix("http") else { return nil }
        let size = JsonSafe.int64(obj["size"]) ?? 0
        if (1...600_000).contains(size) { return nil }

        return ResolvedAudio(
            url: streamUrl,
            codec: "AAC",
            lossless: false,
            bitrateKbps: 320,
            sourceLabel: "JioSaavn HQ",
            sourceId: .JIOSAAVN,
            durationMs: Int64(track.effectiveDurationSec) * 1000,
            sizeBytes: size > 0 ? size : nil,
            streamHost: URL(string: streamUrl)?.host?.lowercased()
        )
    }

    private func probeDirectAudioUrl(_ urlStr: String) async -> Bool {
        guard let url = URL(string: urlStr) else { return false }
        var req = URLRequest(url: url)
        req.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await fastSession.data(for: req),
              let httpResp = resp as? HTTPURLResponse,
              (200...299).contains(httpResp.statusCode) || httpResp.statusCode == 206 else {
            return false
        }
        let ctype = (httpResp.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if ctype.contains("text/html") || ctype.contains("json") { return false }
        let bytes = Array(data)
        return !bytes.isEmpty && !(bytes.count >= 5 && bytes[0] == 0x3C)
    }

    // MARK: - Helpers

    private func parseTotalBytesFromHeaders(contentRange: String?, contentLength: String?) -> Int64? {
        if let cr = contentRange, !cr.isEmpty, let slash = cr.lastIndex(of: "/") {
            let tail = cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let total = Int64(tail), total > 0 { return total }
        }
        if let cl = contentLength?.trimmingCharacters(in: .whitespacesAndNewlines),
           let total = Int64(cl), total > 0 {
            return total
        }
        return nil
    }

    private func urlEnc(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func elapsedMsSince(_ t0: Date) -> Int64 {
        Int64(Date().timeIntervalSince(t0) * 1000.0)
    }

    private func awaitWithTimeout<T>(seconds: TimeInterval, task: Task<T, Never>) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

enum LosslessMatching {
    static func buildQueries(_ track: TrackItem) -> [String] {
        let bare = stripFeaturing(cleanTitle(track.title))
        guard !bare.isEmpty else { return [] }
        let mainArtist = firstArtist(track.artist)
        let featArtist = extractFeaturedArtist(track.title)
        var out: [String] = []
        if !mainArtist.isEmpty {
            let primary = "\(bare) \(mainArtist)"
            out.append(primary)
            let foldedTitle = norm(bare)
            let foldedArtist = norm(mainArtist)
            if !foldedTitle.isEmpty && !foldedArtist.isEmpty {
                let foldedQuery = "\(foldedTitle) \(foldedArtist)"
                if foldedQuery.compare(primary, options: .caseInsensitive) != .orderedSame && !out.contains(foldedQuery) {
                    out.append(foldedQuery)
                }
            }
        }
        if !featArtist.isEmpty && featArtist.compare(mainArtist, options: .caseInsensitive) != .orderedSame {
            let q2 = "\(bare) \(featArtist)"
            if !out.contains(q2) { out.append(q2) }
        }
        if !out.contains(bare) { out.append(bare) }
        return out
    }

    static func saavnDecryptUrl(_ encryptedBase64: String) -> String? {
        let trimmed = encryptedBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let cipherData = Data(base64Encoded: trimmed, options: [.ignoreUnknownCharacters]),
              !cipherData.isEmpty,
              let keyData = "38346591".data(using: .ascii),
              keyData.count == kCCKeySizeDES else { return nil }
        var outLength = 0
        var outData = Data(count: cipherData.count + kCCBlockSizeDES)
        let status: CCCryptorStatus = outData.withUnsafeMutableBytes { outBytes in
            cipherData.withUnsafeBytes { inBytes in
                keyData.withUnsafeBytes { keyBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, kCCKeySizeDES,
                        nil,
                        inBytes.baseAddress, cipherData.count,
                        outBytes.baseAddress, outBytes.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outLength > 0 else { return nil }
        outData.count = outLength
        guard let plain = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        if plain.lowercased().hasPrefix("http://") {
            return "https://" + plain.dropFirst(7)
        }
        return plain.lowercased().hasPrefix("https://") ? plain : nil
    }

    static func scoreMatch(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int,
        candIsrc: String? = nil
    ) -> Double {
        if let tIsrc = target.isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !tIsrc.isEmpty,
           let cIsrc = candIsrc?.trimmingCharacters(in: .whitespacesAndNewlines), !cIsrc.isEmpty {
            return tIsrc.compare(cIsrc, options: .caseInsensitive) == .orderedSame ? 1.0 : 0.0
        }

        let targetDur = target.effectiveDurationSec
        let normCandDur = normalizeDurationSec(candDurSec)
        let durationDiff: Int? = (targetDur > 0 && normCandDur > 0) ? abs(targetDur - normCandDur) : nil
        if let durationDiff, durationDiff > 10 {
            return 0.0
        }

        let primaryArtist = norm(firstArtist(target.artist))
        let tTarget = recordingTitle(target.title, primaryArtist: primaryArtist)
        let tCand = recordingTitle(candTitle, primaryArtist: primaryArtist)
        guard !tTarget.isEmpty, !tCand.isEmpty else { return 0.0 }
        let exactTitle = tTarget == tCand
        let subtitleTitleMatch: Bool = {
            if exactTitle { return true }
            guard !hasVersionConflict(target.title, candTitle) else { return false }
            let shorter = tTarget.count <= tCand.count ? tTarget : tCand
            let longer = tTarget.count <= tCand.count ? tCand : tTarget
            guard shorter.count >= 6 || shorter.split(separator: " ").count >= 2 else { return false }
            return longer.hasPrefix(shorter + " ")
        }()
        guard subtitleTitleMatch else { return 0.0 }

        guard !primaryArtist.isEmpty else { return 0.0 }
        let primaryCompact = primaryArtist.replacingOccurrences(of: " ", with: "")
        let candCredits = splitArtists(candArtist).map { norm(stripTopicSuffix($0)) }.filter { !$0.isEmpty }
        let artistMatches = candCredits.contains { credit in
            if credit == primaryArtist { return true }
            let creditCompact = credit.replacingOccurrences(of: " ", with: "")
            return primaryCompact.count >= 4 && creditCompact == primaryCompact
        }
        guard artistMatches else { return 0.0 }

        guard let durationDiff else { return exactTitle ? 0.80 : 0.76 }
        if exactTitle {
            return durationDiff <= 3 ? 0.97 : 0.90
        }
        return durationDiff <= 3 ? 0.92 : 0.85
    }

    private static func hasVersionConflict(_ lhs: String, _ rhs: String) -> Bool {
        let markers = ["remix", "live", "acoustic", "instrumental", "karaoke", "cover",
                       "beat", "piano", "lofi", "lo fi", "slowed", "speed up", "sped up",
                       "mashup", "parody", "nightcore", "8d", "reaction", "concert"]
        let a = " " + norm(lhs) + " "
        let b = " " + norm(rhs) + " "
        for marker in markers {
            let needle = " " + marker + " "
            if a.contains(needle) != b.contains(needle) { return true }
        }
        return false
    }

    /// Safe Tier-2 matcher exclusively for YouTube Music fallback when strict audio-to-audio matching fails.
    /// Handles official MVs with intro/outro duration differences, label channels, and artist aliases
    /// while rejecting wrong-artist matches on short/common titles and version conflicts.
    static func scoreYouTubeFallback(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int
    ) -> Double {
        guard !hasVersionConflict(target.title, candTitle) else { return 0.0 }
        let targetDur = target.effectiveDurationSec
        let normCandDur = normalizeDurationSec(candDurSec)
        let durationDiff: Int? = (targetDur > 0 && normCandDur > 0) ? abs(targetDur - normCandDur) : nil
        if let durationDiff, durationDiff > 45 { return 0.0 }

        var targetArtists = splitArtists(target.artist).map { norm(stripTopicSuffix($0)) }.filter { !$0.isEmpty }
        let featArtist = norm(extractFeaturedArtist(target.title))
        if !featArtist.isEmpty && !targetArtists.contains(featArtist) {
            targetArtists.append(featArtist)
        }
        let primaryArtist = targetArtists.first ?? ""
        let candPrimaryArtist = norm(stripTopicSuffix(firstArtist(candArtist)))

        let cleanedTarget = stripFeaturing(cleanTitle(target.title))
        let tTarget = recordingTitle(target.title, primaryArtist: primaryArtist)
        guard !tTarget.isEmpty else { return 0.0 }
        let tCore: String = {
            var base = cleanedTarget
            if let dash = base.range(of: " - ") {
                base = String(base[..<dash.lowerBound])
            }
            if let paren = base.range(of: " (") {
                base = String(base[..<paren.lowerBound])
            }
            let core = norm(base)
            return core.isEmpty ? tTarget : core
        }()

        let cleanedCand = stripFeaturing(cleanTitle(candTitle))
        let tCand1 = recordingTitle(candTitle, primaryArtist: primaryArtist)
        let tCand2 = candPrimaryArtist.isEmpty ? tCand1 : recordingTitle(candTitle, primaryArtist: candPrimaryArtist)
        let tCandFull = norm(cleanedCand)
        let paddedCand = " \(tCandFull) "
        let candSegments = cleanedCand
            .replacingOccurrences(of: " | ", with: " - ")
            .replacingOccurrences(of: " — ", with: " - ")
            .replacingOccurrences(of: " – ", with: " - ")
            .components(separatedBy: " - ")
            .map { norm($0) }
            .filter { !$0.isEmpty }

        let exactTitle: Bool = (tCand1 == tTarget) || (tCand2 == tTarget) || (tCandFull == tTarget) || candSegments.contains(tTarget)
        let targetWordCount = tTarget.split(separator: " ").count
        let coreWordCount = tCore.split(separator: " ").count
        let targetLongEnough = tTarget.count >= 6 || targetWordCount >= 2
        let coreLongEnough = tCore.count >= 5 || coreWordCount >= 2
        let containedFull: Bool = !exactTitle && targetLongEnough && paddedCand.contains(" \(tTarget) ")
        let hasCoreSegment: Bool = candSegments.contains(tCore)
        let hasCoreInTitle: Bool = paddedCand.contains(" \(tCore) ")
        let containedCore: Bool = !exactTitle && !containedFull && coreLongEnough && (hasCoreSegment || hasCoreInTitle)

        let targetTokens: [String] = tTarget.split(separator: " ").map(String.init).filter { $0.count >= 2 || targetWordCount <= 3 }
        let candHaystack = " \(tCandFull) \(norm(candArtist)) "
        let tokenCov: Double = {
            guard !targetTokens.isEmpty else { return 0.0 }
            let hits = targetTokens.filter { candHaystack.contains(" \($0) ") }.count
            return Double(hits) / Double(targetTokens.count)
        }()
        let coreTokensOk: Bool = tCore.split(separator: " ").allSatisfy { paddedCand.contains(" \($0) ") }

        let coreMatchStrong: Bool = tokenCov >= 0.65 || tTarget.contains("remix") || (tCandFull == tCore) || hasCoreSegment
        let tokenMatchStrong: Bool = targetTokens.count >= 3 && tokenCov >= 0.75 && coreTokensOk
        let titleOk: Bool = exactTitle || containedFull || (containedCore && coreMatchStrong) || tokenMatchStrong
        guard titleOk else { return 0.0 }

        let credits = splitArtists(candArtist).map { norm(stripTopicSuffix($0)) }
        let artistMatches = targetArtists.contains { ta in
            let compact = ta.replacingOccurrences(of: " ", with: "")
            if credits.contains(where: { $0 == ta || (compact.count >= 4 && $0.replacingOccurrences(of: " ", with: "") == compact) }) {
                return true
            }
            return paddedCand.contains(" \(ta) ")
        }

        let penalty = Double(durationDiff ?? 10) * 0.003
        if artistMatches {
            let base = exactTitle ? 0.74 : (containedFull ? 0.70 : 0.64)
            return max(0.50, base - penalty)
        }

        // Alias artist or label/DJ channel: require distinctive title (>= 3 words or >= 12 chars)
        // and tighter duration window (<= 30s) so short titles like "Tìm Em" never match another artist.
        let distinctive = tTarget.split(separator: " ").count >= 3 || tTarget.count >= 12
        guard distinctive else { return 0.0 }
        if let durationDiff, durationDiff > 30 { return 0.0 }
        if exactTitle || containedFull || (tokenCov >= 0.85 && coreTokensOk) {
            let base = exactTitle ? 0.62 : (containedFull ? 0.58 : 0.54)
            return max(0.45, base - penalty)
        }
        return 0.0
    }

    /// Tier-3 rescue ONLY when Tier 1 & Tier 2 find nothing: handles shortened/edited Spotify cuts
    /// whose full original release on YouTube Music is longer (e.g. 2:25 cut vs 4:05 full song)
    /// or titled with an official acronym (e.g. "OBGTLH" for "Ông Bà Già Tao Lo Hết").
    static func scoreYouTubeFullVersionFallback(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int
    ) -> Double {
        guard !hasVersionConflict(target.title, candTitle) else { return 0.0 }
        let normCandDur = normalizeDurationSec(candDurSec)
        // Must be a normal single-track duration (45s..7m), never a 10-min/1-hour mix.
        if normCandDur > 0 && (normCandDur < 45 || normCandDur > 420) { return 0.0 }

        var targetArtists = splitArtists(target.artist).map { norm(stripTopicSuffix($0)) }.filter { !$0.isEmpty }
        let featArtist = norm(extractFeaturedArtist(target.title))
        if !featArtist.isEmpty && !targetArtists.contains(featArtist) {
            targetArtists.append(featArtist)
        }
        let primaryArtist = targetArtists.first ?? ""
        let tTarget = recordingTitle(target.title, primaryArtist: primaryArtist)
        guard !tTarget.isEmpty else { return 0.0 }

        let cleanedCand = stripFeaturing(cleanTitle(candTitle))
        let tCandFull = norm(cleanedCand)
        let paddedCand = " \(tCandFull) "
        let credits = splitArtists(candArtist).map { norm(stripTopicSuffix($0)) }
        let artistMatches = targetArtists.contains { ta in
            let compact = ta.replacingOccurrences(of: " ", with: "")
            if credits.contains(where: { $0 == ta || (compact.count >= 4 && $0.replacingOccurrences(of: " ", with: "") == compact) }) {
                return true
            }
            return paddedCand.contains(" \(ta) ")
        }

        // Acronym match + artist match (e.g. "OBGTLH" for "ong ba gia tao lo het" by Donald Gold)
        let words = tTarget.split(separator: " ")
        if words.count >= 4 && artistMatches {
            let initials = words.compactMap { $0.first }.map(String.init).joined()
            let candCompact = tCandFull.replacingOccurrences(of: " ", with: "")
            if initials.count >= 4 && candCompact == initials {
                return 0.48
            }
        }

        // Distinctive full title contained cleanly in candidate title
        let distinctive = words.count >= 3 || tTarget.count >= 12
        let exactOrContained = (tCandFull == tTarget) || paddedCand.contains(" \(tTarget) ")
        if distinctive && exactOrContained {
            return artistMatches ? 0.46 : 0.42
        }

        // Core-title rescue for specific remixes/editions absent on YTM (e.g. "Lái Máy Bay - DJ AM x Phạm Tài Remix"
        // falling back to another "Lái Máy Bay Remix" single track within 45s..7m, never a nonstop mix).
        let cleanedTarget = stripFeaturing(cleanTitle(target.title))
        var coreBase = cleanedTarget
        if let dash = coreBase.range(of: " - ") { coreBase = String(coreBase[..<dash.lowerBound]) }
        if let paren = coreBase.range(of: " (") { coreBase = String(coreBase[..<paren.lowerBound]) }
        let tCore = norm(coreBase)
        let coreWords = tCore.split(separator: " ")
        let coreDistinctive = coreWords.count >= 3 || tCore.count >= 10
        if coreDistinctive && (tCandFull == tCore || paddedCand.contains(" \(tCore) ")) {
            let targetDur = target.effectiveDurationSec
            let diffPenalty = (targetDur > 0 && normCandDur > 0) ? min(0.08, Double(abs(targetDur - normCandDur)) * 0.0005) : 0.02
            return max(0.30, (artistMatches ? 0.40 : 0.36) - diffPenalty)
        }
        return 0.0
    }

    /// Tier 4 verified rescue (only used when Tiers 1-3 find zero candidates):
    /// Allows official/labeled edition or remix differences (e.g. Spotify "Uỳnh Uỵch" by "Jamie Choi, WDM"
    /// matching YTM "Uỳnh Uỵch (Tachi Remix)" by "Jamie Choi và WDM") and short 1-2 word titles,
    /// while strictly requiring a core-title match and blocking karaoke/cover/parody/nonstop mixes.
    static func scoreYouTubeEditionRescue(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int,
        isSong: Bool
    ) -> Double {
        let normCandDur = normalizeDurationSec(candDurSec)
        if normCandDur > 0 && (normCandDur < 45 || normCandDur > 420) { return 0.0 }

        let targetLower = norm(target.title)
        let candLower = norm(candTitle)
        let paddedCandRaw = " \(candLower) "
        let paddedTargetRaw = " \(targetLower) "
        let blockedTags = [
            "karaoke", "instrumental", "beat", "cover", "parody", "nightcore", "8d",
            "nonstop", "mashup", "megamix", "lien khuc", "tuyen tap", "1 hour", "1 gio",
            "reaction", "piano", "guitar", "violin", "sped up", "speed up", "slowed"
        ]
        for tag in blockedTags {
            if paddedCandRaw.contains(" \(tag) ") && !paddedTargetRaw.contains(" \(tag) ") {
                return 0.0
            }
        }

        let cleanedTarget = stripFeaturing(cleanTitle(target.title))
        var coreBase = cleanedTarget
        if let dash = coreBase.range(of: " - ") { coreBase = String(coreBase[..<dash.lowerBound]) }
        if let paren = coreBase.range(of: " (") { coreBase = String(coreBase[..<paren.lowerBound]) }
        let tCore = norm(coreBase)
        guard tCore.count >= 3 else { return 0.0 }

        let cleanedCand = stripFeaturing(cleanTitle(candTitle))
        let tCandFull = norm(cleanedCand)
        let paddedCand = " \(tCandFull) "
        guard tCandFull == tCore || paddedCand.contains(" \(tCore) ") else { return 0.0 }

        var targetArtists = splitArtists(target.artist).map { norm(stripTopicSuffix($0)) }.filter { !$0.isEmpty }
        let featArtist = norm(extractFeaturedArtist(target.title))
        if !featArtist.isEmpty && !targetArtists.contains(featArtist) {
            targetArtists.append(featArtist)
        }
        let credits = splitArtists(candArtist).map { norm(stripTopicSuffix($0)) }
        let artistMatches = targetArtists.contains { ta in
            let compact = ta.replacingOccurrences(of: " ", with: "")
            if credits.contains(where: { $0 == ta || (compact.count >= 4 && $0.replacingOccurrences(of: " ", with: "") == compact) }) {
                return true
            }
            return paddedCand.contains(" \(ta) ")
        }

        let coreWords = tCore.split(separator: " ")
        if !artistMatches && !(coreWords.count >= 2 && tCore.count >= 7) {
            return 0.0
        }

        let targetDur = target.effectiveDurationSec
        let diffPenalty = (targetDur > 0 && normCandDur > 0)
            ? min(0.08, Double(abs(targetDur - normCandDur)) * 0.0006)
            : 0.02
        let base = artistMatches ? (isSong ? 0.46 : 0.40) : (isSong ? 0.28 : 0.24)
        return max(0.18, base - diffPenalty)
    }

    static func recordingTitle(_ raw: String, primaryArtist: String) -> String {
        var cleaned = stripFeaturing(cleanTitle(raw))
        if !primaryArtist.isEmpty, let dash = cleaned.range(of: " - ") {
            let prefix = norm(String(cleaned[..<dash.lowerBound]))
            let suffix = norm(String(cleaned[dash.upperBound...]))
            if prefix == primaryArtist {
                cleaned = String(cleaned[dash.upperBound...])
            } else if suffix == primaryArtist {
                cleaned = String(cleaned[..<dash.lowerBound])
            }
        }
        return norm(cleaned)
    }

    private static func stripTopicSuffix(_ raw: String) -> String {
        replaceRegex(raw, pattern: #"\s+-\s+topic$"#, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func splitArtists(_ raw: String) -> [String] {
        let normalizedSeps = replaceRegex(raw, pattern: #"(?i)\s*(?:,|;|、|&|×|/|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing\b|\bvà\b)\s*"#, with: "\n")
        return normalizedSeps
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func normalizeDurationSec(_ raw: Int) -> Int {
        raw > 5400 ? (raw + 500) / 1000 : raw
    }

    static func cleanTitle(_ t: String) -> String {
        var s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutLeadingTag = replaceRegex(
            s,
            pattern: #"^(?:(?:Official\s+)?(?:MV|Music\s+Video|Lyric\s+Video)|Official\s+Audio)\b\s*(?:[-–—|:]\s*)?"#,
            with: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !withoutLeadingTag.isEmpty {
            s = withoutLeadingTag
        }
        if let pipe = s.range(of: " | ") {
            let head = String(s[..<pipe.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { s = head }
        }
        s = replaceRegex(s, pattern: #"\s*\((?:Official|Music|Audio|Video|Lyric|Visualizer|MV|Explicit|Clean|Single Version|Radio Edit|Remastered|Original Soundtrack|Soundtrack|From\s+["“'].*?["”']|Nhạc Phim|OST\b).*?\)"#, with: "")
        s = replaceRegex(s, pattern: #"\s*\([^)]*(?:\bOST\b|Original Soundtrack|Soundtrack|Nhạc Phim|Remastered)[^)]*\)"#, with: "")
        s = replaceRegex(s, pattern: #"\s*\[(?:Official|Audio|Video|Lyric|MV|Explicit|Clean|OST\b|Nhạc Phim).*?\]"#, with: "")
        s = replaceRegex(s, pattern: #"\s*\[[^\]]*(?:\bOST\b|Original Soundtrack|Soundtrack|Nhạc Phim)[^\]]*\]"#, with: "")
        s = replaceRegex(s, pattern: #"\s+[-–—]\s+(?:Original\s+(?:Motion\s+Picture\s+)?Soundtrack|Soundtrack|From\s+["“']|From\s+The\b|Theme\s+From\b|Nhạc\s+Phim\b|OST\b|Single\s+Version\b|Radio\s+Edit\b|Remastered\b).*$"#, with: "")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripFeaturing(_ t: String) -> String {
        var s = replaceRegex(t, pattern: #"\s*[\(\[](?:feat\.?|ft\.?|featuring|with|cùng với)\b.*?[\)\]]"#, with: "")
        s = replaceRegex(s, pattern: #"\s+(?:feat\.?|ft\.?)\s+.*$"#, with: "")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractFeaturedArtist(_ t: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"[\(\[](?:feat\.?|ft\.?|featuring|with|cùng với)\s+([^\]\)]+)[\)\]]"#, options: .caseInsensitive) else {
            return ""
        }
        let ns = t as NSString
        guard let m = regex.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else {
            return ""
        }
        let inside = ns.substring(with: m.range(at: 1))
        return firstArtist(inside)
    }

    static func firstArtist(_ a: String) -> String {
        for sep in [",", "&", "feat.", "ft.", " và "] {
            if let r = a.range(of: sep, options: .caseInsensitive) {
                return String(a[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return a.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func norm(_ s: String) -> String {
        let folded = s
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "D")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        let cleaned = replaceRegex(folded, pattern: #"[^\p{L}\p{N}\s]"#, with: " ")
        return replaceRegex(cleaned, pattern: #"\s+"#, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceRegex(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return text
        }
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }
}

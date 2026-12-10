import Foundation

final class LosslessResolver {
    private let ytm: YtmEngine
    private let downloads: DownloadManager
    private let fastSession: URLSession

    init(ytm: YtmEngine, downloads: DownloadManager) {
        self.ytm = ytm
        self.downloads = downloads
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 4.5
        cfg.timeoutIntervalForResource = 6.0
        self.fastSession = URLSession(configuration: cfg)
    }

    func resolve(track: TrackItem, settings: AppSettings, preferredSource: AudioSourceId = .AUTO) async throws -> ResolveResult {
        let t0 = Date()

        // 1. Offline local file check (0ms)
        if preferredSource == .OFFLINE || preferredSource == .AUTO {
            if let fileUrl = downloads.localFile(trackId: track.id) {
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

        // 2. Explicit pinned source
        if preferredSource != .AUTO {
            let pair = await probeSingleSource(track: track, sourceId: preferredSource)
            guard let audio = pair.0 else {
                throw NSError(domain: "LosslessResolver", code: -2, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy luồng từ \(preferredSource.label): \(pair.1.outcome)"])
            }
            return ResolveResult(selected: audio, candidates: [audio], trace: [pair.1], totalMs: elapsedMsSince(t0))
        }

        if settings.qualityMode == .YTM_ONLY {
            let ytPair = await probeSingleSource(track: track, sourceId: .YOUTUBE)
            guard let yt = ytPair.0 else {
                throw NSError(domain: "LosslessResolver", code: -3, userInfo: [NSLocalizedDescriptionKey: ytPair.1.outcome])
            }
            return ResolveResult(selected: yt, candidates: [yt], trace: [ytPair.1], totalMs: elapsedMsSince(t0))
        }

        // 3. Parallel tiered race matching Android/PC
        let qobuzTask = settings.sourceQobuzHiRes ? Task { await self.probeSingleSource(track: track, sourceId: .QOBUZ_HIRES) } : nil
        let monoTask = settings.sourceMonochrome ? Task { await self.probeSingleSource(track: track, sourceId: .MONOCHROME) } : nil
        let neteaseTask = settings.sourceNetease ? Task { await self.probeSingleSource(track: track, sourceId: .NETEASE) } : nil
        let saavnTask = settings.sourceJiosaavn ? Task { await self.probeSingleSource(track: track, sourceId: .JIOSAAVN) } : nil
        let ytmTask = Task { await self.probeSingleSource(track: track, sourceId: .YOUTUBE) }

        var collected: [ResolvedAudio] = []
        var trace: [ResolveTraceEntry] = []

        func record(_ pair: (ResolvedAudio?, ResolveTraceEntry)?) {
            guard let pair = pair else { return }
            trace.append(pair.1)
            if let audio = pair.0 { collected.append(audio) }
        }

        if let qTask = qobuzTask {
            let qRes = await awaitWithTimeout(seconds: 4.5, task: qTask)
                ?? (nil, ResolveTraceEntry(sourceId: .QOBUZ_HIRES, sourceName: "Qobuz Hi-Res", elapsedMs: 4500, matched: false, outcome: "Quá thời gian chờ"))
            record(qRes)
            if let qAudio = qRes.0, qAudio.lossless {
                [monoTask, neteaseTask, saavnTask, ytmTask].compactMap { $0 }.forEach { $0.cancel() }
                return ResolveResult(selected: qAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
            }
        }

        if let mTask = monoTask {
            let mRes = await awaitWithTimeout(seconds: 4.0, task: mTask)
                ?? (nil, ResolveTraceEntry(sourceId: .MONOCHROME, sourceName: "Monochrome", elapsedMs: 4000, matched: false, outcome: "Quá thời gian chờ"))
            record(mRes)
            if let mAudio = mRes.0, mAudio.lossless {
                [neteaseTask, saavnTask, ytmTask].compactMap { $0 }.forEach { $0.cancel() }
                return ResolveResult(selected: mAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
            }
        }

        var neteasePair: (ResolvedAudio?, ResolveTraceEntry)? = nil
        if let nTask = neteaseTask {
            let nRes = await awaitWithTimeout(seconds: 3.5, task: nTask)
                ?? (nil, ResolveTraceEntry(sourceId: .NETEASE, sourceName: "NetEase", elapsedMs: 3500, matched: false, outcome: "Quá thời gian chờ"))
            neteasePair = nRes
            record(nRes)
            if let nAudio = nRes.0, nAudio.lossless {
                [saavnTask, ytmTask].compactMap { $0 }.forEach { $0.cancel() }
                return ResolveResult(selected: nAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
            }
        }

        if let nAudio = neteasePair?.0 {
            saavnTask?.cancel()
            ytmTask.cancel()
            return ResolveResult(selected: nAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
        }

        if let sTask = saavnTask {
            let sRes = await awaitWithTimeout(seconds: 3.5, task: sTask)
                ?? (nil, ResolveTraceEntry(sourceId: .JIOSAAVN, sourceName: "JioSaavn", elapsedMs: 3500, matched: false, outcome: "Quá thời gian chờ"))
            record(sRes)
            if let sAudio = sRes.0 {
                ytmTask.cancel()
                return ResolveResult(selected: sAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
            }
        }

        let ytRes = await ytmTask.value
        record(ytRes)
        guard let ytAudio = ytRes.0 else {
            throw NSError(domain: "LosslessResolver", code: -4, userInfo: [NSLocalizedDescriptionKey: ytRes.1.outcome])
        }
        return ResolveResult(selected: ytAudio, candidates: collected, trace: trace, totalMs: elapsedMsSince(t0))
    }

    func probeAllSources(track: TrackItem, settings: AppSettings) async -> ResolveResult {
        let t0 = Date()
        let sources: [AudioSourceId] = [.QOBUZ_HIRES, .MONOCHROME, .NETEASE, .JIOSAAVN, .YOUTUBE]

        let pairs = await withTaskGroup(of: (Int, (ResolvedAudio?, ResolveTraceEntry)).self) { group in
            for (idx, sid) in sources.enumerated() {
                group.addTask {
                    let enabled: Bool
                    switch sid {
                    case .QOBUZ_HIRES: enabled = settings.sourceQobuzHiRes
                    case .MONOCHROME: enabled = settings.sourceMonochrome
                    case .NETEASE: enabled = settings.sourceNetease
                    case .JIOSAAVN: enabled = settings.sourceJiosaavn
                    default: enabled = true
                    }
                    guard enabled else {
                        return (idx, (nil, ResolveTraceEntry(sourceId: sid, sourceName: sid.label, elapsedMs: 0, matched: false, outcome: "Đã tắt trong Cài đặt")))
                    }
                    let task = Task { await self.probeSingleSource(track: track, sourceId: sid) }
                    let res = await self.awaitWithTimeout(seconds: 5.5, task: task)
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
        let selected = candidates.first(where: { $0.lossless })
            ?? candidates.first
            ?? ResolvedAudio(sourceLabel: "Không tìm thấy", sourceId: .YOUTUBE)
        return ResolveResult(selected: selected, candidates: candidates, trace: trace, totalMs: elapsedMsSince(t0))
    }

    private func probeSingleSource(track: TrackItem, sourceId: AudioSourceId) async -> (ResolvedAudio?, ResolveTraceEntry) {
        let t0 = Date()
        var resolved: ResolvedAudio? = nil
        var errorMessage: String? = nil

        do {
            switch sourceId {
            case .QOBUZ_HIRES:
                resolved = await tryQobuzHiRes(track)
            case .MONOCHROME:
                resolved = await tryMonochromeFlac(track)
            case .NETEASE:
                resolved = await tryNeteaseLosslessOrHq(track)
            case .JIOSAAVN:
                resolved = await tryJioSaavnHq(track)
            case .YOUTUBE:
                let vid = try await resolveYtmVideoId(track)
                resolved = try await ytm.resolveAudioStream(videoId: vid)
            case .OFFLINE:
                if let file = downloads.localFile(trackId: track.id) {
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
        if !track.isSpotify && !track.id.isEmpty && !track.id.hasPrefix("sp:") {
            return track.id
        }
        let query = LosslessMatching.buildQueries(track).first ?? track.title
        let res = try await ytm.search(query)
        let best = res.tracks.max { a, b in
            LosslessMatching.scoreMatch(target: track, candTitle: a.title, candArtist: a.artist, candDurSec: a.effectiveDurationSec)
                < LosslessMatching.scoreMatch(target: track, candTitle: b.title, candArtist: b.artist, candDurSec: b.effectiveDurationSec)
        } ?? res.tracks.first
        guard let found = best else {
            throw NSError(domain: "LosslessResolver", code: -5, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy trên YouTube Music: '\(track.title)'"])
        }
        return found.id
    }

    // MARK: - Providers

    private func tryQobuzHiRes(_ track: TrackItem) async -> ResolvedAudio? {
        let queries = LosslessMatching.buildQueries(track)
        guard !queries.isEmpty else { return nil }

        var seenIds = Set<String>()
        var rankedAll: [(String, Double, Int, Int, Int)] = []

        for q in queries.prefix(2) {
            let encQ = urlEnc(q)
            guard let url = URL(string: "https://arcod.xyz/api/search?q=\(encQ)&limit=10") else { continue }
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
                guard let id = JsonSafe.string(obj["id"]), seenIds.insert(id).inserted else { continue }
                let baseTitle = JsonSafe.string(obj["title"]) ?? ""
                let version = JsonSafe.string(obj["version"])
                let fullTitle = (version?.isEmpty == false) ? "\(baseTitle) (\(version!))" : baseTitle
                let artist = JsonSafe.string(JsonSafe.dict(obj["performer"])?["name"])
                    ?? JsonSafe.string(obj["artist"])
                    ?? JsonSafe.string(JsonSafe.dict(obj["composer"])?["name"])
                    ?? ""
                let dur = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["duration"]) ?? 0)
                let candIsrc = JsonSafe.string(obj["isrc"])
                let sc = LosslessMatching.scoreMatch(target: track, candTitle: fullTitle, candArtist: artist, candDurSec: dur, candIsrc: candIsrc)
                if sc >= 0.56 {
                    let catBits = JsonSafe.int(obj["maximum_bit_depth"]) ?? 16
                    let catRateKhz = JsonSafe.double(obj["maximum_sampling_rate"]) ?? 44.1
                    let catRateHz = catRateKhz < 1000.0 ? Int(catRateKhz * 1000.0) : Int(catRateKhz)
                    rankedAll.append((id, sc + (catBits >= 24 ? 0.05 : 0.0), dur, catBits, catRateHz))
                }
            }
            if rankedAll.contains(where: { $0.1 >= 0.90 }) { break }
        }

        let sorted = rankedAll.sorted { $0.1 > $1.1 }
        for (id, _, durSec, catBits, catRate) in sorted.prefix(2) {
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

        var seenIds = Set<String>()
        var rankedAll: [(String, Double, Int)] = []

        for q in queries.prefix(2) {
            let encQ = urlEnc(q)
            guard let url = URL(string: "https://tracks.monochrome.st/search/tracks?q=\(encQ)&limit=10") else { continue }
            var req = URLRequest(url: url)
            req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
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
                let artist = JsonSafe.string(obj["artist"])
                    ?? JsonSafe.dictArray(obj["artists"]).first.flatMap { JsonSafe.string($0["name"]) }
                    ?? (JsonSafe.array(obj["artistNames"])?.compactMap { JsonSafe.string($0) }.joined(separator: ", "))
                    ?? JsonSafe.string(obj["artistName"])
                    ?? ""
                let dur = LosslessMatching.normalizeDurationSec(JsonSafe.int(obj["duration"]) ?? JsonSafe.int(obj["duration_sec"]) ?? 0)
                let candIsrc = JsonSafe.string(obj["isrc"])
                let sc = LosslessMatching.scoreMatch(target: track, candTitle: title, candArtist: artist, candDurSec: dur, candIsrc: candIsrc)
                if sc >= 0.54 { rankedAll.append((id, sc, dur)) }
            }
            if rankedAll.contains(where: { $0.1 >= 0.90 }) { break }
        }

        let sorted = rankedAll.sorted { $0.1 > $1.1 }
        for (id, _, durSec) in sorted.prefix(2) {
            if let probed = await probeFlacHeader(
                urlStr: "https://tracks.monochrome.st/track/\(id)",
                fallbackBits: 16,
                fallbackRate: 44100,
                durSec: durSec > 0 ? durSec : track.effectiveDurationSec,
                sourceId: .MONOCHROME,
                sourceLabel: "Monochrome FLAC"
            ) {
                return probed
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
        var rankedAll: [(String, Double)] = []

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
                if sc >= 0.56 { rankedAll.append((id, sc)) }
            }
            if rankedAll.contains(where: { $0.1 >= 0.88 }) { break }
        }

        guard let bestId = rankedAll.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        for br in [999, 320] {
            guard let url = URL(string: "https://music-api.gdstudio.xyz/api.php?types=url&source=netease&id=\(bestId)&br=\(br)") else { continue }
            var req = URLRequest(url: url)
            req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await fastSession.data(for: req),
                  let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
                  let obj = JsonSafe.parseObject(data),
                  let streamUrl = JsonSafe.string(obj["url"]),
                  streamUrl.hasPrefix("http") else { continue }
            let size = JsonSafe.int64(obj["size"]) ?? 0
            if (1...600_000).contains(size) { continue }
            let actualBr = JsonSafe.int(obj["br"]) ?? br
            let isFlac = streamUrl.localizedCaseInsensitiveContains(".flac") || actualBr >= 740
            if isFlac {
                return ResolvedAudio(
                    url: streamUrl,
                    codec: "FLAC",
                    lossless: true,
                    bitDepth: 16,
                    sampleRate: 44100,
                    sourceLabel: "NetEase FLAC",
                    sourceId: .NETEASE,
                    durationMs: Int64(track.effectiveDurationSec) * 1000,
                    sizeBytes: size > 0 ? size : nil,
                    streamHost: URL(string: streamUrl)?.host?.lowercased()
                )
            } else {
                return ResolvedAudio(
                    url: streamUrl,
                    codec: "MP3",
                    lossless: false,
                    bitrateKbps: actualBr > 0 ? actualBr : 320,
                    sourceLabel: "NetEase HQ",
                    sourceId: .NETEASE,
                    durationMs: Int64(track.effectiveDurationSec) * 1000,
                    sizeBytes: size > 0 ? size : nil,
                    streamHost: URL(string: streamUrl)?.host?.lowercased()
                )
            }
        }
        return nil
    }

    private func tryJioSaavnHq(_ track: TrackItem) async -> ResolvedAudio? {
        guard let q = LosslessMatching.buildQueries(track).first else { return nil }
        let encQ = urlEnc(q)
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
            return sc >= 0.62 ? (id, sc) : nil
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
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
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
        if !mainArtist.isEmpty { out.append("\(bare) \(mainArtist)") }
        if !featArtist.isEmpty && featArtist.compare(mainArtist, options: .caseInsensitive) != .orderedSame {
            let q2 = "\(bare) \(featArtist)"
            if !out.contains(q2) { out.append(q2) }
        }
        if !out.contains(bare) { out.append(bare) }
        return out
    }

    static func scoreMatch(
        target: TrackItem,
        candTitle: String,
        candArtist: String,
        candDurSec: Int,
        candIsrc: String? = nil
    ) -> Double {
        if let tIsrc = target.isrc, !tIsrc.isEmpty,
           let cIsrc = candIsrc, !cIsrc.isEmpty,
           tIsrc.compare(cIsrc, options: .caseInsensitive) == .orderedSame {
            return 1.0
        }

        let tTarget = norm(stripFeaturing(cleanTitle(target.title)))
        let tCand = norm(stripFeaturing(cleanTitle(candTitle)))
        guard !tTarget.isEmpty, !tCand.isEmpty else { return 0.0 }

        let titleScore: Double
        if tTarget == tCand {
            titleScore = 1.0
        } else if tCand.contains(tTarget) || tTarget.contains(tCand) {
            titleScore = 0.88
        } else {
            let w1 = Set(tTarget.split(separator: " ").map(String.init).filter { !$0.isEmpty })
            let w2 = Set(tCand.split(separator: " ").map(String.init).filter { !$0.isEmpty })
            let inter = Double(w1.intersection(w2).count)
            let union = Double(max(w1.union(w2).count, 1))
            titleScore = (inter / union) * 0.82
        }
        if titleScore < 0.50 { return 0.0 }

        var artistPoolRaw: [String] = []
        if !target.artist.isEmpty { artistPoolRaw.append(target.artist) }
        let feat = extractFeaturedArtist(target.title)
        if !feat.isEmpty { artistPoolRaw.append(feat) }
        let artistPool = artistPoolRaw.map { norm(firstArtist($0)) }.filter { !$0.isEmpty }

        let aCand = norm(candArtist)
        let artistScore: Double
        if artistPool.isEmpty || aCand.isEmpty {
            artistScore = 0.55
        } else if artistPool.contains(where: { aCand.contains($0) || $0.contains(aCand) }) {
            artistScore = 1.0
        } else {
            let cTokens = Set(aCand.split(separator: " ").map(String.init).filter { $0.count >= 2 })
            let tTokens = Set(artistPool.flatMap { $0.split(separator: " ").map(String.init) }.filter { $0.count >= 2 })
            artistScore = cTokens.intersection(tTokens).isEmpty ? 0.10 : 0.72
        }

        let targetDur = target.effectiveDurationSec
        let normCandDur = normalizeDurationSec(candDurSec)
        var durPenalty = 0.0
        if targetDur > 0 && normCandDur > 0 {
            let diff = abs(targetDur - normCandDur)
            if diff <= 3 { durPenalty = 0.0 }
            else if diff <= 10 { durPenalty = 0.08 }
            else if diff <= 16 { durPenalty = 0.25 }
            else { durPenalty = 0.55 }
        }

        return min(max(titleScore * 0.65 + artistScore * 0.35 - durPenalty, 0.0), 1.0)
    }

    static func normalizeDurationSec(_ raw: Int) -> Int {
        raw > 5400 ? (raw + 500) / 1000 : raw
    }

    static func cleanTitle(_ t: String) -> String {
        var s = replaceRegex(t, pattern: #"\s*\((?:Official|Music|Audio|Video|Lyric|Visualizer|MV).*?\)"#, with: "")
        s = replaceRegex(s, pattern: #"\s*\[(?:Official|Audio|Video|Lyric|MV).*?\]"#, with: "")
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

    private static func firstArtist(_ a: String) -> String {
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

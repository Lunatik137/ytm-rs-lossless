import Foundation

/// Client for the shared Spotube Cloudflare Worker + Cloudflare KV cache.
/// Stores NOTHING on iPhone disk (in-memory session cache only); persistent storage lives solely in Cloudflare KV.
/// Contains NO AI provider API keys — Gemini and Groq secrets live strictly in Cloudflare Encrypted Secrets.
final class LyricsCloudClient {
    static let shared = LyricsCloudClient()

    static let defaultWorkerBaseURL = "https://spotube-lyrics-worker.hoangphongbq123.workers.dev"
    private let session: URLSession
    private let lock = NSLock()
    private var memoryLyrics: [String: [LyricLine]] = [:]
    private var memoryLyricsQuality: [String: String] = [:]
    private var memoryPodcastOffsets: [String: (offsetSec: Double, positionSec: Double)] = [:]

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            cfg.timeoutIntervalForResource = 25
            self.session = URLSession(configuration: cfg)
        }
    }

    private var workerBaseURL: String {
        Self.defaultWorkerBaseURL
    }

    // MARK: - Session-Only In-Memory Cache (0 bytes on iPhone disk)

    func readMemoryLyrics(key: String) -> [LyricLine]? {
        lock.lock()
        defer { lock.unlock() }
        return memoryLyrics[key]
    }

    func readMemoryLyricsQuality(key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return memoryLyricsQuality[key]
    }

    func saveMemoryLyrics(key: String, lines: [LyricLine], quality: String? = nil) {
        guard lines.contains(where: { !$0.instrumental }) else { return }
        lock.lock()
        defer { lock.unlock() }
        if memoryLyrics.count >= 64 {
            memoryLyrics.removeAll(keepingCapacity: true)
            memoryLyricsQuality.removeAll(keepingCapacity: true)
        }
        memoryLyrics[key] = lines
        if let quality, !quality.isEmpty {
            memoryLyricsQuality[key] = quality
        }
    }

    func readMemoryPodcastOffset(episodeId: String) -> (offsetSec: Double, positionSec: Double)? {
        lock.lock()
        defer { lock.unlock() }
        return memoryPodcastOffsets[episodeId]
    }

    func saveMemoryPodcastOffset(episodeId: String, offsetSec: Double, positionSec: Double) {
        guard offsetSec.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }
        if memoryPodcastOffsets.count >= 64 { memoryPodcastOffsets.removeAll(keepingCapacity: true) }
        memoryPodcastOffsets[episodeId] = (offsetSec, positionSec)
    }

    // MARK: - Shared Lyrics Parsing

    private static func parseWorkerLines(from root: [String: Any], songDurMs: Int64) -> [LyricLine]? {
        let rawLines = JsonSafe.dictArray(root["lines"]).compactMap { item -> LyricLine? in
            let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return nil }
            let startMs = (item["startMs"] as? NSNumber)?.int64Value ?? 0
            let endMs = max(startMs + 300, (item["endMs"] as? NSNumber)?.int64Value ?? (startMs + 1000))
            let words = JsonSafe.dictArray(item["words"]).compactMap { w -> LyricWord? in
                let wt = (w["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !wt.isEmpty else { return nil }
                let ws = (w["startMs"] as? NSNumber)?.int64Value ?? startMs
                let wd = max(1, (w["durMs"] as? NSNumber)?.int64Value ?? 120)
                return LyricWord(startMs: ws, durMs: wd, text: wt)
            }
            return LyricLine(startMs: startMs, endMs: endMs, text: text, words: words)
        }
        guard !rawLines.isEmpty else { return nil }
        return LyricsParser.finalizeLines(rawLines, songDurMs: songDurMs)
    }

    func fetchCachedLyrics(key: String, songDurMs: Int64) async -> [LyricLine]? {
        guard !key.isEmpty else { return nil }
        if let cached = readMemoryLyrics(key: key) {
            return cached
        }
        guard let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(workerBaseURL)/lyrics/\(encoded)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = JsonSafe.parseObject(data),
              let finalized = Self.parseWorkerLines(from: root, songDurMs: songDurMs) else {
            return nil
        }
        let quality = root["quality"] as? String
        saveMemoryLyrics(key: key, lines: finalized, quality: quality)
        return finalized
    }

    // MARK: - Music Lyrics Polish (Memory -> Cloudflare KV -> Gemini/LLM once)

    func polishYouTubeAsrLyrics(
        key: String,
        title: String,
        artist: String,
        lines: [LyricLine],
        songDurMs: Int64
    ) async -> [LyricLine]? {
        let vocalLines = lines.filter { !$0.instrumental && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !key.isEmpty, !vocalLines.isEmpty, vocalLines.count <= 300 else { return nil }

        if let cached = readMemoryLyrics(key: key) {
            return cached
        }

        // Worker checks Cloudflare KV first (0 AI calls if already stored); only invokes AI on first-ever miss.
        guard let url = URL(string: "\(workerBaseURL)/lyrics/polish") else { return nil }
        let bodyDict: [String: Any] = [
            "key": key,
            "title": title,
            "artist": artist,
            "lines": vocalLines.map { line -> [String: Any] in
                [
                    "startMs": line.startMs,
                    "endMs": line.endMs,
                    "text": line.text,
                    "words": line.words.map { w -> [String: Any] in
                        ["startMs": w.startMs, "durMs": w.durMs, "text": w.text]
                    }
                ]
            }
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict) else { return nil }

        var req = URLRequest(url: url, timeoutInterval: 18)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        req.httpBody = bodyData

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = JsonSafe.parseObject(data),
              let finalized = Self.parseWorkerLines(from: root, songDurMs: songDurMs) else {
            return nil
        }
        saveMemoryLyrics(key: key, lines: finalized)
        return finalized
    }

    // MARK: - Music Audio Transcription Fallback (Memory -> Cloudflare KV -> Groq Whisper + Gemini/LLM once)

    func transcribeTrackAudio(
        key: String,
        aliasKey: String? = nil,
        title: String,
        artist: String,
        audioData: Data,
        filename: String = "track.m4a",
        mimeType: String = "audio/mp4",
        songDurMs: Int64,
        referenceLyrics: [String]? = nil
    ) async -> [LyricLine]? {
        guard !key.isEmpty, !audioData.isEmpty, audioData.count <= 15_500_000 else { return nil }
        let cleanRefs = (referenceLyrics ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let hasRef = cleanRefs.count >= 3
        if let cached = readMemoryLyrics(key: key) {
            if !hasRef || readMemoryLyricsQuality(key: key) == "ref-aligned" {
                return cached
            }
        }
        guard let url = URL(string: "\(workerBaseURL)/lyrics/transcribe") else { return nil }

        let boundary = "SpotubeTrackBoundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        appendField("key", key)
        if let aliasKey, !aliasKey.isEmpty, aliasKey != key {
            appendField("aliasKey", aliasKey)
        }
        appendField("title", title)
        appendField("artist", artist)
        if songDurMs > 0 {
            appendField("durationMs", String(songDurMs))
        }
        if hasRef,
           let refData = try? JSONSerialization.data(withJSONObject: Array(cleanRefs.prefix(220))),
           let refJson = String(data: refData, encoding: .utf8) {
            appendField("referenceLyrics", refJson)
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        req.httpBody = body

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = JsonSafe.parseObject(data),
              let finalized = Self.parseWorkerLines(from: root, songDurMs: songDurMs) else {
            return nil
        }
        let quality = root["quality"] as? String ?? (hasRef ? "ref-aligned" : "asr-polished")
        saveMemoryLyrics(key: key, lines: finalized, quality: quality)
        return finalized
    }

    // MARK: - Podcast Alignment (Memory -> Cloudflare KV -> Groq Whisper Large v3 Turbo)

    func fetchPodcastOffset(episodeId: String) async -> (offsetSec: Double, positionSec: Double)? {
        guard !episodeId.isEmpty else { return nil }
        if let cached = readMemoryPodcastOffset(episodeId: episodeId) {
            return cached
        }
        guard let encoded = episodeId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(workerBaseURL)/podcast/offset/\(encoded)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = JsonSafe.parseObject(data),
              let offsetSec = (root["offsetSec"] as? NSNumber)?.doubleValue,
              offsetSec.isFinite else {
            return nil
        }
        let posSec = (root["positionSec"] as? NSNumber)?.doubleValue ?? 0
        saveMemoryPodcastOffset(episodeId: episodeId, offsetSec: offsetSec, positionSec: posSec)
        return (offsetSec, posSec)
    }

    func savePodcastOffset(episodeId: String, offsetSec: Double, positionSec: Double) async {
        guard !episodeId.isEmpty, offsetSec.isFinite, abs(offsetSec) <= 1800 else { return }
        saveMemoryPodcastOffset(episodeId: episodeId, offsetSec: offsetSec, positionSec: positionSec)
        guard let encoded = episodeId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(workerBaseURL)/podcast/offset/\(encoded)") else { return }
        let payload: [String: Any] = ["offsetSec": offsetSec, "positionSec": positionSec]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        req.httpBody = body
        _ = try? await session.data(for: req)
    }

    func transcribePodcastSample(fileURL: URL, language: String? = nil, prompt: String? = nil) async -> [PodcastPreviewCue] {
        guard let url = URL(string: "\(workerBaseURL)/podcast/transcribe") else { return [] }
        let ext = fileURL.pathExtension.lowercased()
        let boundary = "SpotubeBoundary-\(UUID().uuidString)"
        let builtBody: Data? = await Task.detached(priority: .utility) {
            guard let audioData = try? Data(contentsOf: fileURL),
                  !audioData.isEmpty, audioData.count <= 6 * 1024 * 1024 else {
                return nil
            }
            var body = Data()
            func appendField(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\n".utf8))
                body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
                body.append(Data("\(value)\r\n".utf8))
            }
            if let language, !language.isEmpty {
                appendField("language", String(language.prefix(2)))
            }
            if let prompt, !prompt.isEmpty {
                appendField("prompt", String(prompt.prefix(300)))
            }
            let filename = ext == "mp3" ? "sample.mp3" : "sample.m4a"
            let mime = ext == "mp3" ? "audio/mpeg" : "audio/mp4"
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8))
            body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
            body.append(audioData)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            return body
        }.value
        guard let body = builtBody else { return [] }

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("Spotube/iOS", forHTTPHeaderField: "User-Agent")
        req.httpBody = body

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let root = JsonSafe.parseObject(data) else {
            return []
        }

        return JsonSafe.dictArray(root["cues"]).compactMap { item -> PodcastPreviewCue? in
            let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return nil }
            let start = (item["start"] as? NSNumber)?.doubleValue ?? 0
            let end = max(start + 0.1, (item["end"] as? NSNumber)?.doubleValue ?? (start + 0.5))
            let words = JsonSafe.dictArray(item["timedWords"]).compactMap { w -> LyricWord? in
                let wt = (w["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !wt.isEmpty else { return nil }
                let ws = (w["startMs"] as? NSNumber)?.int64Value ?? Int64((start * 1000).rounded())
                let wd = max(1, (w["durMs"] as? NSNumber)?.int64Value ?? 120)
                return LyricWord(startMs: ws, durMs: wd, text: wt)
            }
            return PodcastPreviewCue(start: start, end: end, text: text, timedWords: words)
        }
    }
}

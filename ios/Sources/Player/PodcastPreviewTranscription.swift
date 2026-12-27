import AVFoundation
import NaturalLanguage
import Speech

@MainActor
enum PodcastPreviewTranscription {
    static var canTranscribeWithoutNewPermission: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    static var canTranscribe: Bool {
        true
    }

    static func publisherAsset(_ url: URL, episode: SpotifyPodcastEpisode) async -> AVURLAsset? {
        guard episode.durationMs > 0, canTranscribe, !Task.isCancelled else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: PublisherTranscript(episode), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
              let mime = http.mimeType?.lowercased(),
              (mime.hasPrefix("audio/") || mime.contains("octet-stream")),
              let source = http.url, source.scheme == "https", !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: source)
        let tolerance = max(120.0, Double(episode.durationMs) / 1000 * 0.08)
        guard let length = try? await asset.load(.duration), length.seconds.isFinite,
              abs(length.seconds - Double(episode.durationMs) / 1000) <= tolerance, !Task.isCancelled else { return nil }
        return asset
    }

    /// Directly downloads a bounded HTTP Range byte slice from a publisher RSS audio URL
    /// (bypassing AVURLAsset, which often fails on extensionless MP3 CDN URLs like Barstool/Spreaker/Podtrac)
    /// and transcribes it via the Cloudflare Worker (Groq Whisper Large v3 Turbo).
    static func transcribePublisherSlice(
        url: URL,
        totalDuration: Double,
        start: Double,
        length: Double,
        episodeTitle: String
    ) async -> [PodcastPreviewCue] {
        guard totalDuration > 0, start >= 0, length > 0, !Task.isCancelled else { return [] }
        guard let slice = try? await downloadByteSlice(
            from: url,
            totalDuration: totalDuration,
            start: start,
            length: length
        ) else { return [] }
        defer { try? FileManager.default.removeItem(at: slice) }
        guard !Task.isCancelled else { return [] }
        let language = NLLanguageRecognizer.dominantLanguage(for: episodeTitle)?.rawValue ?? Locale.current.identifier
        let langShort = Locale(identifier: language).language.languageCode?.identifier
        return await LyricsCloudClient.shared.transcribePodcastSample(
            fileURL: slice,
            language: langShort,
            prompt: episodeTitle
        )
    }

    private static func downloadByteSlice(from url: URL, totalDuration: Double,
                                          start: Double, length: Double) async throws -> URL? {
        guard totalDuration > 0, start >= 0, length > 0 else { return nil }
        var probe = URLRequest(url: url, timeoutInterval: 8)
        probe.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        let (headData, probeResp) = try await URLSession.shared.data(for: probe)
        guard let http = probeResp as? HTTPURLResponse, http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let totalStr = contentRange.split(separator: "/").last,
              let totalBytes = Int64(totalStr), totalBytes > 0 else { return nil }
        let mime = (http.mimeType ?? "").lowercased()
        let finalExt = (http.url?.pathExtension ?? url.pathExtension).lowercased()
        let isMp4Header = headData.count >= 8 && headData.subdata(in: 4..<8) == Data("ftyp".utf8)
        let isMp3Header = (headData.count >= 3 && headData.prefix(3) == Data("ID3".utf8))
            || (headData.count >= 2 && headData[0] == 0xFF && (headData[1] & 0xE0) == 0xE0)
        let isMp3 = !isMp4Header && (mime.contains("mpeg") || mime.contains("mp3") || finalExt == "mp3" || isMp3Header)
        // Raw HTTP byte-slicing only produces valid standalone audio for frameless MP3 streams;
        // MP4/M4A containers (e.g. Anchor.fm / Have A Sip) require moov atom muxing via AVAssetExportSession.
        guard isMp3 else { return nil }
        let audioOffset: Int64 = {
            guard headData.count >= 10, headData.prefix(3) == Data("ID3".utf8) else { return 0 }
            let size = (Int64(headData[6] & 0x7F) << 21)
                | (Int64(headData[7] & 0x7F) << 14)
                | (Int64(headData[8] & 0x7F) << 7)
                | Int64(headData[9] & 0x7F)
            let totalHeader = 10 + size
            return totalHeader < totalBytes ? totalHeader : 0
        }()
        let audioBytes = max(Int64(1), totalBytes - audioOffset)
        let bytesPerSec = Double(audioBytes) / totalDuration
        let startByte = min(totalBytes - 1, audioOffset + max(Int64(0), Int64((start * bytesPerSec).rounded(.down))))
        let wantedBytes = min(Int64(2_400_000), max(Int64(65_536), Int64(((length + 1.5) * bytesPerSec).rounded(.up))))
        let endByte = min(totalBytes - 1, startByte + wantedBytes - 1)
        guard endByte > startByte else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue("bytes=\(startByte)-\(endByte)", forHTTPHeaderField: "Range")
        let (file, resp) = try await URLSession.shared.download(for: req)
        guard let sliceHttp = resp as? HTTPURLResponse, [200, 206].contains(sliceHttp.statusCode) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try await Task.detached(priority: .utility) {
            if let raw = try? Data(contentsOf: file), let aligned = Self.alignMp3FrameStart(raw) {
                try? FileManager.default.removeItem(at: file)
                try aligned.write(to: local, options: .completeFileProtection)
            } else {
                try FileManager.default.moveItem(at: file, to: local)
            }
        }.value
        return local
    }

    private nonisolated static func alignMp3FrameStart(_ data: Data) -> Data? {
        guard data.count > 4 else { return nil }
        if data.prefix(3) == Data("ID3".utf8) { return data }
        let limit = min(data.count - 4, 8192)
        for i in 0..<limit {
            if data[i] == 0xFF {
                let b1 = data[i + 1]
                let b2 = data[i + 2]
                let validMpegL3 = (b1 == 0xFB || b1 == 0xFA || b1 == 0xF3 || b1 == 0xF2)
                let bitrate = b2 & 0xF0
                let sampleRate = b2 & 0x0C
                if validMpegL3 && bitrate != 0x00 && bitrate != 0xF0 && sampleRate != 0x0C {
                    return i == 0 ? data : data.subdata(in: i..<data.count)
                }
            }
        }
        return data
    }

    static func cues(for asset: AVAsset, episodeTitle: String, sampleStart: Double? = nil, sampleDuration: Double = 8,
                     existingAuthorizationOnly: Bool = false,
                     onPartial: ([PodcastPreviewCue]) -> Void) async throws -> [PodcastPreviewCue] {
        let language = NLLanguageRecognizer.dominantLanguage(for: episodeTitle)?.rawValue ?? Locale.current.identifier
        let code = Locale(identifier: language).language.languageCode
        let langShort = code?.identifier

        // Prefer Groq Whisper Large v3 Turbo via Cloudflare Worker for short local clips (no Speech permission needed).
        if sampleStart == nil, let local = (asset as? AVURLAsset)?.url, local.isFileURL {
            let groqCues = await LyricsCloudClient.shared.transcribePodcastSample(
                fileURL: local,
                language: langShort,
                prompt: episodeTitle
            )
            if !groqCues.isEmpty {
                onPartial(groqCues)
                return groqCues
            }
        }

        // A downloaded audio preview can be decoded directly without re-encoding it to M4A.
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), !existingAuthorizationOnly, sampleStart == nil,
           let local = (asset as? AVURLAsset)?.url, local.isFileURL,
           let lines = try? await analyze(local, locale: Locale(identifier: language), onPartial: onPartial),
           !lines.isEmpty { return lines }
        #endif
        try Task.checkCancellation()
        let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        if let export {
            if let start = sampleStart {
                export.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                               duration: CMTime(seconds: sampleDuration, preferredTimescale: 600))
            }
            export.outputURL = url
            export.outputFileType = .m4a
            await withTaskCancellationHandler {
                await export.export()
            } onCancel: {
                export.cancelExport()
            }
        }
        try Task.checkCancellation()
        // A remote clip may be playable but not exportable via AVAssetExportSession (common for remote MP3s).
        // Never download a full episode here: either download a short clip (<= 120s) or a bounded byte slice.
        if export?.status != .completed {
            guard let source = (asset as? AVURLAsset)?.url, source.scheme == "https",
                  let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else { return [] }
            if let sampleStart {
                guard sampleStart >= 0, sampleStart < duration.seconds, sampleDuration > 0 else { return [] }
                guard let slice = try? await downloadByteSlice(from: source, totalDuration: duration.seconds,
                                                               start: sampleStart, length: sampleDuration) else { return [] }
                defer { try? FileManager.default.removeItem(at: slice) }
                return try await cues(for: AVURLAsset(url: slice), episodeTitle: episodeTitle,
                                      existingAuthorizationOnly: existingAuthorizationOnly, onPartial: onPartial)
            }
            guard duration.seconds <= 120 else { return [] }
            var request = URLRequest(url: source, timeoutInterval: 12)
            request.setValue("bytes=0-15999999", forHTTPHeaderField: "Range")
            let (file, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 16_000_000 else { return [] }
            let ext = response.mimeType == "audio/mpeg" ? "mp3" : (response.mimeType == "video/mp4" ? "mp4" : "m4a")
            let local = file.appendingPathExtension(ext)
            try FileManager.default.moveItem(at: file, to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            return try await cues(for: AVURLAsset(url: local), episodeTitle: episodeTitle,
                                  existingAuthorizationOnly: existingAuthorizationOnly, onPartial: onPartial)
        }

        let groqExported = await LyricsCloudClient.shared.transcribePodcastSample(
            fileURL: url,
            language: langShort,
            prompt: episodeTitle
        )
        if !groqExported.isEmpty {
            onPartial(groqExported)
            return groqExported
        }

        #if compiler(>=6.2)
        if #available(iOS 26.0, *), !existingAuthorizationOnly,
           let lines = try? await analyze(url, locale: Locale(identifier: language), onPartial: onPartial),
           !lines.isEmpty { return lines }
        #endif
        try Task.checkCancellation()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return [] }
        let locales = SFSpeechRecognizer.supportedLocales().filter { $0.language.languageCode == code }
        let preferred = Locale.current.language.languageCode == code ? Locale.current : Locale(identifier: language)
        guard let recognizer = ([preferred] + locales.sorted { $0.identifier < $1.identifier } + [Locale.current, Locale(identifier: "en-US")])
            .lazy.compactMap({ SFSpeechRecognizer(locale: $0) })
            .first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }) else { return [] }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        let results = AsyncThrowingStream<(cues: [PodcastPreviewCue], final: Bool), Error> { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let words = result.bestTranscription.segments.map { segment in
                        PodcastPreviewCue(start: segment.timestamp, end: segment.timestamp + segment.duration,
                                          text: segment.substring)
                    }
                    continuation.yield((PodcastPreviewCue.phrases(from: words), result.isFinal))
                    if result.isFinal { continuation.finish() }
                }
                if let error {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        var latest: [PodcastPreviewCue] = []
        for try await result in results {
            try Task.checkCancellation()
            if !result.cues.isEmpty { latest = result.cues }
            if result.final { return latest }
            if !result.cues.isEmpty { onPartial(result.cues) }
        }
        return latest
    }
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private extension PodcastPreviewTranscription {
    static func analyze(_ url: URL, locale: Locale,
                        onPartial: ([PodcastPreviewCue]) -> Void) async throws -> [PodcastPreviewCue] {
        if SpeechTranscriber.isAvailable,
           let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            let module = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                           reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
            if let lines = try? await analyzeFile(url, module: module, results: module.results,
                                                  text: { $0.text }, onPartial: onPartial), !lines.isEmpty {
                return lines
            }
        }
        try Task.checkCancellation()
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { return [] }
        let module = DictationTranscriber(locale: supported, contentHints: [], transcriptionOptions: [],
                                          reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange])
        return try await analyzeFile(url, module: module, results: module.results,
                                     text: { $0.text }, onPartial: onPartial)
    }

    static func analyzeFile<S: AsyncSequence>(_ url: URL, module: any SpeechModule, results: S,
                                               text: (S.Element) -> AttributedString,
                                               onPartial: ([PodcastPreviewCue]) -> Void) async throws -> [PodcastPreviewCue]
    where S.Element: SpeechModuleResult {
        try Task.checkCancellation()
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await install.downloadAndInstall()
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module])
        let file = try AVAudioFile(forReading: url)
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            var committed: [PodcastPreviewCue] = []
            var latest: [PodcastPreviewCue] = []
            for try await result in results {
                try Task.checkCancellation()
                let attributed = text(result)
                let line = String(attributed.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let range = result.range
                guard !line.isEmpty, range.start.seconds.isFinite,
                      range.duration.seconds > 0, range.end.seconds.isFinite else { continue }
                let words = attributed.runs.compactMap { run -> PodcastPreviewCue? in
                    guard let time = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                          time.start.seconds.isFinite, time.end.seconds.isFinite else { return nil }
                    let value = String(attributed[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    return PodcastPreviewCue(start: time.start.seconds, end: time.end.seconds, text: value)
                }
                let phrases = PodcastPreviewCue.phrases(from: words)
                let fallback = PodcastPreviewCue(start: range.start.seconds, end: range.end.seconds, text: line)
                latest = committed + (phrases.isEmpty ? [fallback] : phrases)
                if result.isFinal { committed = latest }
                onPartial(latest)
            }
            return committed.isEmpty ? latest : committed
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
#endif

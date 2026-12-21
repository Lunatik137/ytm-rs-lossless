import AVFoundation
import NaturalLanguage
import Speech

@MainActor
enum PodcastPreviewTranscription {
    static func cues(for asset: AVAsset, episodeTitle: String, sampleStart: Double? = nil, sampleDuration: Double = 8,
                     onPartial: ([PodcastPreviewCue]) -> Void) async throws -> [PodcastPreviewCue] {
        let language = NLLanguageRecognizer.dominantLanguage(for: episodeTitle)?.rawValue ?? Locale.current.identifier
        let code = Locale(identifier: language).language.languageCode
        let locales = SFSpeechRecognizer.supportedLocales().filter { $0.language.languageCode == code }
        let preferred = Locale.current.language.languageCode == code ? Locale.current : Locale(identifier: language)
        guard let recognizer = ([preferred] + locales.sorted { $0.identifier < $1.identifier } + [Locale.current, Locale(identifier: "en-US")])
            .lazy.compactMap({ SFSpeechRecognizer(locale: $0) })
            .first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }) else { return [] }

        let status: SFSpeechRecognizerAuthorizationStatus
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        } else {
            status = SFSpeechRecognizer.authorizationStatus()
        }
        try Task.checkCancellation()
        guard status == .authorized else { return [] }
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
        // A remote clip may be playable but not exportable. Never download a full episode here.
        if export?.status != .completed {
            guard sampleStart == nil, let source = (asset as? AVURLAsset)?.url, source.scheme == "https",
                  let duration = try? await asset.load(.duration), duration.seconds > 0, duration.seconds <= 120 else { return [] }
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
            return try await cues(for: AVURLAsset(url: local), episodeTitle: episodeTitle, onPartial: onPartial)
        }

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

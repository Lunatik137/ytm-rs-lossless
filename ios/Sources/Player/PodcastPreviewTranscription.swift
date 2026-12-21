import AVFoundation
import NaturalLanguage
import Speech

@MainActor
enum PodcastPreviewTranscription {
    static func cues(for asset: AVAsset, episodeTitle: String, sampleStart: Double? = nil,
                     onPartial: ([PodcastPreviewCue]) -> Void) async throws -> [PodcastPreviewCue] {
        if sampleStart == nil, let group = try? await asset.loadMediaSelectionGroup(for: .legible), !group.options.isEmpty { return [] }
        let language = NLLanguageRecognizer.dominantLanguage(for: episodeTitle)?.rawValue ?? Locale.current.identifier
        let code = Locale(identifier: language).language.languageCode
        let locales = SFSpeechRecognizer.supportedLocales().filter { $0.language.languageCode == code }
        let preferred = Locale.current.language.languageCode == code ? Locale.current : Locale(identifier: language)
        guard let recognizer = ([preferred] + locales.sorted { $0.identifier < $1.identifier })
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
        guard status == .authorized,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return [] }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        if let start = sampleStart {
            export.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                           duration: CMTime(seconds: 8, preferredTimescale: 600))
        }
        export.outputURL = url
        export.outputFileType = .m4a
        await withTaskCancellationHandler {
            await export.export()
        } onCancel: {
            export.cancelExport()
        }
        try Task.checkCancellation()
        guard export.status == .completed else { return [] }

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
        for try await result in results {
            try Task.checkCancellation()
            if result.final { return result.cues }
            if !result.cues.isEmpty { onPartial(result.cues) }
        }
        return []
    }
}

import AVFoundation
import Foundation

struct DownloadedPodcastEpisode: Codable, Identifiable, Hashable {
    let episode: SpotifyPodcastEpisode
    var localPath: String
    var id: String { episode.id }
}

final class DownloadManager: NSObject, URLSessionDataDelegate {
    private let fm = FileManager.default
    private let dir: URL
    private let indexUrl: URL
    private let podcastsDir: URL
    private let podcastsIndexUrl: URL
    private let lock = NSLock()

    private struct ActiveTransfer {
        let trackId: String
        let tempUrl: URL
        let finalUrl: URL
        let handle: FileHandle
        var receivedBytes: Int64 = 0
        var expectedBytes: Int64 = -1
        let onProgress: (Float) -> Void
        let continuation: CheckedContinuation<Void, Error>
        var finished = false
    }

    private var activeTransfers: [Int: ActiveTransfer] = [:]
    private var tasksByTrackId: [String: URLSessionDataTask] = [:]
    private var cancelledIds: Set<String> = []
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.dir = docs.appendingPathComponent("downloads", isDirectory: true)
        self.indexUrl = dir.appendingPathComponent("index.json")
        self.podcastsDir = dir.appendingPathComponent("podcasts", isDirectory: true)
        self.podcastsIndexUrl = podcastsDir.appendingPathComponent("index.json")
        super.init()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: podcastsDir, withIntermediateDirectories: true)
    }

    init(directory: URL) {
        self.dir = directory
        self.indexUrl = directory.appendingPathComponent("index.json")
        self.podcastsDir = directory.appendingPathComponent("podcasts", isDirectory: true)
        self.podcastsIndexUrl = podcastsDir.appendingPathComponent("index.json")
        super.init()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: podcastsDir, withIntermediateDirectories: true)
    }

    func listDownloaded() -> [TrackItem] {
        readIndex().filter { item in
            if let path = item.localPath {
                return fm.fileExists(atPath: path)
            }
            return false
        }
    }

    func localFile(trackId: String) -> URL? {
        if let item = readIndex().first(where: { $0.id == trackId }),
           let path = item.localPath,
           fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let safe = safeName(trackId)
        for ext in ["flac", "m4a", "mp3", "aac"] {
            let candidate = dir.appendingPathComponent("\(safe).\(ext)")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    func localFile(for track: TrackItem) -> URL? {
        guard track.requiresExactYouTubeVideo else { return localFile(trackId: track.id) }
        guard let url = localFile(trackId: track.id),
              url.deletingPathExtension().lastPathComponent == "\(safeName(track.id))-yt-video" else {
            return nil
        }
        return url
    }

    func totalCacheBytes() -> Int64 {
        let sumDir: (URL) -> Int64 = { folder in
            let files = (try? self.fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.reduce(0) { sum, url in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if vals?.isRegularFile == true {
                    return sum + Int64(vals?.fileSize ?? 0)
                }
                return sum
            }
        }
        return sumDir(dir) + sumDir(podcastsDir)
    }

    func delete(trackId: String) {
        let safe = safeName(trackId)
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("\(safe).") {
                try? fm.removeItem(at: f)
            }
        }
        let updated = readIndex().filter { $0.id != trackId }
        writeIndex(updated)
    }

    func deleteAll() {
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent != "index.json" && f.lastPathComponent != "podcasts" {
                try? fm.removeItem(at: f)
            }
        }
        writeIndex([])
        if let files = try? fm.contentsOfDirectory(at: podcastsDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent != "index.json" {
                try? fm.removeItem(at: f)
            }
        }
        writePodcastIndex([])
    }

    // MARK: - Podcast Offline Downloads

    func listDownloadedPodcasts() -> [DownloadedPodcastEpisode] {
        readPodcastIndex().filter { fm.fileExists(atPath: $0.localPath) }
    }

    func localPodcastFile(episodeId: String) -> URL? {
        if let item = readPodcastIndex().first(where: { $0.id == episodeId }),
           fm.fileExists(atPath: item.localPath) {
            return URL(fileURLWithPath: item.localPath)
        }
        let safe = safeName(episodeId)
        for ext in ["mp3", "m4a", "aac", "mp4"] {
            let candidate = podcastsDir.appendingPathComponent("\(safe).\(ext)")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    func deletePodcast(episodeId: String) {
        let safe = safeName(episodeId)
        if let files = try? fm.contentsOfDirectory(at: podcastsDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("\(safe).") {
                try? fm.removeItem(at: f)
            }
        }
        let updated = readPodcastIndex().filter { $0.id != episodeId }
        writePodcastIndex(updated)
    }

    func cancelPodcast(episodeId: String) {
        let key = "pod:\(episodeId)"
        lock.lock()
        cancelledIds.insert(key)
        let task = tasksByTrackId.removeValue(forKey: key)
        lock.unlock()
        task?.cancel()
        let prefix = "\(safeName(episodeId))."
        if let files = try? fm.contentsOfDirectory(at: podcastsDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix(prefix)
                && (f.lastPathComponent.hasSuffix(".part") || f.lastPathComponent.contains(".raw.")) {
                try? fm.removeItem(at: f)
            }
        }
    }

    func downloadPodcast(
        episode: SpotifyPodcastEpisode,
        remoteURL: URL,
        headers: [String: String] = [:],
        onProgress: @escaping (Float) -> Void
    ) async throws -> URL {
        let key = "pod:\(episode.id)"
        lock.lock()
        cancelledIds.remove(key)
        lock.unlock()
        try Task.checkCancellation()

        if let existing = localPodcastFile(episodeId: episode.id) {
            onProgress(1.0)
            return existing
        }

        let ext = guessPodcastExtension(url: remoteURL)
        let safe = safeName(episode.id)
        let rawUrl = podcastsDir.appendingPathComponent("\(safe).raw.\(ext)")
        let partUrl = podcastsDir.appendingPathComponent("\(safe).\(ext).part")
        let finalM4aUrl = podcastsDir.appendingPathComponent("\(safe).m4a")
        let compressedTempUrl = podcastsDir.appendingPathComponent("\(safe).m4a.part")
        try? fm.removeItem(at: partUrl)
        try? fm.removeItem(at: rawUrl)
        try? fm.removeItem(at: compressedTempUrl)

        if remoteURL.absoluteString.lowercased().contains(".m3u8") {
            throw NSError(domain: "DownloadManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Không hỗ trợ tải luồng HLS cho tập podcast này"])
        }

        fm.createFile(atPath: partUrl.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partUrl)

        var req = URLRequest(url: remoteURL)
        req.setValue("Spotube-iOS", forHTTPHeaderField: "User-Agent")
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = self.session.dataTask(with: req)
                self.lock.lock()
                if self.cancelledIds.contains(key) {
                    self.lock.unlock()
                    try? handle.close()
                    try? self.fm.removeItem(at: partUrl)
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.tasksByTrackId[key] = task
                self.activeTransfers[task.taskIdentifier] = ActiveTransfer(
                    trackId: key,
                    tempUrl: partUrl,
                    finalUrl: rawUrl,
                    handle: handle,
                    onProgress: { frac in onProgress(min(0.88, max(0.01, frac * 0.88))) },
                    continuation: cont
                )
                self.lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancelPodcast(episodeId: episode.id)
        }

        if Task.isCancelled || isCancelled(key: key) {
            try? fm.removeItem(at: rawUrl)
            throw CancellationError()
        }

        // Automatically compress downloaded podcast audio to hardware-encoded AAC Mono 48 kbps (.m4a)
        // (~21 MB/hour, saving ~60-70% storage) unless the downloaded file is already <= 56 kbps M4A.
        onProgress(0.90)
        var savedUrl = finalM4aUrl
        let rawSize = fileSizeBytes(rawUrl)
        let durSec = Double(episode.durationMs) / 1000.0
        let alreadyCompactM4a = (ext == "m4a" && durSec > 30 && rawSize > 0 && (Double(rawSize) * 8.0 / durSec) <= 58_000)

        if !alreadyCompactM4a,
           await compressPodcastToMonoAAC48k(input: rawUrl, output: compressedTempUrl, cancelKey: key, onProgress: { frac in
               onProgress(min(0.99, 0.90 + frac * 0.09))
           }) {
            let compSize = fileSizeBytes(compressedTempUrl)
            if compSize > 0 && (rawSize <= 0 || compSize < rawSize) {
                try? fm.removeItem(at: finalM4aUrl)
                try fm.moveItem(at: compressedTempUrl, to: finalM4aUrl)
                try? fm.removeItem(at: rawUrl)
                savedUrl = finalM4aUrl
            } else {
                try? fm.removeItem(at: compressedTempUrl)
                let fallbackUrl = podcastsDir.appendingPathComponent("\(safe).\(ext)")
                try? fm.removeItem(at: fallbackUrl)
                try fm.moveItem(at: rawUrl, to: fallbackUrl)
                savedUrl = fallbackUrl
            }
        } else {
            try? fm.removeItem(at: compressedTempUrl)
            if Task.isCancelled || isCancelled(key: key) {
                try? fm.removeItem(at: rawUrl)
                throw CancellationError()
            }
            let fallbackUrl = podcastsDir.appendingPathComponent("\(safe).\(ext)")
            try? fm.removeItem(at: fallbackUrl)
            try fm.moveItem(at: rawUrl, to: fallbackUrl)
            savedUrl = fallbackUrl
        }

        let item = DownloadedPodcastEpisode(episode: episode, localPath: savedUrl.path)
        upsertPodcastIndex(item)
        onProgress(1.0)
        return savedUrl
    }

    private func isCancelled(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledIds.contains(key)
    }

    private func fileSizeBytes(_ url: URL) -> Int64 {
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(vals?.fileSize ?? 0)
    }

    /// Hardware-accelerated iOS transcode (AVAssetReader -> AVAssetWriter) to AAC Mono 48 kbps (.m4a).
    private func compressPodcastToMonoAAC48k(
        input: URL,
        output: URL,
        cancelKey: String,
        onProgress: @escaping (Float) -> Void
    ) async -> Bool {
        let asset = AVURLAsset(url: input)
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else { return false }
        let totalSec = (try? await asset.load(.duration).seconds) ?? 0
        try? fm.removeItem(at: output)

        guard let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: output, fileType: .m4a) else {
            return false
        }

        var monoLayout = AudioChannelLayout(
            mChannelLayoutTag: kAudioChannelLayoutTag_Mono,
            mChannelBitmap: AudioChannelBitmap(rawValue: 0),
            mNumberChannelDescriptions: 0,
            mChannelDescriptions: AudioChannelDescription()
        )
        let layoutData = Data(bytes: &monoLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let decodeSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 44_100,
            AVChannelLayoutKey: layoutData,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: decodeSettings)
        readerOutput.alwaysCopiesSampleData = false

        let encodeSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 44_100,
            AVChannelLayoutKey: layoutData,
            AVEncoderBitRateKey: 48_000
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: encodeSettings)
        writerInput.expectsMediaDataInRealTime = false

        guard reader.canAdd(readerOutput), writer.canAdd(writerInput) else { return false }
        reader.add(readerOutput)
        writer.add(writerInput)

        guard reader.startReading(), writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "com.spotube.podcast.compress", qos: .utility)
        let ok: Bool = await withCheckedContinuation { cont in
            var resumed = false
            var lastReported: Float = 0
            writerInput.requestMediaDataWhenReady(on: queue) { [weak self] in
                guard !resumed else { return }
                while writerInput.isReadyForMoreMediaData {
                    guard !resumed else { return }
                    if self?.isCancelled(key: cancelKey) == true || Task.isCancelled {
                        if reader.status == .reading { reader.cancelReading() }
                        if writer.status == .writing {
                            writerInput.markAsFinished()
                            writer.cancelWriting()
                        }
                        resumed = true
                        cont.resume(returning: false)
                        return
                    }
                    guard reader.status == .reading, writer.status == .writing else {
                        resumed = true
                        cont.resume(returning: false)
                        return
                    }
                    if let sample = readerOutput.copyNextSampleBuffer() {
                        if totalSec > 1 {
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                            if pts.isFinite {
                                let frac = min(max(Float(pts / totalSec), 0), 1)
                                if frac - lastReported >= 0.05 {
                                    lastReported = frac
                                    onProgress(frac)
                                }
                            }
                        }
                        if !writerInput.append(sample) {
                            if reader.status == .reading { reader.cancelReading() }
                            if writer.status == .writing {
                                writerInput.markAsFinished()
                                writer.cancelWriting()
                            }
                            resumed = true
                            cont.resume(returning: false)
                            return
                        }
                    } else {
                        resumed = true
                        writerInput.markAsFinished()
                        writer.finishWriting {
                            let success = (reader.status == .completed && writer.status == .completed)
                            cont.resume(returning: success)
                        }
                        return
                    }
                }
            }
        }
        if !ok {
            try? fm.removeItem(at: output)
        }
        return ok
    }

    func cancel(trackId: String) {
        lock.lock()
        cancelledIds.insert(trackId)
        let task = tasksByTrackId.removeValue(forKey: trackId)
        lock.unlock()
        task?.cancel()
        removePartFiles(trackId: trackId)
    }

    func download(track: TrackItem, audio: ResolvedAudio, onProgress: @escaping (Float) -> Void) async throws -> URL {
        if track.requiresExactYouTubeVideo && audio.sourceId != .YOUTUBE {
            throw URLError(.resourceUnavailable)
        }
        lock.lock()
        cancelledIds.remove(track.id)
        lock.unlock()
        try Task.checkCancellation()

        if let existing = localFile(for: track) {
            onProgress(1.0)
            return existing
        }

        let ext = guessExtension(audio: audio)
        let safe = safeName(track.id) + (track.requiresExactYouTubeVideo ? "-yt-video" : "")
        let finalUrl = dir.appendingPathComponent("\(safe).\(ext)")
        let partUrl = dir.appendingPathComponent("\(safe).\(ext).part")
        try? fm.removeItem(at: partUrl)

        guard let remoteUrl = URL(string: audio.url) else {
            throw NSError(domain: "DownloadManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL không hợp lệ"])
        }

        if remoteUrl.isFileURL && (audio.sourceId == .MYSPOTI || audio.sourceId == .NCT) {
            do {
                try fm.copyItem(at: remoteUrl, to: partUrl)
                await SpotifyPicture.embed(track: track, file: partUrl, format: ext)
                try Task.checkCancellation()
                try fm.moveItem(at: partUrl, to: finalUrl)
            } catch {
                try? fm.removeItem(at: partUrl)
                throw error
            }
            var item = track
            item.localPath = finalUrl.path
            upsertIndex(item)
            onProgress(1)
            return finalUrl
        }

        if audio.isHls || audio.url.lowercased().contains(".m3u8") {
            throw NSError(domain: "DownloadManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "Không hỗ trợ tải luồng HLS; hãy chuyển sang nguồn MP4/FLAC"])
        }

        fm.createFile(atPath: partUrl.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partUrl)

        var req = URLRequest(url: remoteUrl)
        req.setValue(YtmEngine.visionOsUA, forHTTPHeaderField: "User-Agent")
        for (name, value) in audio.httpHeaders {
            req.setValue(value, forHTTPHeaderField: name)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = self.session.dataTask(with: req)
                self.lock.lock()
                if self.cancelledIds.contains(track.id) {
                    self.lock.unlock()
                    try? handle.close()
                    try? self.fm.removeItem(at: partUrl)
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.tasksByTrackId[track.id] = task
                self.activeTransfers[task.taskIdentifier] = ActiveTransfer(
                    trackId: track.id,
                    tempUrl: partUrl,
                    finalUrl: finalUrl,
                    handle: handle,
                    onProgress: onProgress,
                    continuation: cont
                )
                self.lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel(trackId: track.id)
        }

        await SpotifyPicture.embed(track: track, file: finalUrl, format: ext)
        let previous = localFile(trackId: track.id)
        var item = track
        item.localPath = finalUrl.path
        upsertIndex(item)
        if track.requiresExactYouTubeVideo, let previous, previous != finalUrl {
            try? fm.removeItem(at: previous)
        }
        onProgress(1.0)
        return finalUrl
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        guard var transfer = activeTransfers[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
            activeTransfers.removeValue(forKey: dataTask.taskIdentifier)
            tasksByTrackId.removeValue(forKey: transfer.trackId)
            transfer.finished = true
            lock.unlock()
            try? transfer.handle.close()
            try? fm.removeItem(at: transfer.tempUrl)
            transfer.continuation.resume(throwing: NSError(domain: "DownloadManager", code: httpResp.statusCode, userInfo: [NSLocalizedDescriptionKey: "Tải thất bại HTTP \(httpResp.statusCode)"]))
            completionHandler(.cancel)
            return
        }
        transfer.expectedBytes = response.expectedContentLength
        activeTransfers[dataTask.taskIdentifier] = transfer
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var transfer = activeTransfers[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        if cancelledIds.contains(transfer.trackId) {
            lock.unlock()
            dataTask.cancel()
            return
        }
        transfer.receivedBytes += Int64(data.count)
        let exp = transfer.expectedBytes
        let rec = transfer.receivedBytes
        let cb = transfer.onProgress
        let handle = transfer.handle
        activeTransfers[dataTask.taskIdentifier] = transfer
        lock.unlock()

        try? handle.write(contentsOf: data)
        if exp > 0 {
            let p = min(max(Float(rec) / Float(exp), 0.01), 0.99)
            cb(p)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard var transfer = activeTransfers.removeValue(forKey: task.taskIdentifier) else {
            lock.unlock()
            return
        }
        tasksByTrackId.removeValue(forKey: transfer.trackId)
        let wasCancelled = cancelledIds.remove(transfer.trackId) != nil
        if transfer.finished {
            lock.unlock()
            return
        }
        transfer.finished = true
        lock.unlock()

        try? transfer.handle.close()

        if let error = error {
            try? fm.removeItem(at: transfer.tempUrl)
            if wasCancelled || (error as NSError).code == NSURLErrorCancelled {
                transfer.continuation.resume(throwing: CancellationError())
            } else {
                transfer.continuation.resume(throwing: error)
            }
            return
        }

        if wasCancelled {
            try? fm.removeItem(at: transfer.tempUrl)
            transfer.continuation.resume(throwing: CancellationError())
            return
        }

        do {
            if fm.fileExists(atPath: transfer.finalUrl.path) {
                try fm.removeItem(at: transfer.finalUrl)
            }
            try fm.moveItem(at: transfer.tempUrl, to: transfer.finalUrl)
            transfer.continuation.resume()
        } catch {
            try? fm.removeItem(at: transfer.tempUrl)
            transfer.continuation.resume(throwing: error)
        }
    }

    // MARK: - Helpers

    private func removePartFiles(trackId: String) {
        let prefix = "\(safeName(trackId))."
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix(prefix) && f.lastPathComponent.hasSuffix(".part") {
                try? fm.removeItem(at: f)
            }
        }
    }

    private func guessExtension(audio: ResolvedAudio) -> String {
        let u = audio.url.lowercased()
        let c = audio.codec.lowercased()
        if audio.lossless || c.contains("flac") || u.contains(".flac") { return "flac" }
        if c.contains("mp3") || u.contains(".mp3") { return "mp3" }
        return "m4a"
    }

    private func safeName(_ id: String) -> String {
        id.map { ch -> Character in
            (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") ? ch : "_"
        }.reduce(into: "") { $0.append($1) }
    }

    private func readIndex() -> [TrackItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: indexUrl),
              let items = try? JSONDecoder().decode([TrackItem].self, from: data) else {
            return []
        }
        return items
    }

    private func writeIndex(_ items: [TrackItem]) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: indexUrl, options: .atomic)
        }
    }

    private func upsertIndex(_ track: TrackItem) {
        let cur = readIndex().filter { $0.id != track.id }
        writeIndex([track] + cur)
    }

    private func guessPodcastExtension(url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ["mp3", "m4a", "aac", "mp4"].contains(ext) { return ext }
        let s = url.absoluteString.lowercased()
        if s.contains(".m4a") || s.contains("mp4") { return "m4a" }
        return "mp3"
    }

    private func readPodcastIndex() -> [DownloadedPodcastEpisode] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: podcastsIndexUrl),
              let items = try? JSONDecoder().decode([DownloadedPodcastEpisode].self, from: data) else {
            return []
        }
        return items
    }

    private func writePodcastIndex(_ items: [DownloadedPodcastEpisode]) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: podcastsIndexUrl, options: .atomic)
        }
    }

    private func upsertPodcastIndex(_ entry: DownloadedPodcastEpisode) {
        let cur = readPodcastIndex().filter { $0.id != entry.id }
        writePodcastIndex([entry] + cur)
    }
}

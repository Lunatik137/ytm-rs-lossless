import AVFoundation
import AVKit
import Combine
import UniformTypeIdentifiers

private final class PodcastPlaylistLoader: NSObject, AVAssetResourceLoaderDelegate {
    let stream: PodcastHLS
    private let cache = NSCache<NSString, NSData>()

    init(stream: PodcastHLS) {
        self.stream = stream
        super.init()
        cache.totalCostLimit = 12_000_000
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = request.request.url, url.scheme == "spotube-podcast" else { return false }
        let name = url.lastPathComponent
        let bytes: Data
        if let cached = cache.object(forKey: name as NSString) {
            bytes = cached as Data
        } else if let playlist = stream.playlist(name) {
            bytes = Data(playlist.utf8)
            cache.setObject(bytes as NSData, forKey: name as NSString, cost: bytes.count)
        } else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = UTType(filenameExtension: "m3u8")?.identifier ?? "com.apple.m3u-playlist"
            info.contentLength = Int64(bytes.count)
            info.isByteRangeAccessSupported = true
        }
        if let data = request.dataRequest {
            let start = Int(max(data.currentOffset, data.requestedOffset))
            guard start >= 0, start <= bytes.count else { return false }
            let count = data.requestsAllDataToEndOfResource ? bytes.count - start : min(data.requestedLength, bytes.count - start)
            if count > 0 { data.respond(with: bytes.subdata(in: start..<(start + count))) }
        }
        request.finishLoading()
        return true
    }
}

@MainActor
final class PodcastNativePlayback {
    let player: AVPlayer
    let pip = PodcastPiPHandle()
    private let loader: PodcastPlaylistLoader
    private var observations = Set<AnyCancellable>()
    private var progressToken: Any?
    private var timeout: Task<Void, Never>?
    private var preparing = false
    private(set) var active = false
    private var stopped = false
    private var intendedPlaying = false
    private var pendingSeek = false
    private var lastPosition = 0
    private var stall: Task<Void, Never>?
    var onProgress: ((PodcastPlaybackProgress) -> Void)?
    var onReady: (() -> Void)?
    var onFailure: (() -> Void)?

    init(stream: PodcastHLS) {
        loader = PodcastPlaylistLoader(stream: stream)
        let url = URL(string: "spotube-podcast://\(UUID().uuidString)/master.m3u8")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "podcast.playlist", qos: .userInitiated))
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
            guard let self, !stopped else { return }
            if status == .failed { fail() }
            if status == .readyToPlay { prepareIfPossible() }
        }.store(in: &observations)
        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.fail() }.store(in: &observations)
        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.report(ended: true) }.store(in: &observations)
        progressToken = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.report() }
        }
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, active else { return }
                stall?.cancel()
                if state == .waitingToPlayAtSpecifiedRate {
                    stall = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        guard let self, self.active, self.intendedPlaying,
                              self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
                        self.fail()
                    }
                }
                report()
            }.store(in: &observations)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(18)) } catch { return }
            if let self, !self.active, self.player.currentItem?.status != .readyToPlay || self.preparing { self.fail() }
        }
    }

    func follow(position: Int, playing: Bool) {
        guard !active, !stopped else { return }
        intendedPlaying = playing
        lastPosition = position
        prepareIfPossible()
    }

    private func prepareIfPossible() {
        guard !active, !stopped, !preparing, intendedPlaying,
              player.currentItem?.status == .readyToPlay else { return }
        preparing = true
        let target = CMTime(value: Int64(lastPosition), timescale: 1000)
        Task { [weak self, player] in
            let ok = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard let self, !self.stopped else { return }
            self.preparing = false
            guard ok else { self.fail(); return }
            guard self.intendedPlaying else { return }
            if abs(Double(self.lastPosition) / 1000 - podcastSeconds(player.currentTime())) > 1 {
                self.prepareIfPossible()
                return
            }
            self.onReady?()
        }
    }

    func start(muted: Bool) {
        guard !stopped, intendedPlaying else { return }
        timeout?.cancel()
        active = true
        player.isMuted = muted
        player.play()
    }

    func play(_ playing: Bool) {
        intendedPlaying = playing
        guard active else { return }
        if playing { player.play() } else { player.pause() }
    }

    func seek(_ seconds: Int) {
        pendingSeek = true
        Task { [weak self, player] in
            let ok = await player.seek(to: CMTime(seconds: Double(seconds), preferredTimescale: 600),
                                       toleranceBefore: .zero, toleranceAfter: .zero)
            guard let self, ok else { return }
            self.pendingSeek = false
            self.report()
        }
    }

    private func report(ended: Bool = false) {
        guard active, !stopped, !pendingSeek else { return }
        let duration = loader.stream.durationMs
        let position = ended ? duration : min(duration, Int(podcastSeconds(player.currentTime()) * 1000))
        onProgress?(.init(positionMs: position, durationMs: duration,
                          paused: ended || player.timeControlStatus == .paused,
                          buffering: player.timeControlStatus == .waitingToPlayAtSpecifiedRate))
    }

    private func fail() {
        guard !stopped else { return }
        onFailure?()
        stop()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        active = false
        timeout?.cancel()
        stall?.cancel()
        observations.removeAll()
        if let progressToken { player.removeTimeObserver(progressToken) }
        progressToken = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

import AVFoundation
import Foundation
import MediaPlayer
import UIKit

@MainActor
final class AudioPlayerEngine {
    private let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var artworkTask: Task<Void, Never>?

    var onTick: ((_ positionMs: Int64, _ durationMs: Int64, _ isPlaying: Bool, _ isBuffering: Bool) -> Void)?
    var onEnded: (() -> Void)?
    var onError: ((String) -> Void)?
    var onRemoteNext: (() -> Void)?
    var onRemotePrevious: (() -> Void)?
    var onRemoteToggle: (() -> Void)?

    private var desiredRate: Float = 1.0
    private var lastLoadedArtworkUrl: String?
    private var lastLoadedArtwork: MPMediaItemArtwork?

    init() {
        configureAudioSession()
        configureRemoteCommands()
        observePlayerState()
    }

    deinit {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
        }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        if let f = failObserver { NotificationCenter.default.removeObserver(f) }
        artworkTask?.cancel()
    }

    var isPlaying: Bool {
        player.timeControlStatus == .playing
    }

    var hasCurrentItem: Bool {
        player.currentItem != nil
    }

    var currentPositionMs: Int64 {
        let sec = CMTimeGetSeconds(player.currentTime())
        guard sec.isFinite, sec >= 0 else { return 0 }
        return Int64(sec * 1000.0)
    }

    func stopImmediately() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func loadAndPlay(
        url: URL,
        seekToMs: Int64,
        speed: Float,
        normalizeVolume: Bool,
        track: TrackItem
    ) {
        configureAudioSession()
        desiredRate = min(max(speed, 0.75), 2.0)
        player.volume = normalizeVolume ? 0.92 : 1.0

        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
        if let f = failObserver { NotificationCenter.default.removeObserver(f); failObserver = nil }
        statusObservation?.invalidate()

        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": YtmEngine.visionOsUA]
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self else { return }
                if observed.status == .failed {
                    let msg = observed.error?.localizedDescription ?? "Không phát được luồng âm thanh này"
                    self.onError?(msg)
                } else if observed.status == .readyToPlay {
                    self.updateNowPlayingMetadata(track: track)
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onEnded?()
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
                self?.onError?(err ?? "Lỗi kết nối khi đang phát nhạc")
            }
        }

        player.replaceCurrentItem(with: item)
        if seekToMs > 0 {
            let cm = CMTime(value: seekToMs, timescale: 1000)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.player.playImmediately(atRate: self.desiredRate)
                }
            }
        } else {
            player.playImmediately(atRate: desiredRate)
        }
        updateNowPlayingMetadata(track: track)
    }

    func play() {
        configureAudioSession()
        player.playImmediately(atRate: desiredRate)
    }

    func pause() {
        player.pause()
    }

    func setPlaybackSpeed(_ speed: Float) {
        desiredRate = min(max(speed, 0.75), 2.0)
        if isPlaying {
            player.rate = desiredRate
        }
    }

    func applyVolume(normalize: Bool) {
        player.volume = normalize ? 0.92 : 1.0
    }

    func seek(toMs targetMs: Int64) {
        let clamped = max(targetMs, 0)
        let cm = CMTime(value: clamped, timescale: 1000)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Session & Remote Control

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    private func configureRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteToggle?() }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemoteNext?() }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onRemotePrevious?() }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let ms = Int64(posEvent.positionTime * 1000.0)
            Task { @MainActor in self?.seek(toMs: ms) }
            return .success
        }
    }

    private func observePlayerState() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let posSec = CMTimeGetSeconds(time)
                let posMs = (posSec.isFinite && posSec >= 0) ? Int64(posSec * 1000.0) : 0
                let durSec = self.player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
                let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
                let playing = self.player.timeControlStatus == .playing
                let buffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.onTick?(posMs, durMs, playing, buffering)
                self.updateNowPlayingPlaybackProgress(posSec: posSec, durSec: durSec, rate: playing ? self.desiredRate : 0)
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self else { return }
                let posSec = CMTimeGetSeconds(p.currentTime())
                let posMs = (posSec.isFinite && posSec >= 0) ? Int64(posSec * 1000.0) : 0
                let durSec = p.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
                let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
                let playing = p.timeControlStatus == .playing
                let buffering = p.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.onTick?(posMs, durMs, playing, buffering)
            }
        }
    }

    private func updateNowPlayingMetadata(track: TrackItem) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        if let album = track.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if let thumbStr = YtmEngine.upscaleThumb(track.thumb, px: 720),
           thumbStr == lastLoadedArtworkUrl, let cached = lastLoadedArtwork {
            info[MPMediaItemPropertyArtwork] = cached
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        if let thumbStr = YtmEngine.upscaleThumb(track.thumb, px: 720),
           thumbStr != lastLoadedArtworkUrl, let url = URL(string: thumbStr) {
            artworkTask?.cancel()
            artworkTask = Task {
                guard let (data, _) = try? await URLSession.shared.data(from: url),
                      let img = UIImage(data: data) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run {
                    self.lastLoadedArtworkUrl = thumbStr
                    self.lastLoadedArtwork = artwork
                    var latest = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    latest[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = latest
                }
            }
        }
    }

    private func updateNowPlayingPlaybackProgress(posSec: Double, durSec: Double, rate: Float) {
        guard player.currentItem != nil else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        if posSec.isFinite && posSec >= 0 { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = posSec }
        if durSec.isFinite && durSec > 0 { info[MPMediaItemPropertyPlaybackDuration] = durSec }
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

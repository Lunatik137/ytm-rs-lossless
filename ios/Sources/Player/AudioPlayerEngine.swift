import AVFoundation
import Combine
import Foundation
import MediaPlayer
import UIKit

@MainActor
final class PodcastRemoteSession: ObservableObject {
    var setPlaying: ((Bool?) -> Void)?
    var seek: ((Double) -> Void)?
    var skip: ((Double) -> Void)?
}

@MainActor
final class AudioPlayerEngine {
    private weak var podcastRemote: PodcastRemoteSession?
    private var podcastID: String?
    private var lifecycle = Set<AnyCancellable>()
    private var lastBackgroundTickUptime: TimeInterval = 0
    private var lastIdleTickUptime: TimeInterval = 0
    var highPrecisionTicks: Bool = false
    private var inBackground = UIApplication.shared.applicationState != .active
    private var audioSessionActive = false
    private var nowPlayingInfo: [String: Any]? {
        didSet {
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nowPlayingInfo
            if let info = nowPlayingInfo {
                let rate = (info[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? 0
                center.playbackState = rate > 0 ? .playing : .paused
            } else {
                center.playbackState = .stopped
            }
        }
    }

    private func observeNowPlayingVisibility() {
        let center = NotificationCenter.default
        for event in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                      UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            center.publisher(for: event).sink { [weak self] _ in
                guard let self else { return }
                self.inBackground = event == UIApplication.didEnterBackgroundNotification
                    || event == UIApplication.willResignActiveNotification
                if self.inBackground, let timing = self.lastNowPlayingTiming {
                    self.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
                        timing.projectedPosition(at: ProcessInfo.processInfo.systemUptime)
                }
            }.store(in: &lifecycle)
        }
    }

    func connectPodcastRemote(_ remote: PodcastRemoteSession, episode: SpotifyPodcastEpisode) {
        guard podcastRemote !== remote || podcastID != episode.id else { return }
        configureAudioSession()
        artworkTask?.cancel()
        podcastRemote = remote
        podcastID = episode.id
        lastNowPlayingTiming = nil
        let showTitle = episode.show?.title ?? "Podcast"
        nowPlayingInfo = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: showTitle,
            MPMediaItemPropertyAlbumTitle: showTitle,
            MPMediaItemPropertyPlaybackDuration: Double(episode.durationMs) / 1_000,
            MPNowPlayingInfoPropertyPlaybackRate: 0
        ]
        let urls = ArtworkURL.candidates(primary: episode.show?.artwork ?? episode.artwork, fallback: episode.artwork)
        artworkTask = Task { [weak self] in
            guard let image = await ArtworkLoader.shared.image(from: urls, maximumPixels: 720),
                  !Task.isCancelled, let self, self.podcastID == episode.id else { return }
            self.nowPlayingInfo?[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    }

    func pausePodcast() {
        podcastRemote?.setPlaying?(false)
    }

    func disconnectPodcastRemote() {
        podcastRemote = nil
        podcastID = nil
        lastNowPlayingTiming = nil
        nowPlayingInfo = nil
    }

    func updatePodcastTime(_ episode: SpotifyPodcastEpisode, position: Double, duration: Double, rate: Float) {
        guard podcastID == episode.id, duration > 0 else { return }
        publishTiming(posSec: position, durSec: duration, rate: rate, force: false)
        if inBackground, let info = nowPlayingInfo,
           info[MPMediaItemPropertyArtwork] != nil,
           MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    private let deckA = AVPlayer()
    private let deckB = AVPlayer()
    private let equalizer = PlaybackEqualizer()
    private var equalizerEnabled = false
    private var equalizerPreparing: Set<ObjectIdentifier> = []
    private var deckAIsHls = false
    private var deckBIsHls = false
    private var activeIsA: Bool = true

    private var activePlayer: AVPlayer { activeIsA ? deckA : deckB }
    private var standbyPlayer: AVPlayer { activeIsA ? deckB : deckA }

    private var timeObserver: Any?
    private weak var observedOwner: AVPlayer?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    private var standbyStatusObs: NSKeyValueObservation?
    private var standbyEndObs: NSObjectProtocol?
    private var standbyFailObs: NSObjectProtocol?
    private var preparedToken: MixPrepareToken?
    private var preparedReady: Bool = false
    private var mixingToken: MixPrepareToken?
    private var activePlan: AutoMixPlan?
    private var anchorStandbySec: Double = 0
    private var standbyNextTrack: TrackItem?
    private var promoted: Bool = false

    private var artworkTask: Task<Void, Never>?
    private var lyricsTransitionRecovery: Task<Void, Never>?
    private var bufferingWatchdog: Task<Void, Never>?
    private weak var initialSeekItem: AVPlayerItem?
    private(set) var playbackRequested = false
    private var resumeAfterInterruption = false

    var onTick: ((_ positionMs: Int64, _ durationMs: Int64, _ isPlaying: Bool, _ isBuffering: Bool) -> Void)?
    var onEnded: (() -> Void)?
    var onError: ((String) -> Void)?
    var onRemoteNext: (() -> Void)?
    var onRemotePrevious: (() -> Void)?
    var onRemoteToggle: (() -> Void)?
    var onMixPrepared: ((MixPrepareToken) -> Void)?
    var onMixFailed: ((MixPrepareToken) -> Void)?
    var onMixProgress: ((Float) -> Void)?
    var onMixCompleted: ((MixPrepareToken) -> Void)?
    var onMixInterrupted: (() -> Void)?

    private var desiredRate: Float = 1.0
    private var baseVolume: Float = 1.0
    private var activeExpectedDurationMs: Int64 = 0
    private var standbyExpectedDurationMs: Int64 = 0
    private var lastLoadedArtworkUrl: String?
    private var lastLoadedArtwork: MPMediaItemArtwork?
    private var lastNowPlayingTiming: NowPlayingTiming?

    init() {
        deckA.automaticallyWaitsToMinimizeStalling = true
        deckB.automaticallyWaitsToMinimizeStalling = true
        configureAudioSession()
        observeNowPlayingVisibility()
        observeAudioInterruptions()
        observeAudioRouteChanges()
        configureRemoteCommands()
        observeActivePlayerState()
    }

    deinit {
        if let obs = timeObserver, let owner = observedOwner {
            owner.removeTimeObserver(obs)
        }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        standbyStatusObs?.invalidate()
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        if let f = failObserver { NotificationCenter.default.removeObserver(f) }
        if let e2 = standbyEndObs { NotificationCenter.default.removeObserver(e2) }
        if let f2 = standbyFailObs { NotificationCenter.default.removeObserver(f2) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        artworkTask?.cancel()
        lyricsTransitionRecovery?.cancel()
        bufferingWatchdog?.cancel()
    }

    var isPlaying: Bool { activePlayer.timeControlStatus == .playing }
    var hasCurrentItem: Bool {
        guard let item = activePlayer.currentItem else { return false }
        return item.status != .failed
    }
    var isMixingActive: Bool { mixingToken != nil }

    var currentPositionMs: Int64 {
        let sec = CMTimeGetSeconds(activePlayer.currentTime())
        guard sec.isFinite, sec >= 0 else { return 0 }
        return Int64(sec * 1000.0)
    }

    func stopImmediately(clearNowPlaying: Bool = false) {
        endPlaybackRequest()
        resumeAfterInterruption = false
        cancelAutoMix()
        clearActiveObservers()
        activeExpectedDurationMs = 0
        activePlayer.pause()
        activePlayer.replaceCurrentItem(with: nil)
        if clearNowPlaying {
            artworkTask?.cancel()
            lastNowPlayingTiming = nil
            nowPlayingInfo = nil
        }
    }

    func loadAndPlay(
        url: URL,
        seekToMs: Int64,
        speed: Float,
        normalizeVolume: Bool,
        isHls: Bool,
        headers: [String: String] = [:],
        expectedDurationMs: Int64 = 0,
        track: TrackItem
    ) {
        endPlaybackRequest()
        resumeAfterInterruption = false
        playbackRequested = true
        configureAudioSession()
        cancelAutoMix()
        desiredRate = min(max(speed, 0.75), 2.0)
        baseVolume = normalizeVolume ? 0.92 : 1.0
        activeExpectedDurationMs = expectedDurationMs > 0 ? expectedDurationMs : Int64(track.effectiveDurationSec) * 1000
        activePlayer.volume = baseVolume

        clearActiveObservers()

        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": YtmEngine.visionOsUA].merging(headers) { _, value in value }
        ])
        let item = AVPlayerItem(asset: asset)
        // Smaller initial forward buffer (~2.5s) lets AVPlayer emit first audio much faster on large FLAC streams.
        item.preferredForwardBufferDuration = 2.5
        item.audioTimePitchAlgorithm = .spectral

        attachActiveItemObservers(item: item, track: track)

        activePlayer.replaceCurrentItem(with: item)
        setStreamFormat(for: activePlayer, isHls: isHls)
        attachEqualizer(to: activePlayer)
        if seekToMs > 0 {
            initialSeekItem = item
            let cm = CMTime(value: seekToMs, timescale: 1000)
            activePlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                Task { @MainActor in
                    guard let self, self.initialSeekItem === item,
                          self.playbackRequested, self.activePlayer.currentItem === item else { return }
                    self.initialSeekItem = nil
                    if completed { self.activePlayer.rate = self.desiredRate }
                }
            }
        } else {
            activePlayer.rate = desiredRate
        }
        monitorBuffering()
        updateNowPlayingMetadata(track: track)
        syncNowPlayingTiming(force: true)
    }

    // MARK: - Dual-Deck AutoMix

    func prepareStandbyNext(
        token: MixPrepareToken,
        url: URL,
        seekToMs: Int64,
        isHls: Bool,
        headers: [String: String] = [:],
        expectedDurationMs: Int64 = 0,
        nextTrack: TrackItem
    ) {
        if mixingToken != nil { return }
        clearStandby()
        preparedToken = token
        preparedReady = false
        standbyNextTrack = nextTrack
        standbyExpectedDurationMs = expectedDurationMs > 0 ? expectedDurationMs : Int64(nextTrack.effectiveDurationSec) * 1000

        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": YtmEngine.visionOsUA].merging(headers) { _, value in value }
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 14.0
        item.audioTimePitchAlgorithm = .spectral

        standbyFailObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.mixingToken == token {
                    self.cancelAutoMix()
                    self.onMixInterrupted?()
                } else if self.preparedToken == token {
                    self.clearStandby()
                    self.onMixFailed?(token)
                }
            }
        }

        standbyStatusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.preparedToken == token else { return }
                if observed.status == .readyToPlay {
                    _ = self.correctedDuration(for: observed, expectedMs: self.standbyExpectedDurationMs)
                    if seekToMs > 0 {
                        let cm = CMTime(value: seekToMs, timescale: 1000)
                        self.standbyPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            Task { @MainActor in
                                guard let self, self.preparedToken == token else { return }
                                self.preparedReady = true
                                self.onMixPrepared?(token)
                            }
                        }
                    } else {
                        self.preparedReady = true
                        self.onMixPrepared?(token)
                    }
                } else if observed.status == .failed {
                    self.clearStandby()
                    self.onMixFailed?(token)
                }
            }
        }

        standbyPlayer.volume = 0
        standbyPlayer.replaceCurrentItem(with: item)
        setStreamFormat(for: standbyPlayer, isHls: isHls)
        attachEqualizer(to: standbyPlayer)
    }

    func isStandbyReady(for token: MixPrepareToken) -> Bool {
        preparedToken == token && preparedReady && standbyPlayer.currentItem?.status == .readyToPlay
    }

    func beginAutoMix(token: MixPrepareToken, plan: AutoMixPlan, normalizeVolume: Bool) -> Bool {
        guard isStandbyReady(for: token), plan.blendMs > 0 else { return false }
        guard activePlayer.currentItem?.status == .readyToPlay else { return false }

        mixingToken = token
        activePlan = plan
        promoted = false
        baseVolume = normalizeVolume ? 0.92 : 1.0
        let sec = CMTimeGetSeconds(standbyPlayer.currentTime())
        anchorStandbySec = (sec.isFinite && sec >= 0) ? sec : 0

        standbyPlayer.volume = 0.001
        standbyPlayer.playImmediately(atRate: desiredRate * plan.initialTempoRatio)
        return true
    }

    func cancelAutoMix() {
        let wasActive = mixingToken != nil || preparedToken != nil
        clearStandby()
        mixingToken = nil
        activePlan = nil
        promoted = false
        if wasActive {
            activePlayer.volume = baseVolume
            if isPlaying {
                activePlayer.rate = desiredRate
            }
        }
    }

    func play() {
        guard hasCurrentItem else { return }
        resumeAfterInterruption = false
        playbackRequested = true
        configureAudioSession()
        activePlayer.rate = desiredRate
        monitorBuffering()
        if mixingToken != nil, let plan = activePlan {
            let p = currentMixProgress()
            let mult = AutoMixPlanner.automixTempoAt(p, initialRatio: plan.initialTempoRatio)
            standbyPlayer.playImmediately(atRate: desiredRate * mult)
        }
    }

    func pause() {
        endPlaybackRequest()
        resumeAfterInterruption = false
        activePlayer.pause()
        if mixingToken != nil {
            standbyPlayer.pause()
        }
    }

    private func endPlaybackRequest() {
        playbackRequested = false
        initialSeekItem = nil
        bufferingWatchdog?.cancel()
        bufferingWatchdog = nil
        cancelLyricsTransitionRecovery()
    }

    private func reportPlaybackError(_ message: String) {
        guard playbackRequested else { return }
        endPlaybackRequest()
        activePlayer.pause()
        onError?(message)
    }

    private func monitorBuffering() {
        bufferingWatchdog?.cancel()
        let player = activePlayer
        guard playbackRequested, let item = player.currentItem else { return }

        bufferingWatchdog = Task { [weak self] in
            var lastPosition = player.currentTime().seconds
            var lastProgress = ProcessInfo.processInfo.systemUptime
            var retried = false
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { return }
                guard let self, self.playbackRequested, self.activePlayer === player,
                      player.currentItem === item else { return }

                let now = ProcessInfo.processInfo.systemUptime
                let position = player.currentTime().seconds
                if position.isFinite && (!lastPosition.isFinite || abs(position - lastPosition) >= 0.1) {
                    lastProgress = now
                    lastPosition = position
                    retried = false
                    continue
                }
                let stalledFor = now - lastProgress
                if item.status == .failed || stalledFor >= 12 {
                    self.reportPlaybackError(item.error?.localizedDescription ?? "Nguồn âm thanh ngừng gửi dữ liệu.")
                    return
                }
                if stalledFor >= 4, !retried, self.initialSeekItem == nil,
                   player.timeControlStatus == .paused, item.status == .readyToPlay {
                    retried = true
                    player.rate = self.desiredRate
                }
            }
        }
    }

    func preservePlaybackDuringLyricsTransition() {
        cancelLyricsTransitionRecovery()
        let player = activePlayer
        guard playbackRequested, player.timeControlStatus != .paused, let item = player.currentItem else { return }

        // The transition can overlap a temporary pause. Only restore playback for the same item.
        lyricsTransitionRecovery = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 480_000_000) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.lyricsTransitionRecovery = nil
            guard self.playbackRequested, self.initialSeekItem == nil,
                  self.activePlayer === player, player.currentItem === item, item.status == .readyToPlay, player.timeControlStatus == .paused else { return }
            let posSec = player.currentTime().seconds
            let endMs = self.effectiveDurationMs(for: item)
            let end = endMs > 0 ? Double(endMs) / 1000.0 : item.duration.seconds
            guard !end.isFinite || end <= 0 || end - posSec > 0.15 else { return }
            self.play()
        }
    }

    private func cancelLyricsTransitionRecovery() {
        lyricsTransitionRecovery?.cancel()
        lyricsTransitionRecovery = nil
    }

    func setPlaybackSpeed(_ speed: Float) {
        desiredRate = min(max(speed, 0.75), 2.0)
        if isPlaying {
            activePlayer.rate = desiredRate
            if mixingToken != nil, let plan = activePlan {
                let p = currentMixProgress()
                let mult = AutoMixPlanner.automixTempoAt(p, initialRatio: plan.initialTempoRatio)
                standbyPlayer.rate = desiredRate * mult
            }
            syncNowPlayingTiming(force: true)
        }
    }

    func applyVolume(normalize: Bool) {
        baseVolume = normalize ? 0.92 : 1.0
        if mixingToken == nil {
            activePlayer.volume = baseVolume
        }
    }

    func applyEqualizer(enabled: Bool, bands: [Int], bassBoost: Int) {
        var gains = bands
        if !gains.isEmpty { gains[0] = min(1_200, gains[0] + bassBoost) }
        equalizerEnabled = enabled || bassBoost > 0
        equalizer.update(enabled: equalizerEnabled, gains: gains)
        if equalizerEnabled {
            attachEqualizer(to: deckA)
            attachEqualizer(to: deckB)
        } else {
            deckA.currentItem?.audioMix = nil
            deckB.currentItem?.audioMix = nil
        }
    }

    private func setStreamFormat(for player: AVPlayer, isHls: Bool) {
        if player === deckA { deckAIsHls = isHls }
        else { deckBIsHls = isHls }
    }

    private func attachEqualizer(to player: AVPlayer) {
        let isHls = player === deckA ? deckAIsHls : deckBIsHls
        guard equalizerEnabled, !isHls, let item = player.currentItem, item.audioMix == nil else { return }
        let key = ObjectIdentifier(item)
        guard equalizerPreparing.insert(key).inserted else { return }
        Task { [weak self, weak player, weak item] in
            guard let self else { return }
            defer { self.equalizerPreparing.remove(key) }
            guard let item,
                  let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  let track = tracks.first,
                  self.equalizerEnabled, player?.currentItem === item else { return }
            item.audioMix = self.equalizer.makeMix(for: track)
        }
    }

    func restartFromBeginning(completion: @escaping () -> Void) {
        let player = activePlayer
        guard let item = player.currentItem else { completion(); return }
        // With no catalog metadata the completed first pass is the baseline for later passes.
        if activeExpectedDurationMs <= 0 {
            activeExpectedDurationMs = effectiveDurationMs(for: item)
        }
        playbackRequested = true
        initialSeekItem = item
        monitorBuffering()
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
            Task { @MainActor in
                defer { completion() }
                guard let self, self.playbackRequested, self.initialSeekItem === item,
                      self.activePlayer === player, player.currentItem === item else { return }
                self.initialSeekItem = nil
                guard completed else {
                    self.reportPlaybackError("Không thể phát lại bài hát.")
                    return
                }
                player.rate = self.desiredRate
                self.syncNowPlayingTiming(force: true)
            }
        }
    }

    func seek(toMs targetMs: Int64, completion: (() -> Void)? = nil) {
        initialSeekItem = nil
        cancelLyricsTransitionRecovery()
        if mixingToken != nil || preparedToken != nil {
            cancelAutoMix()
            onMixInterrupted?()
        }
        let duration = effectiveDurationMs(for: activePlayer.currentItem)
        let clamped = duration > 0 ? min(max(targetMs, 0), duration) : max(targetMs, 0)
        let cm = CMTime(value: clamped, timescale: 1000)
        let player = activePlayer
        let item = player.currentItem
        if playbackRequested { monitorBuffering() }
        let isLocal = (item?.asset as? AVURLAsset)?.url.isFileURL == true
        let tol = isLocal ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: tol, toleranceAfter: tol) { [weak self] completed in
            Task { @MainActor in
                if completed, let self, self.activePlayer === player, player.currentItem === item {
                    self.syncNowPlayingTiming(force: true)
                }
                completion?()
            }
        }
    }

    // MARK: - Mix Progression & Atomic Swap

    private func currentMixProgress() -> Float {
        guard let plan = activePlan else { return 0 }
        let sec = CMTimeGetSeconds(standbyPlayer.currentTime())
        let elapsedMs = max((sec.isFinite ? sec - anchorStandbySec : 0) * 1000.0, 0)
        return min(max(Float(elapsedMs) / Float(max(plan.blendMs, 1)), 0), 1)
    }

    private func tickMixIfActive() {
        guard let tok = mixingToken, let plan = activePlan else { return }
        let p = currentMixProgress()
        let (gainA, gainB) = AutoMixPlanner.automixGains(p)
        activePlayer.volume = baseVolume * gainA
        standbyPlayer.volume = baseVolume * gainB

        let mult = AutoMixPlanner.automixTempoAt(p, initialRatio: plan.initialTempoRatio)
        if standbyPlayer.timeControlStatus == .playing {
            let targetRate = desiredRate * mult
            if abs(standbyPlayer.rate - targetRate) > 0.002 {
                standbyPlayer.rate = targetRate
            }
        }
        onMixProgress?(p)

        if p >= 1.0 && !promoted {
            completeAtomicSwap(token: tok)
        }
    }

    private func completeAtomicSwap(token: MixPrepareToken) {
        guard !promoted else { return }
        promoted = true

        let retiring = activePlayer
        let promotedPlayer = standbyPlayer
        let promotedItem = promotedPlayer.currentItem
        let promotedTrack = standbyNextTrack

        retiring.pause()
        retiring.replaceCurrentItem(with: nil)
        retiring.volume = baseVolume

        clearActiveObservers()
        standbyStatusObs?.invalidate()
        standbyStatusObs = nil

        activeIsA.toggle()
        activeExpectedDurationMs = standbyExpectedDurationMs
        standbyExpectedDurationMs = 0
        promotedPlayer.volume = baseVolume
        if promotedPlayer.timeControlStatus == .playing || isPlaying {
            promotedPlayer.rate = desiredRate
        }
        if let item = promotedItem, let track = promotedTrack {
            attachActiveItemObservers(item: item, track: track)
            updateNowPlayingMetadata(track: track)
        }
        observeActivePlayerState()
        syncNowPlayingTiming(force: true)

        mixingToken = nil
        activePlan = nil
        preparedToken = nil
        preparedReady = false
        standbyNextTrack = nil

        monitorBuffering()
        onMixCompleted?(token)
    }

    private func clearActiveObservers() {
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
        if let f = failObserver { NotificationCenter.default.removeObserver(f); failObserver = nil }
        statusObservation?.invalidate()
        statusObservation = nil
    }

    private func clearStandby() {
        standbyStatusObs?.invalidate()
        standbyStatusObs = nil
        if let e = standbyEndObs { NotificationCenter.default.removeObserver(e); standbyEndObs = nil }
        if let f = standbyFailObs { NotificationCenter.default.removeObserver(f); standbyFailObs = nil }
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil)
        standbyPlayer.volume = baseVolume
        preparedToken = nil
        preparedReady = false
        standbyNextTrack = nil
        standbyExpectedDurationMs = 0
    }

    private func attachActiveItemObservers(item: AVPlayerItem, track: TrackItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self else { return }
                if observed.status == .failed {
                    guard self.activePlayer.currentItem === observed else { return }
                    let msg = observed.error?.localizedDescription ?? "Không phát được luồng âm thanh này"
                    self.reportPlaybackError(msg)
                } else if observed.status == .readyToPlay {
                    guard self.activePlayer.currentItem === observed else { return }
                    _ = self.effectiveDurationMs(for: observed)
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
                guard let self, self.activePlayer.currentItem === item else { return }
                self.cancelLyricsTransitionRecovery()
                if let tok = self.mixingToken, !self.promoted {
                    self.completeAtomicSwap(token: tok)
                } else {
                    self.endPlaybackRequest()
                    self.onEnded?()
                }
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, self.activePlayer.currentItem === item else { return }
                self.cancelLyricsTransitionRecovery()
                if self.mixingToken != nil {
                    self.cancelAutoMix()
                    self.onMixInterrupted?()
                }
                let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
                self.reportPlaybackError(err ?? "Lỗi kết nối khi đang phát nhạc")
            }
        }
    }

    // MARK: - Session, Interruptions & Remote Control

    private func configureAudioSession(force: Bool = false) {
        guard force || !audioSessionActive else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        try? session.setActive(true)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        audioSessionActive = true
    }

    private func observeAudioInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optsVal = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor in
                guard let self else { return }
                if typeVal == AVAudioSession.InterruptionType.began.rawValue {
                    self.audioSessionActive = false
                    let wasPlaying = self.playbackRequested || self.resumeAfterInterruption
                    self.pause()
                    self.resumeAfterInterruption = wasPlaying
                    if self.mixingToken != nil {
                        self.cancelAutoMix()
                        self.onMixInterrupted?()
                    }
                } else if typeVal == AVAudioSession.InterruptionType.ended.rawValue {
                    let shouldResume = optsVal.map {
                        AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume)
                    } ?? false
                    let wasPlaying = self.resumeAfterInterruption
                    self.resumeAfterInterruption = false
                    if wasPlaying && shouldResume { self.play() }
                }
            }
        }
    }

    private func observeAudioRouteChanges() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Task { @MainActor in self?.pause() }
        }
    }

    private func configureRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.setPlaying?(true) }
                else { self?.play() }
            }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.setPlaying?(false) }
                else { self?.pause() }
            }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.setPlaying?(nil) }
                else { self?.onRemoteToggle?() }
            }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.skip?(15) }
                else { self?.onRemoteNext?() }
            }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.skip?(-15) }
                else { self?.onRemotePrevious?() }
            }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let ms = Int64(posEvent.positionTime * 1000.0)
            Task { @MainActor in
                if let remote = self?.podcastRemote { remote.seek?(Double(ms) / 1_000) }
                else { self?.seek(toMs: ms) }
            }
            return .success
        }
    }

    private func observeActivePlayerState() {
        if let obs = timeObserver, let owner = observedOwner {
            owner.removeTimeObserver(obs)
            timeObserver = nil
            observedOwner = nil
        }
        timeControlObservation?.invalidate()
        timeControlObservation = nil

        let owner = activePlayer
        observedOwner = owner
        let interval = CMTime(seconds: 0.05, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = owner.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.observedOwner === owner else { return }
                if self.inBackground && self.mixingToken == nil {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - self.lastBackgroundTickUptime >= 1.0 else { return }
                    self.lastBackgroundTickUptime = now
                } else if !self.highPrecisionTicks && self.mixingToken == nil {
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - self.lastIdleTickUptime >= 0.25 else { return }
                    self.lastIdleTickUptime = now
                }
                let posSec = CMTimeGetSeconds(owner.currentTime())
                let posMs = (posSec.isFinite && posSec >= 0) ? Int64(posSec * 1000.0) : 0
                let durMs = self.effectiveDurationMs(for: owner.currentItem)
                let durSec = Double(durMs) / 1000.0
                let playing = owner.timeControlStatus == .playing
                let buffering = self.playbackRequested && !playing
                self.onTick?(posMs, durMs, playing, buffering)
                self.updateNowPlayingPlaybackProgress(posSec: posSec, durSec: durSec, rate: playing ? self.desiredRate : 0)
                self.tickMixIfActive()
            }
        }

        timeControlObservation = owner.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self, self.observedOwner === p else { return }
                let posSec = CMTimeGetSeconds(p.currentTime())
                let posMs = (posSec.isFinite && posSec >= 0) ? Int64(posSec * 1000.0) : 0
                let durMs = self.effectiveDurationMs(for: p.currentItem)
                let durSec = Double(durMs) / 1000.0
                let playing = p.timeControlStatus == .playing
                let buffering = self.playbackRequested && !playing
                self.onTick?(posMs, durMs, playing, buffering)
                self.updateNowPlayingPlaybackProgress(posSec: posSec, durSec: durSec, rate: playing ? self.desiredRate : 0)
            }
        }
    }

    private func effectiveDurationMs(for item: AVPlayerItem?) -> Int64 {
        guard let item else { return 0 }
        return correctedDuration(for: item, expectedMs: activeExpectedDurationMs)
    }

    private func correctedDuration(for item: AVPlayerItem, expectedMs: Int64) -> Int64 {
        let ms = item.duration.seconds * 1000
        let rawMs = ms > 0 && ms < Double(Int64.max) ? Int64(ms) : 0
        let duration = PlaybackDuration.resolve(reportedMs: rawMs, expectedMs: expectedMs)
        // End the item at the same boundary as the scrubber so repeat gets a real end event.
        if rawMs > duration {
            let end = CMTime(value: duration, timescale: 1000)
            if item.forwardPlaybackEndTime != end { item.forwardPlaybackEndTime = end }
        } else if rawMs > 0 && item.forwardPlaybackEndTime.isValid {
            item.forwardPlaybackEndTime = .invalid
        }
        return duration
    }

    private func updateNowPlayingMetadata(track: TrackItem) {
        guard podcastID == nil else { return }
        artworkTask?.cancel()
        var info = nowPlayingInfo ?? [:]
        info.removeValue(forKey: MPMediaItemPropertyArtwork)
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        if let album = track.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if let thumbStr = YtmEngine.upscaleThumb(track.thumb, px: 720),
           thumbStr == lastLoadedArtworkUrl, let cached = lastLoadedArtwork {
            info[MPMediaItemPropertyArtwork] = cached
        }
        nowPlayingInfo = info

        if let thumbStr = YtmEngine.upscaleThumb(track.thumb, px: 720),
           thumbStr != lastLoadedArtworkUrl {
            let urls = ArtworkURL.candidates(primary: thumbStr, fallback: track.youtubeThumbnailURL)
            artworkTask = Task { [weak self] in
                guard let img = await ArtworkLoader.shared.image(from: urls, maximumPixels: 720),
                      !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.activePlayer.currentItem != nil else { return }
                    self.lastLoadedArtworkUrl = thumbStr
                    self.lastLoadedArtwork = artwork
                    var latest = self.nowPlayingInfo ?? [:]
                    latest[MPMediaItemPropertyArtwork] = artwork
                    self.nowPlayingInfo = latest
                }
            }
        }
    }

    private func syncNowPlayingTiming(force: Bool) {
        guard let item = activePlayer.currentItem else { return }
        let posSec = CMTimeGetSeconds(activePlayer.currentTime())
        let durMs = effectiveDurationMs(for: item)
        updateNowPlayingPlaybackProgress(
            posSec: posSec,
            durSec: Double(durMs) / 1000.0,
            rate: isPlaying ? desiredRate : 0,
            force: force
        )
    }

    private func updateNowPlayingPlaybackProgress(posSec: Double, durSec: Double, rate: Float, force: Bool = false) {
        guard podcastID == nil, activePlayer.currentItem != nil else { return }
        publishTiming(posSec: posSec, durSec: durSec, rate: rate, force: force)
    }

    private func publishTiming(posSec: Double, durSec: Double, rate: Float, force: Bool) {
        let elapsed = posSec.isFinite ? max(posSec, 0) : 0
        let duration = durSec.isFinite ? max(durSec, 0) : 0
        let position = duration > 0 ? min(elapsed, duration) : elapsed
        let timing = NowPlayingTiming(position: position, duration: duration, rate: rate,
                                     uptime: ProcessInfo.processInfo.systemUptime)
        if !force, let lastNowPlayingTiming, !timing.needsSync(after: lastNowPlayingTiming) { return }
        lastNowPlayingTiming = timing

        var info = nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPMediaItemPropertyPlaybackDuration] = duration > 0 ? duration : nil
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        nowPlayingInfo = info
    }
}

struct NowPlayingTiming {
    let position: Double
    let duration: Double
    let rate: Float
    let uptime: TimeInterval

    func projectedPosition(at now: TimeInterval) -> Double {
        let projected = position + max(0, now - uptime) * Double(rate)
        return duration > 0 ? min(projected, duration) : projected
    }

    func needsSync(after previous: NowPlayingTiming) -> Bool {
        if rate != previous.rate || duration != previous.duration { return true }
        return abs(position - previous.projectedPosition(at: uptime)) > 1.2
    }
}

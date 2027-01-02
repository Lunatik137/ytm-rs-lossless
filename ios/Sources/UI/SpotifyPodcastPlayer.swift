import AVFoundation
import AVKit
import Combine
import SwiftUI

struct SpotifyPodcastPlayer: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @State private var timer: Date?

    var body: some View {
        if let localURL = store.localPodcastFile(for: episode.id),
           store.podcastAudioOnly || !episode.hasVideo {
            SpotifyPodcastLocalPlayback(
                store: store,
                episode: episode,
                localURL: localURL,
                audioOnly: $store.podcastAudioOnly,
                timer: $timer
            ) {
                store.replacePodcastEpisode($0, audioOnly: store.podcastAudioOnly)
            }
            .id("\(store.podcastPlaybackID)-local")
        } else {
            PodcastEpisodePlayback(store: store, episode: episode, audioOnly: $store.podcastAudioOnly, timer: $timer) {
                store.replacePodcastEpisode($0, audioOnly: store.podcastAudioOnly)
            }
            .id(store.podcastPlaybackID)
        }
    }
}

private struct SpotifyPodcastLocalPlayback: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    let localURL: URL
    @Binding var audioOnly: Bool
    @Binding var timer: Date?
    let onNext: (SpotifyPodcastEpisode) -> Void

    @State private var player = AVPlayer()
    @StateObject private var videoOptions = PodcastVideoOptions()
    @State private var muted = false
    @State private var speed: Float = 1
    @State private var durationSec: Double = 0
    @State private var currentSec: Double = 0
    @State private var isPlaying = false

    private func seekPlayback(_ seconds: Double) {
        let target = max(0, seconds.isFinite ? seconds : 0)
        currentSec = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func togglePlayback() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.playImmediately(atRate: speed)
            isPlaying = true
        }
    }

    var body: some View {
        let totalDur = durationSec > 0 ? durationSec : Double(episode.durationMs) / 1_000
        PodcastPlaybackLayout(
            store: store,
            episode: episode,
            canSwitchMode: episode.hasVideo,
            videoOptions: videoOptions,
            audioOnly: $audioOnly,
            muted: $muted,
            clipSource: {
                player.pause()
                isPlaying = false
                return PodcastClipSource(position: currentSec, duration: totalDur, previewURL: localURL, showsVideo: false)
            },
            onNext: onNext,
            hasEmbeddedPlayer: true,
            transcriptPosition: { currentSec },
            playback: {
                PodcastPlaybackSnapshot(position: currentSec, duration: totalDur, playing: isPlaying, ready: true)
            },
            togglePlayback: togglePlayback,
            seek: seekPlayback
        ) { _ in
            AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 0, fallbackIcon: "mic")
        } transport: {
            PodcastTransport(
                position: currentSec,
                duration: totalDur,
                playing: isPlaying,
                ready: true,
                speed: speed,
                setSpeed: { rate in
                    speed = rate
                    if isPlaying { player.playImmediately(atRate: rate) }
                },
                timer: $timer,
                seek: seekPlayback,
                togglePlayback: togglePlayback
            )
        }
        .task(id: localURL) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            let item = AVPlayerItem(url: localURL)
            player.replaceCurrentItem(with: item)
            let startMs = store.spotifyPodcasts.listeningHistory.first { $0.id == episode.id }?.resumePositionMs ?? 0
            if startMs > 0 {
                let sec = Double(startMs) / 1_000
                currentSec = sec
                _ = await player.seek(to: CMTime(seconds: sec, preferredTimescale: 600))
            }
            if let dur = try? await item.asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 {
                durationSec = dur.seconds
            }
            if store.pendingPodcastResume == nil {
                player.playImmediately(atRate: speed)
                isPlaying = true
            }
        }
        .onReceive(Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()) { _ in
            let sec = player.currentTime().seconds
            if sec.isFinite && sec >= 0 { currentSec = sec }
            let playingNow = player.timeControlStatus == .playing
            if isPlaying != playingNow { isPlaying = playingNow }
            let dur = durationSec > 0 ? durationSec : Double(episode.durationMs) / 1_000
            store.updatePodcastTime(episode, position: currentSec, duration: dur, rate: playingNow ? speed : 0)
            let update = PodcastPlaybackProgress(
                positionMs: Int((currentSec * 1_000).rounded()),
                durationMs: Int((dur * 1_000).rounded()),
                paused: !playingNow,
                buffering: false
            )
            store.spotifyPodcasts.recordListening(episode, progress: update)
        }
        .onDisappear {
            player.pause()
            isPlaying = false
        }
        .onChange(of: store.isPlaying) { if $0 { player.pause(); isPlaying = false } }
        .task(id: timer) {
            guard let timer else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, timer.timeIntervalSinceNow)))
                player.pause()
                isPlaying = false
                self.timer = nil
            } catch {}
        }
    }
}

private struct PodcastEpisodePlayback: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @Binding var audioOnly: Bool
    @Binding var timer: Date?
    let onNext: (SpotifyPodcastEpisode) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var controls = PodcastEmbedControls()
    @State private var muted = false
    @State private var reportedAt = ProcessInfo.processInfo.systemUptime
    @State private var liveProgress: PodcastPlaybackProgress?
    @State private var seekGuard: (targetMs: Int, until: TimeInterval)?
    private var progress: PodcastPlaybackProgress? {
        if let saved = store.pendingPodcastResume {
            return PodcastPlaybackProgress(positionMs: saved.resumePositionMs, durationMs: saved.durationMs,
                                           paused: true, buffering: false)
        }
        return liveProgress
    }

    private func seekPlayback(_ seconds: Double) {
        let clampedSeconds = max(0, seconds.isFinite ? seconds : 0)
        if let saved = store.pendingPodcastResume {
            let position = min(Int((clampedSeconds * 1_000).rounded()), saved.durationMs)
            store.pendingPodcastResume = SpotifyPodcastListeningEntry(episode: saved.episode, positionMs: position,
                                                                      durationMs: saved.durationMs)
            let update = PodcastPlaybackProgress(positionMs: position, durationMs: saved.durationMs, paused: true, buffering: false)
            store.spotifyPodcasts.recordListening(episode, progress: update, force: true)
        } else {
            let durationMs = max(liveProgress?.durationMs ?? episode.durationMs, 0)
            let rawMs = Int((clampedSeconds * 1_000).rounded())
            let targetMs = durationMs > 0 ? min(rawMs, durationMs) : rawMs
            let now = ProcessInfo.processInfo.systemUptime
            seekGuard = (targetMs, now + 2.5)
            reportedAt = now
            if let current = liveProgress {
                liveProgress = PodcastPlaybackProgress(positionMs: targetMs, durationMs: max(current.durationMs, durationMs),
                                                       paused: current.paused, buffering: current.buffering)
            }
            controls.seek(to: Int(clampedSeconds.rounded()))
        }
    }

    private func togglePlayback() {
        if store.pendingPodcastResume != nil {
            store.pendingPodcastResume = nil
        } else if controls.videoFailed {
            controls.retryVideo()
        } else {
            controls.setPlaying(progress?.paused ?? true)
        }
    }

    var body: some View {
        let showsVideo = episode.hasVideo && !audioOnly
        PodcastPlaybackLayout(
            store: store, episode: episode, canSwitchMode: episode.hasVideo, videoOptions: controls.videoOptions, audioOnly: $audioOnly, muted: $muted,
            clipSource: {
                controls.setPlaying(false)
                return PodcastClipSource(position: Double(progress?.positionMs ?? 0) / 1_000,
                                         duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                                         previewURL: nil, showsVideo: showsVideo)
            },
            onNext: onNext, hasEmbeddedPlayer: true,
            enterPiP: { controls.requestPictureInPicture(manual: true) },
            transcriptControls: controls,
            transcriptPosition: {
                progress?.estimatedPosition(after: controls.intermission ? 0 : ProcessInfo.processInfo.systemUptime - reportedAt) ?? 0
            },
            playback: {
                PodcastPlaybackSnapshot(position: Double(progress?.positionMs ?? 0) / 1_000,
                                        duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                                        playing: progress?.paused == false,
                                        ready: store.pendingPodcastResume != nil || controls.videoFailed || controls.readyVideoMode == showsVideo)
            },
            togglePlayback: togglePlayback,
            seek: seekPlayback
        ) { shortsVisible in
            let start = store.spotifyPodcasts.listeningHistory.first { $0.id == episode.id }?.resumePositionMs ?? 0
            ZStack {
                if store.pendingPodcastResume != nil {
                    AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork, cornerRadius: 0, fallbackIcon: "mic",
                                     fallbackURLString: episode.show?.artwork ?? episode.artwork)
                } else {
                    SpotifyPodcastEmbed(episode: episode, preferVideo: showsVideo,
                                        playingAllowed: !shortsVisible && store.podcastShorts == nil,
                                        startPositionMs: start, allowsPictureInPicture: showsVideo,
                                        automaticPictureInPicture: showsVideo, backgroundAudioEnabled: !showsVideo,
                                        muted: showsVideo && muted, controls: controls, supportsVideoSettings: true,
                                        onCaptions: { cues in
                        store.spotifyPodcasts.cacheTranscript(cues, for: episode.id)
                    }) { update in
                        guard store.podcastPlaybackEpisode?.id == episode.id else { return }
                        if controls.activeVideo == nil, !shortsVisible, store.podcastShorts == nil,
                           controls.backgroundAudio.shouldResume(update, at: ProcessInfo.processInfo.systemUptime) {
                            controls.continueAudio()
                            controls.setPlaying(true)
                        }
                        let now = ProcessInfo.processInfo.systemUptime
                        if let activeGuard = seekGuard {
                            if abs(update.positionMs - activeGuard.targetMs) <= 2_500 || now >= activeGuard.until {
                                seekGuard = nil
                            } else {
                                return
                            }
                        }
                        let previous = liveProgress
                        reportedAt = now
                        liveProgress = update
                        store.updatePodcastTime(episode, position: Double(update.positionMs) / 1_000,
                                                duration: Double(update.durationMs) / 1_000,
                                                rate: update.paused || update.buffering ? 0 : 1)
                        let wasLatest = store.spotifyPodcasts.listeningHistory.first?.id == episode.id
                        store.spotifyPodcasts.recordListening(episode, progress: update)
                        if !wasLatest || previous?.paused != false || update.paused || previous?.buffering == true {
                            store.savePodcastBookmark(episode)
                        }
                        if (scenePhase == .active || !showsVideo || controls.activeVideo != nil), !shortsVisible, store.podcastShorts == nil,
                           previous?.paused == false, (episode.durationMs > 0 || store.mixedPlaylist != nil),
                           update.finishedEpisode(expectedDurationMs: episode.durationMs, previous: previous) {
                            if store.mixedPlaylist != nil {
                                store.nextTrack()
                            } else if let next = store.spotifyPodcasts.playbackQueue.upcoming.first,
                                      let selected = store.spotifyPodcasts.takePlaybackEpisode(next.id) {
                                onNext(selected)
                            }
                        }
                    }
                    .opacity((!showsVideo && controls.activeVideo == nil) || (showsVideo && controls.readyVideoMode == true) ? 1 : 0)
                    if showsVideo, let native = controls.activeVideo {
                        PodcastVideoSurface(player: native.player, gravity: .resizeAspect,
                                            allowsPictureInPicture: !shortsVisible && store.podcastShorts == nil,
                                            pipHandle: native.pip)
                            .allowsHitTesting(false)
                    } else if !showsVideo && controls.activeVideo != nil {
                        AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 0, fallbackIcon: "mic",
                                         fallbackURLString: episode.videoArtwork)
                    }
                }

                if store.pendingPodcastResume == nil && showsVideo && controls.readyVideoMode != true {
                    ZStack {
                        if let art = episode.videoArtwork ?? episode.artwork {
                            AsyncArtworkView(urlString: art, cornerRadius: 0, fallbackIcon: "video")
                        } else {
                            Color.black
                        }
                        if controls.videoFailed {
                            Label("Chạm để thử lại", systemImage: "arrow.clockwise")
                                .padding(10).background(.black.opacity(0.7), in: Capsule())
                        } else {
                            ProgressView().tint(.white).accessibilityLabel("Đang tải video")
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
        } transport: {
            PodcastTransport(
                position: Double(progress?.positionMs ?? 0) / 1_000,
                duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                playing: progress?.paused == false,
                ready: store.pendingPodcastResume != nil || controls.readyVideoMode == showsVideo,
                timer: $timer,
                seek: seekPlayback,
                togglePlayback: togglePlayback
            )
        }
        .onChange(of: audioOnly) { _ in
            controls.backgroundAudio.cancel()
            store.savePodcastBookmark(episode)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
            controls.backgroundAudio.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
            if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                controls.backgroundAudio.cancel()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            guard showsVideo, progress?.canStartAutomaticPiP != false,
                  store.podcastShorts == nil, store.pendingPodcastResume == nil,
                  store.podcastPlaybackEpisode?.id == episode.id else { return }
            controls.requestPictureInPicture()
        }
        .onChange(of: scenePhase) { phase in
            // WebKit may suspend the embed before the background phase arrives.
            if phase != .active, showsVideo, store.podcastShorts == nil,
               store.pendingPodcastResume == nil, store.podcastPlaybackEpisode?.id == episode.id {
                controls.requestPictureInPicture()
            }
            let now = ProcessInfo.processInfo.systemUptime
            if phase == .active || controls.activeVideo != nil || store.podcastShorts != nil {
                controls.backgroundAudio.cancel()
            } else if phase == .inactive {
                controls.backgroundAudio.prepare(progress, at: now)
                if progress?.paused == false { controls.continueAudio() }
            } else if phase == .background, let progress {
                if controls.backgroundAudio.shouldResume(progress, at: now) {
                    controls.continueAudio()
                    controls.setPlaying(true)
                } else if !progress.paused {
                    controls.continueAudio()
                }
            }
            guard phase != .active, let update = liveProgress, update.positionMs > 0,
                  store.podcastPlaybackEpisode?.id == episode.id else { return }
            store.spotifyPodcasts.recordListening(episode, progress: update, force: true)
            store.savePodcastBookmark(episode)
        }
        .onChange(of: store.podcastMinimized) { _ in
            controls.preservePlayback(progress: progress)
        }
        .onChange(of: store.isPlaying) { if $0 { controls.setPlaying(false) } }
        .task(id: timer) {
            guard let timer else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, timer.timeIntervalSinceNow)))
                controls.setPlaying(false)
                self.timer = nil
            } catch {}
        }
    }
}

private enum PodcastPlaybackTab: String, CaseIterable {
    case player = "TRÌNH PHÁT"
    case next = "TIẾP THEO"
    case transcript = "LỜI PODCAST"
}

struct PodcastPlaybackLayout<Media: View, Transport: View>: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    let canSwitchMode: Bool
    @ObservedObject var videoOptions: PodcastVideoOptions
    @Binding var audioOnly: Bool
    @Binding var muted: Bool
    var onFullEpisode: (() -> Void)?
    let clipSource: () -> PodcastClipSource
    let onNext: (SpotifyPodcastEpisode) -> Void
    var hasEmbeddedPlayer = false
    var enterPiP: (() -> Void)?
    var transcriptControls: PodcastEmbedControls?
    var transcriptPosition: (() -> Double)?
    var transcriptPreview: URL?
    var caption = ""
    let playback: () -> PodcastPlaybackSnapshot
    let togglePlayback: () -> Void
    let seek: (Double) -> Void
    @ViewBuilder let media: (Bool) -> Media
    @ViewBuilder let transport: () -> Transport

    private var minimized: Bool { store.podcastMinimized }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var navigationSelection
    @State private var choosingPlaylist = false
    @State private var showingQueue = false
    @State private var relatedShorts: PodcastShortsSelection?
    @State private var shortsDestination: SpotifyPodcastShorts.Destination?
    @State private var clip: PodcastClipSource?
    @State private var clipUnavailable = false
    @State private var pageMotion = PlayerPageMotion()
    @State private var playerAtTop = true
    @State private var exclusions = PodcastSwipeExclusions.Storage()
    @State private var dismissMotion = PlayerPageMotion()
    @GestureState private var dismissActive = false
    @State private var swipeMode: PlayerSurfaceSwipe?
    @State private var selectedTab = PodcastPlaybackTab.player
    @State private var showCompactPlayer = false
    @State private var scrollToTopToken = 0
    @State private var showEmbedControls = false
    @State private var videoMode: VideoDisplayMode = .inline
    private var videoFullscreen: Bool { videoMode != .inline }
    @State private var subtitlesEnabled = false
    @State private var showingVideoSettings = false
    @State private var selectedCaptions: [PodcastPreviewCue] = []
    @State private var syncRevision = 0
    @State private var latestPosition: Double?
    private struct SyncRequest: Equatable {
        let episode: String
        let revision: Int
        let seek: Int
        let interval: Double
    }

    private var syncRequest: SyncRequest? {
        let snapshot = playback()
        let activeForTab = selectedTab == .transcript && transcript.needsSpokenText
        let activeForSubs = subtitlesEnabled && videoOptions.language.isEmpty
        let canRunNow = snapshot.playing || (activeForTab && transcript.cues.isEmpty && transcript.hasPublisherAudio)
        guard (activeForTab || activeForSubs), canRunNow,
              snapshot.position.isFinite, snapshot.position >= transcript.checkAfter,
              transcriptControls?.intermission != true, !transcript.loading, transcript.canSync(episode.id),
              transcriptPreview == nil, PodcastPreviewTranscription.canTranscribe else { return nil }
        return SyncRequest(episode: episode.id, revision: transcript.revision, seek: syncRevision,
                           interval: transcript.checkAfter)
    }
    @State private var subtitleNotice = ""
    @State private var toolsVisible = false
    @State private var interaction = 0
    @State private var feedback: String?
    private var voiceOver: Bool { UIAccessibility.isVoiceOverRunning }
    @StateObject private var transcript = PodcastPlaybackTranscript()
    @StateObject private var remote = PodcastRemoteSession()

    @State private var coverPalette: ArtworkPalette?
    private var coverURL: String? { episode.show?.artwork ?? episode.artwork }
    private var palette: ArtworkPalette {
        if store.settings.dynamicColor, let coverPalette { return coverPalette }
        return .base(platform: .SPOTIFY, preset: store.settings.themePreset)
    }
    private var cardColor: Color { palette.primary.opacity(0.72) }
    private var showCover: Bool { audioOnly || !episode.hasVideo }

    var body: some View {
        GeometryReader { bounds in
            VStack(spacing: 0) {
                if !videoFullscreen && !minimized {
                    let showingCompactBar = selectedTab == .player && showCompactPlayer
                    ZStack {
                        if showingCompactBar {
                            compactPlayer {
                                scrollToTopToken &+= 1
                            }
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                        } else {
                            header.padding(.horizontal, 16).padding(.vertical, 6)
                                .transition(reduceMotion ? .identity : .opacity)
                        }
                    }
                    .frame(height: 58)
                    .clipped()
                    .contentShape(Rectangle())
                    .simultaneousGesture(dismissSwipe(alwaysAllow: true))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showingCompactBar)
                }
                HStack(spacing: 0) {
                    pages(fullSize: bounds.size)
                        .frame(width: minimized ? (showCover ? 46 : 82) : nil, height: minimized ? 46 : nil)
                        .clipShape(RoundedRectangle(cornerRadius: minimized ? 8 : 0))
                        .padding(.leading, minimized ? 10 : 0)
                        .overlay {
                            if minimized {
                                Button { store.podcastMinimized = false } label: {
                                    Color.clear.contentShape(Rectangle())
                                }
                                .accessibilityLabel("Mở trình phát podcast")
                            }
                        }
                    if minimized { miniControls }
                }
                .padding(.bottom, minimized ? 2.5 : 0)
                .overlay(alignment: .bottom) {
                    if minimized {
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            MiniPlayerProgress(fraction: playback().fraction, accent: palette.accent)
                        }
                        .frame(height: 2.5)
                    }
                }
                .simultaneousGesture(miniSwipe, including: minimized ? .all : .subviews)
                if !videoFullscreen && !minimized { tabs }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(pageSwipe(width: bounds.size.width))
            .onPreferenceChange(PodcastSwipeExclusions.self) {
                exclusions.frames = $0
            }
        }
        .background {
            if minimized {
                Color.clear.modifier(MiniPlayerSurface(glassEnabled: store.settings.liquidGlass, palette: palette))
            } else if videoFullscreen {
                Color.black.ignoresSafeArea()
            } else {
                KawarpMeshBackground(palette: palette, animate: store.settings.kawarpMesh && !reduceMotion)
                    .ignoresSafeArea()
            }
        }
        .modifier(PodcastDismissOffset(motion: dismissMotion))
        .task(id: episode.id) {
            guard hasEmbeddedPlayer, transcriptPreview == nil else { return }
            await transcript.load(for: episode, podcasts: store.spotifyPodcasts)
        }
        .onReceive(store.spotifyPodcasts.transcriptReconnected) { _ in
            guard transcript.loading || (transcript.canSync(episode.id) &&
                  (transcript.failure != nil || transcript.usingSpeech || transcript.missingSpeech(at: playback().position))) else { return }
            Task { await transcript.load(for: episode, podcasts: store.spotifyPodcasts, previewURL: transcriptPreview, force: true) }
        }
        .onReceive(store.spotifyPodcasts.transcriptUpdates) { update in
            guard hasEmbeddedPlayer, update.id == episode.id else { return }
            if videoOptions.language.isEmpty { subtitleNotice = "" }
            transcript.alignWithEmbeddedCaptions(update.cues)
            if !transcript.loading { transcript.receive(update.cues, for: episode, preview: false) }
        }
        .onChange(of: playback().position) { [previous = playback().position] now in
            latestPosition = now
            if abs(now - previous) > 3 || (transcript.missingSpeech(at: now) && !transcript.missingSpeech(at: previous)) {
                transcript.recheck()
                syncRevision &+= 1
            }
        }
        .onChange(of: transcriptControls?.intermission) { active in
            if active == false { transcript.recheck(); syncRevision &+= 1 }
        }
        .onChange(of: selectedTab) { tab in
            let state = playback()
            if state.playing, state.position.isFinite, state.duration.isFinite {
                transcriptControls?.preservePlayback(progress: PodcastPlaybackProgress(
                    positionMs: Int((state.position * 1_000).rounded()),
                    durationMs: Int((state.duration * 1_000).rounded()),
                    paused: false,
                    buffering: false
                ))
            }
            if tab == .transcript, transcript.alignment.points.isEmpty {
                transcript.recheck()
                syncRevision &+= 1
            }
        }
        .task(id: syncRequest) {
            guard syncRequest != nil else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            let position = transcriptPosition?() ?? playback().position
            if transcript.usingSpeech || transcript.cues.isEmpty || transcript.missingSpeech(at: position) {
                await transcript.recognize(episode, at: position, controls: transcriptControls)
                return
            }
            await transcript.align(at: transcriptPosition?() ?? playback().position,
                                   controls: transcriptControls,
                                   now: { latestPosition ?? playback().position })
        }
        .onChange(of: dismissActive) { active in
            if !active && swipeMode != nil {
                swipeMode = nil
                withAnimation(PodcastDismissOffset.animation) { dismissMotion.reset() }
            }
        }
        .task(id: store.settings.dynamicColor ? coverURL : nil) {
            coverPalette = nil
            guard store.settings.dynamicColor else { return }
            let candidates = ArtworkURL.candidates(primary: coverURL, fallback: episode.artwork)
            let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 128)
            guard !Task.isCancelled else { return }
            coverPalette = image.flatMap { ArtworkPalette.extract(from: $0) }
        }
        .onAppear {
            remote.setPlaying = { [playback, togglePlayback] desired in
                if desired == nil || desired != playback().playing { togglePlayback() }
            }
            remote.seek = { [playback, seek] seconds in
                if let target = playback().seekTarget(seconds) { seek(target) }
            }
            remote.skip = { [weak store, playback, seek] offset in
                if let store, store.mixedPlaylist != nil {
                    if offset > 0 { store.nextTrack() }
                    else { store.prevTrack() }
                    return
                }
                let state = playback()
                if let target = state.seekTarget(state.position + offset) { seek(target) }
            }
            store.connectPodcastRemote(remote, episode: episode)
            if let saved = store.pendingPodcastResume {
                store.updatePodcastTime(episode, position: Double(saved.resumePositionMs) / 1_000,
                                        duration: Double(saved.durationMs) / 1_000, rate: 0)
            }
        }
        .statusBarHidden(videoMode == .landscapeFullscreen)
        .preferredColorScheme(.dark)
        .tint(.white)
        .buttonStyle(.plain)
        .task(id: episode.id) {
            if store.spotifyPodcasts.playbackQueueOffset == 0 {
                await store.spotifyPodcasts.loadPlaybackQueue()
            }
        }
        .fullScreenCover(item: $relatedShorts, onDismiss: finishShorts) { selection in
            SpotifyPodcastShorts(store: store, selection: selection) { destination in
                shortsDestination = destination
                relatedShorts = nil
            }
        }
        .sheet(isPresented: $showingVideoSettings, onDismiss: revealTools) {
            PodcastVideoSettings(options: videoOptions, embed: transcriptControls, enabled: $subtitlesEnabled)
        }
        .sheet(isPresented: $showingQueue) {
            PodcastQueueSheet(store: store, podcasts: store.spotifyPodcasts, current: episode, palette: palette) { item in
                showingQueue = false
                store.playQueuedPodcast(item.id, from: episode.id, audioOnly: audioOnly)
            }
        }
        .sheet(isPresented: Binding(get: { clip != nil }, set: { if !$0 { clip = nil } })) {
            if let clip {
                PodcastClipEditor(episode: episode, source: clip)
            }
        }
        .alert("Chưa thể tạo clip", isPresented: $clipUnavailable) {
            Button("Đóng", role: .cancel) {}
        } message: {
            Text("Hãy chờ trình phát tải thời lượng của tập.")
        }
        .sheet(isPresented: $choosingPlaylist) {
            PodcastSaveSheet(store: store, episode: episode)
        }
        .onChange(of: minimized) { small in
            if small {
                pageMotion.reset()
                showEmbedControls = false
                videoMode = .inline
            }
        }
        .onChange(of: audioOnly) { isAudio in
            showEmbedControls = false
            if isAudio { videoMode = .inline }
        }
        .onChange(of: videoMode) { mode in
            PodcastOrientationController.setLandscape(mode == .landscapeFullscreen)
        }
        .onDisappear {
            if videoMode != .inline {
                videoMode = .inline
                PodcastOrientationController.setLandscape(false)
            }
        }
    }

    private var visibleTab: PodcastPlaybackTab { minimized || videoFullscreen ? .player : selectedTab }

    private func pages(fullSize: CGSize) -> some View {
        GeometryReader { bounds in
            ZStack {
                playerPage(fullSize: fullSize)
                    .modifier(pagePosition(.player, width: bounds.size.width))
                if !minimized && !videoFullscreen {
                    PodcastQueueContent(store: store, podcasts: store.spotifyPodcasts, current: episode, palette: palette,
                                        isVisible: selectedTab == .next) { item in
                        store.playQueuedPodcast(item.id, from: episode.id, audioOnly: audioOnly)
                    }
                    .modifier(pagePosition(.next, width: bounds.size.width))
                    if selectedTab != .player {
                        TimelineView(.animation(minimumInterval: 0.05, paused: selectedTab != .transcript)) { _ in
                            PodcastTranscriptPage(
                                episode: episode, podcasts: store.spotifyPodcasts, state: transcript,
                                store: store, accent: palette.accent, caption: caption, followsPlayback: selectedTab == .transcript,
                                position: transcriptPosition?() ?? playback().position,
                                seek: seek, previewURL: transcriptPreview, loadOnSelection: selectedTab == .transcript && (!hasEmbeddedPlayer || transcriptPreview != nil)
                            )
                        }
                        .modifier(pagePosition(.transcript, width: bounds.size.width))
                    }
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .clipped()
        }
    }

    private func pagePosition(_ tab: PodcastPlaybackTab, width: CGFloat) -> some ViewModifier {
        let tabs = PodcastPlaybackTab.allCases
        let distance = (tabs.firstIndex(of: tab) ?? 0) - (tabs.firstIndex(of: visibleTab) ?? 0)
        return PodcastPagePosition(motion: pageMotion, offset: CGFloat(distance) * width,
                                   visible: tab == visibleTab, interactive: !minimized, reduceMotion: reduceMotion)
    }

    private func pageSwipe(width: CGFloat) -> PlayerPagePan {
        PlayerPagePan(excludesPoint: { point in
            minimized || videoFullscreen || (selectedTab == .player && exclusions.frames.contains(point))
        }, changed: { translation in
            guard !reduceMotion, !minimized, !videoFullscreen else { return }
            let edge = (selectedTab == .player && translation > 0) || (selectedTab == .transcript && translation < 0)
            pageMotion.track(NowPlayingPageSwipe.offset(translation, width: width, atBoundary: edge))
        }, ended: { translation, projected in
            let tabs = PodcastPlaybackTab.allCases
            guard !minimized, !videoFullscreen, let index = tabs.firstIndex(of: selectedTab) else {
                pageMotion.reset()
                return
            }
            if NowPlayingPageSwipe.minimizesPlayer(from: index, width: width,
                                                     translation: translation, projected: projected) {
                pageMotion.reset()
                store.podcastMinimized = true
                return
            }
            let target = NowPlayingPageSwipe.targetIndex(from: index, count: tabs.count, width: width,
                                                        translation: translation, projected: projected)
            selectTab(tabs[target])
        }, cancelled: { selectTab(selectedTab) })
    }

    private func selectTab(_ tab: PodcastPlaybackTab) {
        let spring = tab == selectedTab ? Animation.spring(response: 0.29, dampingFraction: 0.96)
                                      : Animation.spring(response: 0.27, dampingFraction: 1)
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : spring) {
            selectedTab = tab
            pageMotion.reset()
        }
    }

    private func dismissSwipe(alwaysAllow: Bool) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($dismissActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !minimized, !videoFullscreen else { return }
                if !alwaysAllow && swipeMode == nil {
                    guard selectedTab == .player, playerAtTop else { return }
                    if exclusions.frames.contains(value.startLocation) { return }
                }
                let canDismiss = alwaysAllow || (selectedTab == .player && playerAtTop)
                let direction = PlayerSurfaceSwipe.podcastDirection(locked: swipeMode, translation: value.translation,
                                                                    atTop: canDismiss)
                if direction != swipeMode { swipeMode = direction }
                if direction == .dismiss && !reduceMotion {
                    dismissMotion.track(max(0, value.translation.height))
                }
            }
            .onEnded { value in
                defer { swipeMode = nil }
                guard swipeMode == .dismiss else { return }
                let collapse = !minimized && !videoFullscreen &&
                    PlayerSurfaceSwipe.shouldDismiss(distance: value.translation.height,
                                                     projected: value.predictedEndTranslation.height)
                if collapse {
                    // The container animates both changes in the same transaction.
                    store.podcastMinimized = true
                    dismissMotion.reset()
                } else {
                    withAnimation(PodcastDismissOffset.animation) { dismissMotion.reset() }
                }
            }
    }

    private func playerPage(fullSize: CGSize) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    playerMedia(fullSize: fullSize)
                        .id("podcastPlayerTop")
                        .background {
                            GeometryReader { proxy in
                                Color.clear
                                    .preference(key: PodcastAtTopKey.self,
                                                value: proxy.frame(in: .named("podcastPlayerScroll")).minY >= -1)
                                    .preference(key: PodcastCompactPlayerKey.self,
                                    value: proxy.frame(in: .named("podcastPlayerScroll")).maxY <= 0)
                            }
                        }
                    if !videoFullscreen && !minimized {
                        VStack(alignment: .leading, spacing: showCover ? 24 : 18) {
                            if canSwitchMode { modeButton }
                            metadata
                            transport()
                            actions
                            PodcastPlaybackDetails(
                                podcasts: store.spotifyPodcasts, episode: episode, transcript: transcript,
                                caption: caption, cardColor: cardColor, accent: palette.accent, settings: store.settings,
                                readPosition: { transcriptPosition?() ?? playback().position },
                                onSave: { choosingPlaylist = true }, onTranscript: { selectTab(.transcript) },
                                onShow: { show in
                                    store.podcastMinimized = true
                                    store.openPodcastShow(show)
                                },
                                onShorts: { selection in
                                    if playback().playing { togglePlayback() }
                                    PodcastShortsSelection.present { relatedShorts = selection }
                                }
                            )
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, showCover ? 24 : 18)
                        .padding(.bottom, 26)
                    }
                }
                .frame(maxWidth: videoFullscreen ? .infinity : 760)
                .frame(maxWidth: .infinity)
                .background(DisableScrollBounce())
            }
            .scrollDisabled(videoFullscreen || minimized || swipeMode == .dismiss)
            .simultaneousGesture(dismissSwipe(alwaysAllow: false))
            .coordinateSpace(name: "podcastPlayerScroll")
            .onPreferenceChange(PodcastAtTopKey.self) { playerAtTop = $0 }
            .onChange(of: minimized) { small in
                if small && !playerAtTop { reader.scrollTo("podcastPlayerTop", anchor: .top) }
            }
            .onChange(of: scrollToTopToken) { _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.26)) {
                    reader.scrollTo("podcastPlayerTop", anchor: .top)
                }
            }
            .onPreferenceChange(PodcastCompactPlayerKey.self) { hidden in
                if showCompactPlayer != hidden {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showCompactPlayer = hidden
                    }
                }
            }
            .clipped()
        }

    }

    private func playerMedia(fullSize: CGSize) -> some View {
        Group {
            if videoFullscreen && !showCover {
                Color.black
                    .frame(width: fullSize.width, height: fullSize.height)
            } else {
                Color.black.aspectRatio(showCover ? 1 : 16.0 / 9, contentMode: .fit)
            }
        }
        .overlay {
            media(relatedShorts != nil)
                .frame(width: minimized ? 400 : nil, height: minimized ? (showCover ? 400 : 224) : nil)
                .scaleEffect(minimized ? (showCover ? 0.115 : 0.205) : 1)
                .allowsHitTesting(showCover && showEmbedControls)
                .accessibilityHidden(!showCover || !showEmbedControls)
            if showCover && (!showEmbedControls || minimized) {
                AsyncArtworkView(urlString: coverURL,
                                 cornerRadius: minimized ? 8 : 17, fallbackIcon: "headphones", fallbackURLString: episode.artwork)
                    .background(Color.black)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !minimized && showCover && hasEmbeddedPlayer {
                Button { showEmbedControls.toggle() } label: {
                    Image(systemName: showEmbedControls ? "photo" : "slider.horizontal.3")
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.75), in: Circle())
                }
                .accessibilityLabel(showEmbedControls ? "Hiện ảnh bìa" : "Mở điều khiển Spotify")
                .padding(10)
            } else if !minimized && !showCover {
                videoOverlay
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: showCover ? (minimized ? 8 : 17) : 0))
        .padding(.horizontal, showCover ? (minimized ? 0 : 20) : 0)
        .padding(.top, showCover ? (minimized ? 0 : 16) : 0)
    }

    private var videoFade: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.2)
    }

    private func revealTools() {
        withAnimation(videoFade) { toolsVisible = true }
        interaction &+= 1
    }

    private var videoOverlay: some View {
        let visible = toolsVisible || voiceOver
        return ZStack {
            if toolsVisible {
                Color.black.opacity(0.14)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
            // Tap anywhere outside buttons: only show/hide the toolbar overlay (never pause/play video)
            Button {
                if toolsVisible {
                    withAnimation(videoFade) { toolsVisible = false }
                } else {
                    revealTools()
                }
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .accessibilityLabel(visible ? "Ẩn điều khiển video" : "Hiện điều khiển video")

            if subtitlesEnabled && transcriptControls?.intermission != true {
                VStack {
                    Spacer()
                    if !subtitleNotice.isEmpty {
                        PodcastCaptionOverlay(text: subtitleNotice)
                    } else if hasEmbeddedPlayer || (caption.isEmpty && videoOptions.language.isEmpty) {
                        TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                            let position = transcriptPosition?() ?? playback().position
                            if !videoOptions.language.isEmpty && hasEmbeddedPlayer {
                                PodcastCaptionOverlay(text: PodcastPreviewCue.text(at: position, in: selectedCaptions))
                            } else {
                                PodcastCaptionOverlay(text: PodcastPreviewCue.text(at: transcript.correctedTime(position), in: transcript.cues))
                            }
                        }
                    } else {
                        PodcastCaptionOverlay(text: caption)
                    }
                }
                .padding(.horizontal, videoFullscreen ? 32 : 12)
                .padding(.bottom, visible ? (videoFullscreen ? 96 : 54) : 14)
                .allowsHitTesting(false)
            }

            if visible {
                if videoMode == .landscapeFullscreen {
                    landscapeFullscreenOverlay
                        .transition(.opacity)
                } else if videoMode == .portraitFullscreen {
                    portraitFullscreenOverlay
                        .transition(.opacity)
                } else {
                    ZStack {
                        TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                            let snapshot = playback()
                            Button {
                                revealTools()
                                togglePlayback()
                            } label: {
                                Image(systemName: snapshot.playing ? "pause.fill" : "play.fill")
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 52, height: 52)
                                    .background(.black.opacity(0.55), in: Circle())
                                    .contentShape(Circle())
                            }
                            .disabled(!snapshot.ready)
                            .accessibilityLabel(snapshot.playing ? "Tạm dừng" : "Phát")
                        }

                        VStack {
                            HStack(spacing: 4) {
                                Spacer()
                                Button {
                                    revealTools()
                                    subtitlesEnabled.toggle()
                                } label: {
                                    videoIcon(subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble")
                                }
                                .accessibilityLabel(subtitlesEnabled ? "Tắt phụ đề" : "Bật phụ đề")
                                Button {
                                    revealTools()
                                    showingVideoSettings = true
                                } label: {
                                    videoIcon("gearshape")
                                }
                                .accessibilityLabel("Cài đặt video")
                                if let enterPiP, AVPictureInPictureController.isPictureInPictureSupported() {
                                    Button { revealTools(); enterPiP() } label: { videoIcon("pip.enter") }
                                        .accessibilityLabel("Hình trong hình")
                                }
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Spacer()
                                Button { revealTools(); muted.toggle() } label: {
                                    videoIcon(muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                }
                                .accessibilityLabel(muted ? "Bật tiếng video" : "Tắt tiếng video")
                                Button {
                                    revealTools()
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                        videoMode = .portraitFullscreen
                                    }
                                } label: {
                                    videoIcon("viewfinder")
                                }
                                .accessibilityLabel("Phóng to dọc")
                                Button {
                                    revealTools()
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                        videoMode = .landscapeFullscreen
                                    }
                                } label: {
                                    videoIcon("arrow.up.left.and.arrow.down.right")
                                }
                                .accessibilityLabel("Phóng to xoay ngang")
                            }
                        }
                        .padding(.trailing, 8)
                        .padding(.top, 6)
                        .padding(.bottom, 6)
                    }
                    .transition(.opacity)
                }
            }
        }
        .onDisappear {
            toolsVisible = false
            feedback = nil
        }
        .task(id: interaction) {
            guard toolsVisible else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            withAnimation(videoFade) { toolsVisible = false }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            feedback = nil
        }
        .task(id: subtitlesEnabled ? videoOptions.language : nil) {
            await loadCaptions()
        }
    }

    private func loadCaptions() async {
        subtitleNotice = ""
        selectedCaptions = []
        guard subtitlesEnabled else { return }
        if !videoOptions.language.isEmpty {
            guard hasEmbeddedPlayer else { return }
            subtitleNotice = "Đang tải phụ đề…"
            do {
                let lines = try await videoOptions.manifest.cues(for: videoOptions.language)
                guard !Task.isCancelled else { return }
                selectedCaptions = lines
                subtitleNotice = ""
            } catch {
                guard !Task.isCancelled else { return }
                subtitleNotice = "Không tải được phụ đề đã chọn"
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                videoOptions.selectLanguage("")
            }
            return
        }
        guard transcript.cues.isEmpty, hasEmbeddedPlayer || caption.isEmpty else { return }
        subtitleNotice = "Đang tải phụ đề…"
        if hasEmbeddedPlayer, let code = videoOptions.manifest.preferredSubtitle(),
           let lines = try? await videoOptions.manifest.cues(for: code), !Task.isCancelled {
            transcript.receive(lines, for: episode, preview: false)
        }
        guard !Task.isCancelled else { return }
        if !transcript.loading {
            await transcript.load(for: episode, podcasts: store.spotifyPodcasts, previewURL: transcriptPreview)
        }
        guard !Task.isCancelled else { return }
        subtitleNotice = ""
        if !hasEmbeddedPlayer && !transcript.loading && transcript.cues.isEmpty && caption.isEmpty {
            subtitleNotice = transcript.failure ?? "Chưa có phụ đề cho tập này"
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if !transcript.loading && transcript.cues.isEmpty && caption.isEmpty { subtitlesEnabled = false }
        }
    }

    private func videoIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(.black.opacity(0.68), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var landscapeFullscreenOverlay: some View {
        let showTitle = episode.show?.title ?? "Podcast"
        return ZStack {
            Color.black.opacity(0.36)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Top bar: Show title + existing video toolbar icons
                HStack(spacing: 8) {
                    Text(showTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    HStack(spacing: 4) {
                        Button {
                            revealTools()
                            subtitlesEnabled.toggle()
                        } label: {
                            videoIcon(subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble")
                        }
                        .accessibilityLabel(subtitlesEnabled ? "Tắt phụ đề" : "Bật phụ đề")

                        Button {
                            revealTools()
                            showingVideoSettings = true
                        } label: {
                            videoIcon("gearshape")
                        }
                        .accessibilityLabel("Cài đặt video")

                        if let enterPiP, AVPictureInPictureController.isPictureInPictureSupported() {
                            Button { revealTools(); enterPiP() } label: { videoIcon("pip.enter") }
                                .accessibilityLabel("Hình trong hình")
                        }

                        Button { revealTools(); muted.toggle() } label: {
                            videoIcon(muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }
                        .accessibilityLabel(muted ? "Bật tiếng video" : "Tắt tiếng video")
                    }
                }
                .padding(.top, 12)

                Spacer()

                // Center transport controls: -15s, Play/Pause, +15s
                TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                    let snapshot = playback()
                    HStack(spacing: 56) {
                        Button {
                            revealTools()
                            seek(max(0, snapshot.position - 15))
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 32, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)
                        .accessibilityLabel("Lùi 15 giây")

                        Button {
                            revealTools()
                            togglePlayback()
                        } label: {
                            Image(systemName: snapshot.playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 44, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 68, height: 68)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)
                        .accessibilityLabel(snapshot.playing ? "Tạm dừng" : "Phát")

                        Button {
                            revealTools()
                            let target = snapshot.duration > 0
                                ? min(snapshot.duration, snapshot.position + 15)
                                : snapshot.position + 15
                            seek(target)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 32, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)
                        .accessibilityLabel("Tiến 15 giây")
                    }
                }

                Spacer()

                // Bottom bar: Episode title • Show name + exit fullscreen + scrubber
                VStack(spacing: 6) {
                    HStack(alignment: .center, spacing: 10) {
                        (
                            Text(episode.title)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                            + Text(" • \(showTitle)")
                                .font(.system(size: 14, weight: .regular))
                                .foregroundColor(.white.opacity(0.82))
                        )
                        .lineLimit(1)
                        Spacer()
                        Button {
                            toolsVisible = false
                            PodcastOrientationController.setLandscape(false)
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                videoMode = .inline
                            }
                        } label: {
                            videoIcon("arrow.down.right.and.arrow.up.left")
                        }
                        .accessibilityLabel("Thu nhỏ video")
                    }

                    TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                        let snapshot = playback()
                        let dur = max(snapshot.duration, 1)
                        let pos = min(max(snapshot.position, 0), dur)
                        VStack(spacing: 2) {
                            Slider(value: Binding(
                                get: { pos },
                                set: { newVal in
                                    revealTools()
                                    seek(min(max(newVal, 0), dur))
                                }
                            ), in: 0...dur)
                            .tint(.white)
                            .disabled(!snapshot.ready || snapshot.duration <= 0)

                            HStack {
                                Text(podcastTime(pos))
                                Spacer()
                                Text("-\(podcastTime(max(0, snapshot.duration - pos)))")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.82))
                        }
                    }
                }
                .padding(.bottom, 12)
            }
            .padding(.horizontal, 28)
        }
    }

    private var portraitFullscreenOverlay: some View {
        let showTitle = episode.show?.title ?? "Podcast"
        return ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Top bar: collapse chevron | Show title | options
                HStack(spacing: 10) {
                    Button {
                        toolsVisible = false
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            videoMode = .inline
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Thu nhỏ video")

                    Spacer()

                    Text(showTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer()

                    SpotifyEpisodeOptions(store: store, episode: episode, onSave: { choosingPlaylist = true },
                                          onFullEpisode: onFullEpisode, horizontalIcon: true)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                // Upper-right toolbar: captions, settings, PiP, mute
                HStack(spacing: 6) {
                    Spacer()
                    Button {
                        revealTools()
                        subtitlesEnabled.toggle()
                    } label: {
                        videoIcon(subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble")
                    }
                    .accessibilityLabel(subtitlesEnabled ? "Tắt phụ đề" : "Bật phụ đề")

                    Button {
                        revealTools()
                        showingVideoSettings = true
                    } label: {
                        videoIcon("gearshape")
                    }
                    .accessibilityLabel("Cài đặt video")

                    if let enterPiP, AVPictureInPictureController.isPictureInPictureSupported() {
                        Button { revealTools(); enterPiP() } label: { videoIcon("pip.enter") }
                            .accessibilityLabel("Hình trong hình")
                    }

                    Button { revealTools(); muted.toggle() } label: {
                        videoIcon(muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .accessibilityLabel(muted ? "Bật tiếng video" : "Tắt tiếng video")
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)

                Spacer()

                // Center transport controls: -15s, Play/Pause, +15s
                TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                    let snapshot = playback()
                    HStack(spacing: 46) {
                        Button {
                            revealTools()
                            seek(max(0, snapshot.position - 15))
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 54, height: 54)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)

                        Button {
                            revealTools()
                            togglePlayback()
                        } label: {
                            Image(systemName: snapshot.playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 42, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 64, height: 64)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)

                        Button {
                            revealTools()
                            let target = snapshot.duration > 0
                                ? min(snapshot.duration, snapshot.position + 15)
                                : snapshot.position + 15
                            seek(target)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 54, height: 54)
                                .contentShape(Rectangle())
                        }
                        .disabled(!snapshot.ready)
                    }
                }

                Spacer()

                // Lower-right buttons: exit portrait fullscreen & rotate to landscape
                HStack(spacing: 10) {
                    Spacer()
                    Button {
                        toolsVisible = false
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            videoMode = .inline
                        }
                    } label: {
                        videoIcon("arrow.down.right.and.arrow.up.left")
                    }
                    .accessibilityLabel("Thu nhỏ video")

                    Button {
                        revealTools()
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            videoMode = .landscapeFullscreen
                        }
                    } label: {
                        videoIcon("arrow.up.left.and.arrow.down.right")
                    }
                    .accessibilityLabel("Phóng to xoay ngang")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

                // Bottom metadata + Save + Scrubber
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        AsyncArtworkView(urlString: coverURL, cornerRadius: 8, fallbackIcon: "mic", fallbackURLString: episode.artwork)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.title)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(showTitle)
                                .font(.system(size: 13.5))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        saveButton
                    }

                    TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                        let snapshot = playback()
                        let dur = max(snapshot.duration, 1)
                        let pos = min(max(snapshot.position, 0), dur)
                        VStack(spacing: 2) {
                            Slider(value: Binding(
                                get: { pos },
                                set: { newVal in
                                    revealTools()
                                    seek(min(max(newVal, 0), dur))
                                }
                            ), in: 0...dur)
                            .tint(.white)
                            .disabled(!snapshot.ready || snapshot.duration <= 0)

                            HStack {
                                Text(podcastTime(pos))
                                Spacer()
                                Text("-\(podcastTime(max(0, snapshot.duration - pos)))")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.82))
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
        }
    }

    private var tabs: some View {
        let glassEnabled = store.settings.liquidGlass
        let accent = palette.accent

        return HStack(spacing: 0) {
            ForEach(PodcastPlaybackTab.allCases, id: \.self) { tab in
                let selected = selectedTab == tab
                Button {
                    selectTab(tab)
                } label: {
                    VStack(spacing: 5) {
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: selected ? .bold : .medium))
                            .foregroundColor(selected ? .white : AppColors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Capsule()
                            .fill(selected ? accent : Color.clear)
                            .frame(width: 22, height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .navigationSelection(selected, glassEnabled: glassEnabled, accent: accent, namespace: navigationSelection)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .navigationDock(base: palette.darkBase, glassEnabled: glassEnabled)
    }

    private func compactPlayer(onTitle: @escaping () -> Void) -> some View {
        TimelineView(.periodic(from: .now, by: 0.35)) { _ in
            let snapshot = playback()
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Button(action: onTitle) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(episode.show?.title ?? "Podcast").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    saveButton
                    Button(action: togglePlayback) {
                        actionIcon(snapshot.playing ? "pause.fill" : "play.fill")
                    }
                    .accessibilityLabel(snapshot.playing ? "Tạm dừng" : "Phát")
                    .disabled(!snapshot.ready)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                ProgressView(value: snapshot.fraction)
                    .tint(.white)
                    .accessibilityHidden(true)
            }
            .background(palette.secondary)
        }
    }

    private func finishShorts() {
        guard let destination = shortsDestination else { return }
        shortsDestination = nil
        switch destination {
        case .fullVideo(let item):
            store.spotifyPodcasts.beginPlaybackQueue(item)
            onNext(item)
        case .details(let item):
            store.podcastMinimized = true
            store.openPodcastEpisode(item)
        case .show(let show):
            store.podcastMinimized = true
            store.openPodcastShow(show)
        }
    }

    private var miniSwipe: some Gesture {
        DragGesture(minimumDistance: 12).onEnded { value in
            guard minimized else { return }
            let drag = value.translation
            let projected = value.predictedEndTranslation
            if abs(drag.height) > abs(drag.width) {
                if drag.height < -82 || (drag.height < -24 && projected.height < -125) {
                    store.podcastMinimized = false
                } else if drag.height > 64 || (drag.height > 22 && projected.height > 110) {
                    store.closePodcastPlayer()
                }
            } else {
                switch MiniPlayerTrackSwipe(translation: drag.width, projected: projected.width) {
                case .next:
                    if store.mixedPlaylist != nil { store.nextTrack(); return }
                    if let next = store.spotifyPodcasts.playbackQueue.upcoming.first,
                       let item = store.spotifyPodcasts.takePlaybackEpisode(next.id) { onNext(item) }
                case .previous:
                    if store.mixedPlaylist != nil { store.prevTrack(); return }
                    if let item = store.spotifyPodcasts.previousPlaybackEpisode() { onNext(item) }
                case nil: break
                }
            }
        }
    }

    private var miniControls: some View {
        HStack(spacing: 4) {
            Button { store.podcastMinimized = false } label: {
                VStack(alignment: .leading, spacing: 2) {
                    MiniPlayerTitle(title: episode.title, manualDrag: nil, active: minimized)
                        .id(episode.id)
                    Text(episode.show?.title ?? "Podcast")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                .contentShape(Rectangle())
            }
            .contextMenu {
                Button("Đóng trình phát podcast", role: .destructive) { store.closePodcastPlayer() }
            }
            PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: store.spotifyPodcasts,
                              episode: episode, savedTint: palette.accent, compact: true) { choosingPlaylist = true }
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let state = playback()
                Button(action: togglePlayback) {
                    ZStack {
                        if state.ready {
                            Image(systemName: state.playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.white)
                        } else {
                            ProgressView().tint(palette.accent).scaleEffect(0.8)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .disabled(!state.ready)
                .accessibilityLabel(state.playing ? "Tạm dừng" : "Phát")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 10)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { store.podcastMinimized = true } label: {
                Image(systemName: "chevron.down").font(.body.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Thu nhỏ trình phát")
            Text(episode.show?.title ?? "Podcast")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            SpotifyEpisodeOptions(store: store, episode: episode, onSave: { choosingPlaylist = true },
                                  onFullEpisode: onFullEpisode,
                                  horizontalIcon: true)
        }
    }

    private var modeButton: some View {
        Button { audioOnly.toggle() } label: {
            Label(audioOnly ? "Chuyển sang phát video" : "Chuyển sang phát âm thanh",
                  systemImage: audioOnly ? "play.rectangle" : "headphones")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .foregroundStyle(.white)
                .background(cardColor, in: Capsule())
                .overlay { Capsule().strokeBorder(.white) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metadata: some View {
        HStack(spacing: 13) {
            if !showCover {
                AsyncArtworkView(urlString: coverURL, cornerRadius: 12, fallbackIcon: "mic", fallbackURLString: episode.artwork)
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title).font(showCover ? .title2.bold() : .title3.bold())
                    .lineLimit(2).accessibilityAddTraits(.isHeader)
                if let show = episode.show {
                    HStack(spacing: 5) {
                        if episode.explicit { Image(systemName: "e.square.fill").accessibilityLabel("Nội dung có ngôn ngữ nhạy cảm") }
                        Text(show.title).lineLimit(1)
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            saveButton
        }
    }

    private var saveButton: some View {
        PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: store.spotifyPodcasts,
                          episode: episode, savedTint: .white) { choosingPlaylist = true }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            PodcastRoutePicker().frame(width: 44, height: 44)
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                CircularDownloadButton(
                    isDownloaded: store.isPodcastDownloaded(episode.id),
                    progress: store.podcastDownloadProgress[episode.id],
                    accent: palette.accent,
                    size: 36
                ) {
                    store.downloadPodcast(episode)
                }
                .accessibilityLabel(store.isPodcastDownloaded(episode.id) ? "Đã tải xuống" : "Tải tập podcast")
                Button {
                    let source = clipSource()
                    if source.duration.isFinite, source.duration >= 1 { clip = source }
                    else { clipUnavailable = true }
                } label: { actionIcon("scissors") }
                .accessibilityLabel("Tạo clip")
                SpotifyShareButton(url: episode.url, title: episode.title) {
                    AnimatedShareOutSquareIcon(size: 20, lineWidth: 1.9)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                    .accessibilityLabel("Chia sẻ tập")
                Button { showingQueue = true } label: { actionIcon("line.3.horizontal") }
                    .accessibilityLabel("Hàng chờ")
            }
        }
    }

    private func actionIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.title3.weight(.medium))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct PodcastDismissOffset: ViewModifier {
    static let animation = Animation.easeOut(duration: 0.24)
    @ObservedObject var motion: PlayerPageMotion

    func body(content: Content) -> some View {
        content.offset(y: motion.dragOffset)
    }
}

private struct PodcastPagePosition: ViewModifier {
    let motion: PlayerPageMotion
    let offset: CGFloat
    let visible: Bool
    let interactive: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(PlayerPageTranslation(motion: motion, selectedOffset: reduceMotion ? 0 : offset))
            .opacity(reduceMotion && !visible ? 0 : 1)
            .allowsHitTesting(visible && interactive)
            .zIndex(visible ? 1 : 0)
            .accessibilityHidden(!visible || !interactive)
    }
}

struct PodcastSwipeExclusions: PreferenceKey {
    // Global frames move with the drag. Only the next gesture needs to read them.
    final class Storage {
        var frames = Frames()
    }

    struct Frames: Equatable {
        var scrubber = CGRect.null
        var shelf = CGRect.null

        func contains(_ point: CGPoint) -> Bool {
            scrubber.contains(point) || shelf.contains(point)
        }
    }
    static let defaultValue = Frames()
    static func reduce(value: inout Frames, nextValue: () -> Frames) {
        let next = nextValue()
        value.scrubber = value.scrubber.union(next.scrubber)
        value.shelf = value.shelf.union(next.shelf)
    }
}

private struct PodcastAtTopKey: PreferenceKey {
    static let defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() }
}

private struct PodcastCompactPlayerKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct PodcastTransport: View {
    let position: Double
    let duration: Double
    let playing: Bool
    let ready: Bool
    var speed: Float = 1
    var setSpeed: ((Float) -> Void)?
    @Binding var timer: Date?
    let seek: (Double) -> Void
    let togglePlayback: () -> Void
    @State private var scrubbing: Double?
    @State private var isEditing = false
    @State private var pendingSeek: (target: Double, until: TimeInterval)?

    var body: some View {
        let now = ProcessInfo.processInfo.systemUptime
        let heldTarget: Double? = {
            guard !isEditing, let pending = pendingSeek else { return nil }
            if abs(position - pending.target) <= 2.5 || now >= pending.until { return nil }
            return pending.target
        }()
        let elapsed = min(max((isEditing ? scrubbing : nil) ?? heldTarget ?? position, 0), max(duration, 0))
        VStack(spacing: 12) {
            VStack(spacing: 3) {
                Slider(value: Binding(get: { elapsed }, set: { newVal in
                    let clamped = min(max(newVal, 0), max(duration, 0))
                    if isEditing {
                        scrubbing = clamped
                    } else {
                        pendingSeek = (clamped, ProcessInfo.processInfo.systemUptime + 2.5)
                        move(to: clamped)
                    }
                }), in: 0...max(1, duration)) { editing in
                    isEditing = editing
                    if editing {
                        if scrubbing == nil { scrubbing = elapsed }
                    } else if let target = scrubbing {
                        pendingSeek = (target, ProcessInfo.processInfo.systemUptime + 2.5)
                        move(to: target)
                        scrubbing = nil
                    }
                }
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: PodcastSwipeExclusions.self,
                                               value: .init(scrubber: proxy.frame(in: .global).insetBy(dx: -24, dy: -24)))
                    }
                }
                .accessibilityLabel("Vị trí phát")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: move(to: position + 15)
                    case .decrement: move(to: position - 15)
                    @unknown default: break
                    }
                }
                .disabled(!ready || duration <= 0)
                .tint(.white)
                HStack {
                    Text(podcastTime(elapsed))
                    Spacer()
                    Text("−" + podcastTime(duration - elapsed))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                speedMenu
                Spacer(minLength: 0)
                skipButton("gobackward.15", title: "Lùi 15 giây", offset: -15)
                Spacer(minLength: 0)
                Button(action: togglePlayback) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.title.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(width: 66, height: 66)
                        .background(.white, in: Circle())
                }
                .disabled(!ready)
                .opacity(ready ? 1 : 0.45)
                .accessibilityLabel(playing ? "Tạm dừng" : "Phát")
                Spacer(minLength: 0)
                skipButton("goforward.15", title: "Tiến 15 giây", offset: 15)
                Spacer(minLength: 0)
                timerMenu
            }
        }
    }

    private var speedMenu: some View {
        Menu {
            if let setSpeed {
                ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { rate in
                    Button("\(rate.formatted())×") { setSpeed(rate) }
                }
            } else {
                Text("Spotify quản lý tốc độ phát trong trình nhúng.")
            }
        } label: {
            Text("\(speed.formatted())×").font(.callout.weight(.semibold)).frame(width: 44, height: 44)
        }
        .accessibilityLabel("Tốc độ phát")
        .accessibilityValue("\(speed.formatted())×")
    }

    private var timerMenu: some View {
        Menu {
            ForEach([5, 15, 30, 60], id: \.self) { minutes in
                Button("\(minutes) phút") { timer = .now.addingTimeInterval(Double(minutes) * 60) }
            }
            if timer != nil { Button("Tắt hẹn giờ") { timer = nil } }
        } label: {
            Image(systemName: timer == nil ? "timer" : "timer.circle.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Hẹn giờ tắt")
        .accessibilityValue(timer == nil ? "Đã tắt" : "Đang bật")
    }

    private func skipButton(_ icon: String, title: String, offset: Double) -> some View {
        Button { move(to: position + offset) } label: {
            Image(systemName: icon).font(.title2).frame(width: 44, height: 44)
        }
        .disabled(!ready || duration <= 0)
        .accessibilityLabel(title)
    }

    private func move(to seconds: Double) {
        seek(min(max(seconds, 0), duration))
    }
}

private struct PodcastRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = UIColor.white.withAlphaComponent(0.75)
        picker.activeTintColor = .white
        picker.prioritizesVideoDevices = true
        picker.accessibilityLabel = "Kết nối thiết bị AirPlay"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

@MainActor
enum VideoDisplayMode: Equatable {
    case inline
    case portraitFullscreen
    case landscapeFullscreen
}

enum PodcastOrientationController {
    static func setLandscape(_ landscape: Bool) {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        guard let windowScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return
        }
        let target: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
        windowScene.requestGeometryUpdate(prefs) { _ in }
        for window in windowScene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}

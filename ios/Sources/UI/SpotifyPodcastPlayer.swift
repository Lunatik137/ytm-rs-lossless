import AVFoundation
import AVKit
import SwiftUI

struct SpotifyPodcastPlayer: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @State private var audioOnly = false
    @State private var timer: Date?

    var body: some View {
        PodcastEpisodePlayback(store: store, episode: episode, audioOnly: $audioOnly, timer: $timer) {
            store.podcastPlaybackEpisode = $0
        }
        .id(episode.id)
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
    @State private var progress: PodcastPlaybackProgress?

    var body: some View {
        let showsVideo = episode.hasVideo && !audioOnly
        PodcastPlaybackLayout(
            store: store, episode: episode, canSwitchMode: episode.hasVideo, audioOnly: $audioOnly, muted: $muted,
            clipSource: {
                controls.setPlaying(false)
                return PodcastClipSource(position: Double(progress?.positionMs ?? 0) / 1_000,
                                         duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                                         previewURL: nil, showsVideo: showsVideo)
            },
            onNext: onNext, hasEmbeddedPlayer: true,
            playback: {
                PodcastPlaybackSnapshot(position: Double(progress?.positionMs ?? 0) / 1_000,
                                        duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                                        playing: progress?.paused == false,
                                        ready: controls.readyVideoMode == showsVideo)
            },
            togglePlayback: { controls.setPlaying(progress?.paused ?? true) },
            seek: { controls.seek(to: Int($0.rounded())) }
        ) { shortsVisible in
            let start = store.spotifyPodcasts.listeningHistory.first { $0.id == episode.id }?.resumePositionMs ?? 0
            ZStack {
                SpotifyPodcastEmbed(episode: episode, preferVideo: showsVideo,
                                    playingAllowed: !shortsVisible && store.podcastShorts == nil,
                                    startPositionMs: start, allowsPictureInPicture: showsVideo,
                                    muted: showsVideo && muted, controls: controls) { update in
                    let previous = progress
                    progress = update
                    store.updatePodcastTime(episode, position: Double(update.positionMs) / 1_000,
                                            duration: Double(update.durationMs) / 1_000,
                                            rate: update.paused || update.buffering ? 0 : 1)
                    store.spotifyPodcasts.recordListening(episode, progress: update)
                    if (scenePhase == .active || !showsVideo), !shortsVisible, store.podcastShorts == nil, previous?.paused == false, episode.durationMs > 0,
                       update.finishedEpisode(expectedDurationMs: episode.durationMs, previous: previous),
                       let next = store.spotifyPodcasts.playbackQueue.upcoming.first,
                       let selected = store.spotifyPodcasts.takePlaybackEpisode(next.id) {
                        onNext(selected)
                    }
                }
                .opacity(!showsVideo || controls.readyVideoMode == true ? 1 : 0)

                if showsVideo && controls.readyVideoMode == true && progress?.showsPausedVideo == true {
                    PodcastPausedVideoOverlay { controls.setPlaying(true) }
                }

                if showsVideo && controls.readyVideoMode != true {
                    ZStack {
                        if let art = episode.videoArtwork ?? episode.artwork {
                            AsyncArtworkView(urlString: art, cornerRadius: 0, fallbackIcon: "video")
                                .opacity(0.35)
                        } else {
                            Color.black
                        }
                        ProgressView()
                            .tint(.white)
                            .accessibilityLabel("Đang tải video")
                    }
                    .allowsHitTesting(false)
                }
            }
        } transport: {
            PodcastTransport(
                position: Double(progress?.positionMs ?? 0) / 1_000,
                duration: Double(progress?.durationMs ?? episode.durationMs) / 1_000,
                playing: progress?.paused == false,
                ready: controls.readyVideoMode == showsVideo,
                timer: $timer,
                seek: { controls.seek(to: Int($0.rounded())) },
                togglePlayback: { controls.setPlaying(progress?.paused ?? true) }
            )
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

struct PodcastPausedVideoOverlay: View {
    let resume: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.42).allowsHitTesting(false)
            Button(action: resume) {
                Image(systemName: "play.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.black)
                    .offset(x: 2)
                    .frame(width: 64, height: 64)
                    .background(.white, in: Circle())
                    .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Phát tiếp video")
        }
        .transition(.identity)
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
    @Binding var audioOnly: Bool
    @Binding var muted: Bool
    var onFullEpisode: (() -> Void)?
    let clipSource: () -> PodcastClipSource
    let onNext: (SpotifyPodcastEpisode) -> Void
    var hasEmbeddedPlayer = false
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
    @State private var pendingEpisode: SpotifyPodcastEpisode?
    @State private var relatedShorts: PodcastShortsSelection?
    @State private var shortsDestination: SpotifyPodcastShorts.Destination?
    @State private var clip: PodcastClipSource?
    @State private var clipUnavailable = false
    @State private var selectedTab = PodcastPlaybackTab.player
    @State private var showCompactPlayer = false
    @State private var showEmbedControls = false
    @State private var videoFullscreen = false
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
                    header.padding(.horizontal, 16).padding(.vertical, 6)
                }
                HStack(spacing: 0) {
                    ZStack {
                        playerPage(fullSize: bounds.size)
                            .opacity((minimized || selectedTab == .player) ? 1 : 0)
                            .allowsHitTesting(!minimized && selectedTab == .player)
                            .accessibilityHidden(minimized || selectedTab != .player)
                        if !minimized && !videoFullscreen && selectedTab == .next {
                            PodcastQueueContent(store: store, podcasts: store.spotifyPodcasts, current: episode, palette: palette) { item in
                                if let next = store.spotifyPodcasts.takePlaybackEpisode(item.id) { onNext(next) }
                            }
                        }
                        if !minimized && !videoFullscreen && selectedTab == .transcript {
                            TimelineView(.periodic(from: .now, by: 0.35)) { _ in
                                PodcastTranscriptPage(
                                    episode: episode,
                                    podcasts: store.spotifyPodcasts,
                                    state: transcript,
                                    store: store, accent: palette.accent,
                                    caption: caption,
                                    position: playback().position,
                                    seek: seek,
                                    previewURL: transcriptPreview
                                )
                            }
                        }
                    }
                    .frame(width: minimized ? (showCover ? 56 : 100) : nil)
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
                .overlay(alignment: .bottom) {
                    if minimized {
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            let state = playback()
                            ProgressView(value: state.fraction)
                                .tint(.white).padding(.horizontal, 8)
                        }
                        .allowsHitTesting(false)
                    }
                }
                if !videoFullscreen && !minimized { tabs }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            if minimized {
                palette.darkBase
            } else if videoFullscreen {
                Color.black.ignoresSafeArea()
            } else {
                KawarpMeshBackground(palette: palette, animate: store.settings.kawarpMesh && !reduceMotion)
                    .ignoresSafeArea()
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
            remote.skip = { [playback, seek] offset in
                let state = playback()
                if let target = state.seekTarget(state.position + offset) { seek(target) }
            }
            store.connectPodcastRemote(remote, episode: episode)
        }
        .statusBarHidden(videoFullscreen)
        .preferredColorScheme(.dark)
        .tint(.white)
        .buttonStyle(.plain)
        .task {
            if store.spotifyPodcasts.playbackQueueOffset == 0 { await store.spotifyPodcasts.loadPlaybackQueue() }
        }
        .fullScreenCover(item: $relatedShorts, onDismiss: finishShorts) { selection in
            SpotifyPodcastShorts(store: store, selection: selection) { destination in
                shortsDestination = destination
                relatedShorts = nil
            }
        }
        .sheet(isPresented: $showingQueue, onDismiss: {
            guard let pendingEpisode else { return }
            self.pendingEpisode = nil
            if let episode = store.spotifyPodcasts.takePlaybackEpisode(pendingEpisode.id) { onNext(episode) }
        }) {
            PodcastQueueSheet(store: store, podcasts: store.spotifyPodcasts, current: episode, palette: palette) {
                pendingEpisode = $0
                showingQueue = false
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
            if small { showEmbedControls = false }
        }
        .onChange(of: audioOnly) { isAudio in
            showEmbedControls = false
            if isAudio { videoFullscreen = false }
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
                                Color.clear.preference(key: PodcastCompactPlayerKey.self,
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
                                caption: caption, cardColor: cardColor, canGenerateTranscript: transcriptPreview != nil,
                                onSave: { choosingPlaylist = true }, onTranscript: { selectedTab = .transcript },
                                onShorts: { selection in
                                    if playback().playing { togglePlayback() }
                                    relatedShorts = selection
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
            }
            .scrollDisabled(videoFullscreen || minimized)
            .coordinateSpace(name: "podcastPlayerScroll")
            .onPreferenceChange(PodcastCompactPlayerKey.self) { hidden in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showCompactPlayer = hidden
                }
            }
            .overlay(alignment: .top) {
                if !minimized && selectedTab == .player && !videoFullscreen && showCompactPlayer {
                    compactPlayer { reader.scrollTo("podcastPlayerTop", anchor: .top) }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .clipped()
        }
        .task(id: transcript.requested) {
            if let transcriptPreview, transcript.requested {
                await transcript.generate(for: transcriptPreview, title: episode.title)
            }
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
                .scaleEffect(minimized ? (showCover ? 0.105 : 0.25) : 1)
                .allowsHitTesting(!showCover || showEmbedControls)
                .accessibilityHidden(showCover && !showEmbedControls)
            if showCover && (!showEmbedControls || minimized) {
                AsyncArtworkView(urlString: coverURL,
                                 cornerRadius: minimized ? 6 : 17, fallbackIcon: "headphones", fallbackURLString: episode.artwork)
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
                HStack(spacing: 4) {
                    Button { muted.toggle() } label: {
                        videoIcon(muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .accessibilityLabel(muted ? "Bật tiếng video" : "Tắt tiếng video")
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            videoFullscreen.toggle()
                        }
                    } label: {
                        videoIcon(videoFullscreen
                                  ? "arrow.down.right.and.arrow.up.left"
                                  : "arrow.up.left.and.arrow.down.right")
                    }
                    .accessibilityLabel(videoFullscreen ? "Thu nhỏ video" : "Phóng to video")
                }
                .padding(.trailing, 8)
                .padding(.bottom, videoFullscreen ? 24 : 6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: showCover ? (minimized ? 6 : 17) : 0))
        .padding(.horizontal, showCover ? (minimized ? 7 : 20) : 0)
        .padding(.top, showCover ? (minimized ? 7 : 16) : 0)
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

    private var tabs: some View {
        let glassEnabled = store.settings.liquidGlass
        let accent = palette.accent

        return HStack(spacing: 0) {
            ForEach(PodcastPlaybackTab.allCases, id: \.self) { tab in
                let selected = selectedTab == tab
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                        selectedTab = tab
                    }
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

    private var miniControls: some View {
        HStack(spacing: 0) {
            Button { store.podcastMinimized = false } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title).font(.subheadline.weight(.semibold))
                    PodcastOutputLabel(show: episode.show?.title ?? "Podcast")
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(.leading, showCover ? 2 : 9)
                .contentShape(Rectangle())
            }
            .contextMenu {
                Button("Đóng trình phát podcast", role: .destructive) { store.closePodcastPlayer() }
            }
            PodcastRoutePicker().frame(width: 36, height: 44)
            saveButton
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let state = playback()
                Button(action: togglePlayback) {
                    actionIcon(state.playing ? "pause.fill" : "play.fill")
                }
                .disabled(!state.ready)
                .accessibilityLabel(state.playing ? "Tạm dừng" : "Phát")
            }
        }
        .padding(.trailing, 4)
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
                Button {
                    let source = clipSource()
                    if source.duration.isFinite, source.duration >= 1 { clip = source }
                    else { clipUnavailable = true }
                } label: { actionIcon("scissors") }
                .accessibilityLabel("Tạo clip")
                SpotifyShareButton(url: episode.url) { actionIcon("square.and.arrow.up") }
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

    var body: some View {
        let elapsed = min(max(scrubbing ?? position, 0), duration)
        VStack(spacing: 12) {
            VStack(spacing: 3) {
                Slider(value: Binding(get: { elapsed }, set: { scrubbing = $0 }), in: 0...max(1, duration)) { editing in
                    if !editing, let scrubbing { move(to: scrubbing); self.scrubbing = nil }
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

private struct PodcastOutputLabel: View {
    let show: String
    @State private var output: AVAudioSessionPortDescription?

    var body: some View {
        Group {
            if let output, output.portType != .builtInSpeaker && output.portType != .builtInReceiver {
                Label(output.portName, systemImage: output.portType == .airPlay ? "airplayaudio" : "headphones")
                    .foregroundStyle(AppColors.spotifyGreen)
            } else {
                Text(show).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .onAppear { output = AVAudioSession.sharedInstance().currentRoute.outputs.first }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            output = AVAudioSession.sharedInstance().currentRoute.outputs.first
        }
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

struct PodcastCommentsCard: View {
    let episode: SpotifyPodcastEpisode
    let cardColor: Color

    var body: some View {
        Link(destination: episode.url) {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Bình luận").font(.headline)
                    Text("Xem, thả cảm xúc và phản hồi trên Spotify")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.subheadline).foregroundStyle(.white)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardColor, in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

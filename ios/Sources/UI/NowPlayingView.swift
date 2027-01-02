import SwiftUI
import UIKit
import AVFoundation

struct NowPlayingView: View {
    @ObservedObject var store: PlayerStore
    let onDismissDrag: (CGFloat?) -> Void
    var onSwipeDismiss: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var navigationSelection
    @State private var innerTab: NowPlayingInnerTab = .PLAYER
    @State private var showSleepSheet: Bool = false
    @State private var ytmVideoMode: VideoDisplayMode = .inline
    @State private var ytmSubtitlesEnabled: Bool = false
    @State private var playerScrollAtTop = true
    @GestureState private var surfaceSwipeActive = false
    @State private var surfaceSwipeMode: PlayerSurfaceSwipe?
    @State private var pageMotion = PlayerPageMotion()
    @State private var queueLift: QueueLift?
    @State private var queueViewportFrame: CGRect = .zero
    @State private var queueAutoScrollDelta: CGFloat = 0
    @State private var queueAutoScrollDirection: Int = 0
    @State private var queueRawTranslation: CGFloat = 0
    @State private var queueAutoScrollTask: Task<Void, Never>?
    private let queueRowHeight: CGFloat = 64
    private let queueRowSpacing: CGFloat = 4
    private var queueRowStride: CGFloat { queueRowHeight + queueRowSpacing }

    var body: some View {
        let track = store.currentTrack
        let s = store.settings
        let mixP = store.isMixing ? store.mixProgress.map { min(max($0, 0), 1) } : nil
        let activePalette = blendedPalette(from: store.previousTrackPalette, to: store.artworkPalette, progress: mixP)
        let accent = activePalette.accent

        ZStack {
            if ytmVideoMode != .inline && store.youtubeVideoMode && store.canToggleYouTubeVideo {
                Color.black.ignoresSafeArea()
                YouTubeMusicVideoSurface(
                    store: store,
                    track: track,
                    videoMode: $ytmVideoMode,
                    subtitlesEnabled: $ytmSubtitlesEnabled
                )
                .id("ytm-video-full-\(track?.id ?? "")")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            } else {
                if s.themePreset == .AMOLED && !s.kawarpMesh {
                    Color.black.ignoresSafeArea()
                } else {
                    KawarpMeshBackground(palette: activePalette, animate: s.kawarpMesh && !reduceMotion, isVisible: store.nowPlayingOpen)
                }

                GeometryReader { bounds in
                    withPageSwipe(width: bounds.size.width) {
                        VStack(spacing: 0) {
                            headerBar
                                .contentShape(Rectangle())
                                .simultaneousGesture(surfaceSwipe(alwaysAllowDismiss: true))

                            if let error = store.playbackError {
                                ErrorBannerView(message: error, onRetry: store.togglePlayPause)
                                    .padding(.horizontal, 16)
                            }
                            playerPages(track: track, palette: activePalette)
                        }
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        bottomTabs(palette: activePalette)
                    }
                }
            }
        }
        .statusBarHidden(ytmVideoMode == .landscapeFullscreen)
        .onChange(of: ytmVideoMode) { mode in
            PodcastOrientationController.setLandscape(mode == .landscapeFullscreen)
        }
        .onChange(of: store.youtubeVideoMode) { isVideo in
            if !isVideo && ytmVideoMode != .inline {
                ytmVideoMode = .inline
            }
        }
        .onChange(of: store.nowPlayingOpen) { open in
            if !open && ytmVideoMode != .inline {
                ytmVideoMode = .inline
            }
        }
        .preferredColorScheme(.dark)
        .onPreferenceChange(PlayerScrubberFrameKey.self) { frame in
            pageMotion.scrubberFrame = frame
        }
        .onChange(of: surfaceSwipeActive) { active in
            if !active {
                Task { @MainActor in
                    if !surfaceSwipeActive { cancelSurfaceSwipe() }
                }
            }
        }
        .onChange(of: innerTab) { newTab in
            UIApplication.shared.isIdleTimerDisabled = (newTab == .LYRICS && store.settings.keepScreenOnLyrics)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if ytmVideoMode != .inline {
                ytmVideoMode = .inline
                PodcastOrientationController.setLandscape(false)
            }
        }
        .sheet(isPresented: $store.sourceSheetOpen) {
            SourceSwitcherSheet(store: store)
                .appSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSleepSheet) {
            sleepTimerSheet(accent: accent)
                .appSheetBackground()
                .presentationDetents([.height(340)])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $store.detailTrack) { dTrack in
            TrackActionsSheet(store: store, track: dTrack)
        }
    }

    private func playerPages(track: TrackItem?, palette: ArtworkPalette) -> some View {
        GeometryReader { bounds in
            let tabs = NowPlayingInnerTab.allCases
            let selected = tabs.firstIndex(of: innerTab) ?? 0
            Group {
                if reduceMotion {
                    ZStack {
                        ForEach(tabs.indices, id: \.self) { index in
                            playerPage(tabs[index], track: track, palette: palette)
                                .frame(width: bounds.size.width, height: bounds.size.height)
                                .opacity(index == selected ? 1 : 0)
                                .allowsHitTesting(index == selected)
                                .accessibilityHidden(index != selected)
                        }
                    }
                } else {
                    HStack(spacing: 0) {
                        ForEach(tabs.indices, id: \.self) { index in
                            playerPage(tabs[index], track: track, palette: palette)
                                .frame(width: bounds.size.width, height: bounds.size.height)
                                .allowsHitTesting(index == selected)
                                .accessibilityHidden(index != selected)
                        }
                    }
                    .modifier(PlayerPageTranslation(motion: pageMotion, selectedOffset: -CGFloat(selected) * bounds.size.width))
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height, alignment: .leading)
            .clipped()
        }
    }

    @ViewBuilder
    private func playerPage(_ tab: NowPlayingInnerTab, track: TrackItem?, palette: ArtworkPalette) -> some View {
        switch tab {
        case .PLAYER: playerBody(track: track, palette: palette)
        case .UP_NEXT:
            if store.mixedPlaylist != nil { MixedQueueView(store: store, accent: palette.accent) }
            else { upNextBody(accent: palette.accent) }
        case .LYRICS:
            KaraokeLyricsView(store: store, followsPlayback: innerTab == .LYRICS)
        }
    }

    @ViewBuilder
    private func withPageSwipe<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content().modifier(PlayerPagePan(
            excludesPoint: excludesPageSwipe,
            changed: { updatePageSwipe($0, width: width) },
            ended: { finishPageSwipe($0, projected: $1, width: width) },
            cancelled: settlePageSwipe
        ))
    }

    private func excludesPageSwipe(_ point: CGPoint) -> Bool {
        innerTab == .PLAYER && pageMotion.scrubberFrame.contains(point)
    }

    private func updatePageSwipe(_ translation: CGFloat, width: CGFloat) {
        guard surfaceSwipeMode != .dismiss, queueLift == nil, !reduceMotion else { return }
        let atEnd = (innerTab == .PLAYER && translation > 0) || (innerTab == .LYRICS && translation < 0)
        pageMotion.track(NowPlayingPageSwipe.offset(translation, width: width, atBoundary: atEnd))
    }

    private func finishPageSwipe(_ translation: CGFloat, projected: CGFloat, width: CGFloat) {
        let pages = NowPlayingInnerTab.allCases
        guard surfaceSwipeMode != .dismiss, queueLift == nil, let current = pages.firstIndex(of: innerTab) else {
            settlePageSwipe()
            return
        }
        if NowPlayingPageSwipe.minimizesPlayer(from: current, width: width, translation: translation, projected: projected) {
            pageMotion.reset()
            store.nowPlayingOpen = false
            return
        }
        let next = NowPlayingPageSwipe.targetIndex(from: current, count: pages.count, width: width,
                                                   translation: translation, projected: projected)
        if next == current { settlePageSwipe() } else { openPlayerTab(pages[next]) }
    }

    private func settlePageSwipe() {
        withAnimation(.spring(response: 0.29, dampingFraction: 0.96)) {
            pageMotion.reset()
        }
    }

    private func surfaceSwipe(alwaysAllowDismiss: Bool = false) -> some Gesture {
        return DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($surfaceSwipeActive) { _, active, _ in active = true }
            .onChanged { swipe in
                if surfaceSwipeMode == nil {
                    if abs(pageMotion.dragOffset) > 1 { return }
                    if !alwaysAllowDismiss && pageMotion.scrubberFrame.contains(swipe.startLocation) { return }
                    let drag = swipe.translation
                    surfaceSwipeMode = PlayerSurfaceSwipe(
                        translation: drag, allowsPaging: false, allowsDismissal: alwaysAllowDismiss || playerScrollAtTop
                    )
                }
                let drag = swipe.translation
                if surfaceSwipeMode == .dismiss {
                    onDismissDrag(max(drag.height, 0))
                }
            }
            .onEnded { swipe in
                defer { surfaceSwipeMode = nil }
                let drag = swipe.translation
                if surfaceSwipeMode == .dismiss {
                    if PlayerSurfaceSwipe.shouldDismiss(distance: drag.height, projected: swipe.predictedEndTranslation.height) {
                        if let onSwipeDismiss {
                            onSwipeDismiss()
                        } else {
                            store.nowPlayingOpen = false
                        }
                    } else {
                        onDismissDrag(nil)
                    }
                }
            }
    }

    private func cancelSurfaceSwipe() {
        if surfaceSwipeMode == .page {
            settlePageSwipe()
        } else if surfaceSwipeMode == .dismiss && store.nowPlayingOpen {
            onDismissDrag(nil)
        }
        surfaceSwipeMode = nil
    }

    private var headerBar: some View {
        Button {
            store.probeCurrentTrackSources(force: false)
            store.sourceSheetOpen = true
        } label: {
            HStack(spacing: 8) {
                Text(pillLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(0.14)))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Chọn nguồn phát")
        .padding(.horizontal, 48)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            Button {
                store.nowPlayingOpen = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Thu gọn trình phát")
        }
        .overlay(alignment: .trailing) {
            if let track = store.currentTrack {
                Button { store.detailTrack = track } label: {
                    VerticalMoreIcon().frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tùy chọn bài hát")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var pillLabel: String {
        if store.isResolving { return "Đang dò nguồn..." }
        if !store.qualityBadge.isEmpty && !store.sourceLabel.isEmpty {
            return "\(store.qualityBadge) · \(store.sourceLabel)"
        }
        if !store.qualityBadge.isEmpty { return store.qualityBadge }
        return "Chọn nguồn phát"
    }

    @ViewBuilder
    private func playerBody(track: TrackItem?, palette: ArtworkPalette) -> some View {
        let accent = palette.accent
        let mixP = store.isMixing ? store.mixProgress.map { min(max($0, 0), 1) } : nil
        ScrollView(showsIndicators: false) {
            VStack(spacing: 18) {
                if store.youtubeVideoMode && store.canToggleYouTubeVideo {
                    YouTubeMusicVideoSurface(
                        store: store,
                        track: track,
                        videoMode: $ytmVideoMode,
                        subtitlesEnabled: $ytmSubtitlesEnabled
                    )
                        .id("ytm-video-\(track?.id ?? "")")
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                        .transition(.opacity)
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(key: PlayerScrollTopKey.self,
                                                       value: geometry.frame(in: .named("playerScroll")).minY >= -4)
                            }
                        }
                } else {
                    ZStack {
                        AsyncArtworkView(urlString: track?.artworkURL, cornerRadius: 20, fallbackURLString: track?.youtubeThumbnailURL)
                            .id("ytm-art-\(track?.id ?? "")")
                        if let p = mixP, let prevThumb = store.previousTrackThumb, !prevThumb.isEmpty {
                            let fadeOut = Double(max(min(cos(p * Float.pi / 2.0), 1.0), 0.0))
                            if fadeOut > 0.01 {
                                AsyncArtworkView(urlString: prevThumb, cornerRadius: 20, fallbackIcon: "music.note")
                                    .opacity(fadeOut)
                            }
                        }
                    }
                    .frame(maxWidth: 330)
                    .aspectRatio(1, contentMode: .fit)
                    .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                    .padding(.top, 14)
                    .padding(.horizontal, 28)
                    .transition(.opacity)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: PlayerScrollTopKey.self,
                                                   value: geometry.frame(in: .named("playerScroll")).minY >= -4)
                        }
                    }
                }

                if store.canToggleYouTubeVideo {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            store.toggleYouTubeVideoMode()
                        }
                    } label: {
                        Label(
                            store.youtubeVideoMode ? "Chuyển sang phát âm thanh" : "Chuyển sang phát video",
                            systemImage: store.youtubeVideoMode ? "headphones" : "play.rectangle"
                        )
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 13)
                        .frame(minHeight: 42)
                        .foregroundStyle(.white)
                        .background(palette.secondary.opacity(0.85), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.85)) }
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                }

                if let t = track {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t.title)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                            Button {
                                Task { await store.openTrackArtist(t) }
                            } label: {
                                Text(t.artist)
                                    .font(.system(size: 15))
                                    .foregroundColor(.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        PlaylistSaveButton(store: store, library: store.library(on: t.libraryPlatform), track: t, accent: accent)
                    }
                    .padding(.horizontal, 24)
                }

                PlayerScrubber(
                    clock: store.playbackClock,
                    active: store.nowPlayingOpen && innerTab == .PLAYER,
                    resolving: store.isResolving,
                    qualityBadge: store.qualityBadge,
                    mixProgress: mixP,
                    mixBpm: store.mixBpm,
                    accent: accent,
                    seek: store.seekToFraction
                )
                .padding(.horizontal, 24)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: PlayerScrubberFrameKey.self,
                                               value: geometry.frame(in: .global).insetBy(dx: -16, dy: -20))
                    }
                }

                // Transport buttons
                HStack(spacing: 22) {
                    Button { store.toggleShuffle() } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(store.shuffleEnabled ? accent : .white.opacity(0.72))
                            .frame(width: 40, height: 40)
                    }
                    Button { store.prevTrack() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    Button { store.togglePlayPause() } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 68, height: 68)
                            if store.isResolving || store.isBuffering {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 28))
                                    .foregroundColor(.black)
                                    .offset(x: store.isPlaying ? 0 : 2)
                            }
                        }
                    }
                    Button { store.nextTrack() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    Button { store.toggleRepeatOne() } label: {
                        Image(systemName: "repeat.1")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(store.repeatOne ? accent : .white.opacity(0.72))
                            .frame(width: 40, height: 40)
                    }
                }

                // Quick feature chips matching PC / Android
                HStack(spacing: 10) {
                    Button {
                        let nextSpeed: Float
                        switch store.settings.playbackSpeed {
                        case ..<0.9: nextSpeed = 1.0
                        case 0.9..<1.15: nextSpeed = 1.25
                        case 1.15..<1.4: nextSpeed = 1.5
                        default: nextSpeed = 0.85
                        }
                        store.updateSettings { $0.playbackSpeed = nextSpeed }
                    } label: {
                        Text(String(format: "%.2gx", store.settings.playbackSpeed))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }

                    Button { store.cycleAbLoop() } label: {
                        let active = store.abLoopStartMs != nil
                        let txt: String = {
                            if store.abLoopStartMs != nil && store.abLoopEndMs != nil { return "A-B Bật" }
                            if store.abLoopStartMs != nil { return "A -> ?" }
                            return "A-B"
                        }()
                        Text(txt)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(active ? accent.opacity(0.36) : Color.white.opacity(0.12)))
                    }

                    Button { showSleepSheet = true } label: {
                        let active = store.sleepTimerRemainingMs > 0 || store.sleepAfterCurrentTrack
                        let txt: String = {
                            if store.sleepAfterCurrentTrack { return "Hết bài" }
                            if store.sleepTimerRemainingMs > 0 {
                                return "\(max(1, store.sleepTimerRemainingMs / 60_000))p"
                            }
                            return "Hẹn giờ"
                        }()
                        Text(txt)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(active ? accent.opacity(0.36) : Color.white.opacity(0.12)))
                    }

                    Button {
                        store.nowPlayingOpen = false
                        store.selectTab(.SETTINGS)
                        store.settingsSection = "sound"
                    } label: {
                        Text("EQ")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                }

                if !store.lyrics.lines.isEmpty || !store.lyrics.plainPreviewLines.isEmpty {
                    lyricsPreview(palette: palette)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 16)
            .background(DisableScrollBounce())
        }
        .scrollDisabled(surfaceSwipeMode == .dismiss)
        .simultaneousGesture(surfaceSwipe())
        .coordinateSpace(name: "playerScroll")
        .onPreferenceChange(PlayerScrollTopKey.self) { playerScrollAtTop = $0 }
    }

    private func lyricsPreview(palette: ArtworkPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Xem trước lời bài hát", systemImage: "text.quote")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            KaraokeLyricsView(store: store, compact: true, followsPlayback: innerTab == .PLAYER)
                .id(store.currentTrack?.id)
                .allowsHitTesting(false)

            Button {
                openPlayerTab(.LYRICS)
            } label: {
                Label("Mở lời bài hát", systemImage: "arrow.up.right")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Color.white.opacity(0.16), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(
                    LinearGradient(
                        colors: [palette.primary, palette.secondary],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: palette)
    }

    private func openPlayerTab(_ tab: NowPlayingInnerTab) {
        guard innerTab != tab else {
            settlePageSwipe()
            return
        }
        if tab == .LYRICS {
            store.preservePlaybackDuringLyricsTransition()
        }
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.27, dampingFraction: 1)) {
            innerTab = tab
            pageMotion.reset()
        }
    }

    private func blendedPalette(from prev: ArtworkPalette?, to next: ArtworkPalette, progress: Float?) -> ArtworkPalette {
        guard let prev, let p = progress else { return next }
        let t = Double(min(max(p, 0), 1))
        return t >= 0.5 ? next : prev
    }

    private func upNextBody(accent: Color) -> some View {
        let autoMixEnabled = store.settings.transitionMode == .AUTOMIX
        let queue = store.queue

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Tiếp theo (\(queue.count))")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button { store.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(store.shuffleEnabled ? accent : .white.opacity(0.65))
                }
                Button { store.toggleRepeatOne() } label: {
                    Image(systemName: "repeat.1")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(store.repeatOne ? accent : .white.opacity(0.65))
                }
                Button { store.toggleAutoMixFromUpNext() } label: {
                    Text(autoMixEnabled ? "AutoMix · Bật" : "AutoMix · Tắt")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(autoMixEnabled ? .white : AppColors.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(autoMixEnabled ? accent.opacity(0.32) : Color.white.opacity(0.08), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(autoMixEnabled ? 0.72 : 0), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("AutoMix")
                .accessibilityValue(Text(autoMixEnabled ? "Đang bật" : "Đang tắt"))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            HStack {
                AppOptionsButton {
                    Label(store.queueMix.title, systemImage: "line.3.horizontal.decrease")
                } content: { close in
                    Text("Phối danh sách chờ").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach([QueueMix.similar, .ai, .artist, .album], id: \.self) { mix in
                        PlaylistActionRow(title: mix.title, icon: store.queueMix == mix ? "checkmark" : "shuffle") {
                            store.remixQueue(mix)
                            close()
                        }
                    }
                    DisclosureGroup("Tâm trạng") {
                        ForEach(QueueMix.moods, id: \.self) { mood in
                            PlaylistActionRow(title: mood, icon: "music.note") {
                                store.remixQueue(.mood(mood))
                                close()
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    DisclosureGroup("Thể loại") {
                        ForEach(QueueMix.genres, id: \.self) { genre in
                            PlaylistActionRow(title: genre, icon: "music.note") {
                                store.remixQueue(.genre(genre))
                                close()
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
                Spacer()
                if store.loadingQueueMix {
                    ProgressView().tint(accent)
                }
                Button { store.remixQueue() } label: {
                    Label("Phối lại", systemImage: "arrow.clockwise")
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            .disabled(store.currentTrack == nil)

            if let message = store.queueMixMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: queueRowSpacing) {
                        ForEach(queue.indices, id: \.self) { index in
                            queueRow(queue[index], index: index, accent: accent, scrollProxy: proxy)
                                .id(index)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .scrollDisabled(queueLift != nil)
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { queueViewportFrame = geo.frame(in: .global) }
                            .onChange(of: geo.frame(in: .global)) { queueViewportFrame = $0 }
                    }
                }
                .onDisappear {
                    stopQueueAutoScroll()
                    queueLift = nil
                }
            }
        }
    }

    private func queueRow(_ track: TrackItem, index: Int, accent: Color, scrollProxy: ScrollViewProxy) -> some View {
        let revision = store.queueVersion
        let lift = queueLift.flatMap { $0.revision == revision ? $0 : nil }
        let isLifted = lift?.source == index
        let shift = lift?.shift(for: index, stride: queueRowStride) ?? 0

        return TrackRowView(
            track: track,
            highlight: index == store.queueIndex,
            accent: accent,
            isDownloaded: store.downloadedTracks.contains { $0.id == track.id },
            downloadProgress: store.downloadProgress[track.id],
            onDownload: { store.downloadTrack(track) },
            queueReorder: QueueRowReorder(
                update: { translation, globalY in
                    updateQueueLift(index: index, revision: revision, translation: translation, globalY: globalY, scrollProxy: scrollProxy)
                },
                finish: { finishQueueLift(index: index, translation: $0) },
                cancel: { cancelQueueLift(index: index) }
            ),
            onInfo: { store.detailTrack = track }
        ) {
            store.playQueue(store.queue, startIndex: index)
        }
        .frame(height: queueRowHeight)
        .background {
            if isLifted {
                RoundedRectangle(cornerRadius: 13)
                    .fill(Color(hex: 0x252934))
                    .padding(.horizontal, 8)
                    .shadow(color: .black.opacity(0.42), radius: 10, y: 5)
            }
        }
        .scaleEffect(isLifted && !reduceMotion ? 1.015 : 1)
        .offset(y: shift)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: lift?.destination)
        .offset(y: isLifted ? (lift?.translation ?? 0) : 0)
        .zIndex(isLifted ? 1 : 0)
        .accessibilityAction(named: Text("Đưa lên một vị trí")) {
            store.moveQueueTrack(from: index, to: index - 1, revision: revision)
        }
        .accessibilityAction(named: Text("Đưa xuống một vị trí")) {
            store.moveQueueTrack(from: index, to: index + 1, revision: revision)
        }
    }

    private func updateQueueLift(index: Int, revision: UInt64, translation: CGFloat,
                                 globalY: CGFloat?, scrollProxy: ScrollViewProxy) {
        guard store.queue.indices.contains(index), store.queueVersion == revision else { return }
        if let queueLift, queueLift.source != index || queueLift.revision != revision { return }
        if queueLift == nil {
            queueAutoScrollDelta = 0
            queueAutoScrollDirection = 0
        }
        queueRawTranslation = translation
        let effectiveTranslation = translation + queueAutoScrollDelta
        queueLift = QueueLift(source: index, revision: revision, translation: effectiveTranslation,
                              stride: queueRowStride, count: store.queue.count)

        guard let y = globalY, queueViewportFrame.height > 120 else {
            stopQueueAutoScroll(keepDelta: true)
            return
        }
        let edgeZone: CGFloat = 76
        let direction: Int
        if y < queueViewportFrame.minY + edgeZone {
            direction = -1
        } else if y > queueViewportFrame.maxY - edgeZone {
            direction = 1
        } else {
            direction = 0
        }

        guard direction != queueAutoScrollDirection else { return }
        queueAutoScrollTask?.cancel()
        queueAutoScrollTask = nil
        queueAutoScrollDirection = direction
        guard direction != 0 else { return }

        queueAutoScrollTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 110_000_000)
                guard !Task.isCancelled,
                      let current = queueLift,
                      current.source == index,
                      current.revision == revision,
                      store.queueVersion == revision else { return }

                let nextDest = max(0, min(store.queue.count - 1, current.destination + direction))
                guard nextDest != current.destination else { return }

                queueAutoScrollDelta += CGFloat(direction) * queueRowStride
                let updatedTranslation = queueRawTranslation + queueAutoScrollDelta
                queueLift = QueueLift(source: index, revision: revision, translation: updatedTranslation,
                                      stride: queueRowStride, count: store.queue.count)
                UISelectionFeedbackGenerator().selectionChanged()
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    scrollProxy.scrollTo(nextDest, anchor: direction < 0 ? .top : .bottom)
                }
            }
        }
    }

    private func stopQueueAutoScroll(keepDelta: Bool = false) {
        queueAutoScrollTask?.cancel()
        queueAutoScrollTask = nil
        queueAutoScrollDirection = 0
        if !keepDelta {
            queueAutoScrollDelta = 0
            queueRawTranslation = 0
        }
    }

    private func finishQueueLift(index: Int, translation: CGFloat) {
        let totalTranslation = translation + queueAutoScrollDelta
        stopQueueAutoScroll()
        guard let lift = queueLift, lift.source == index else { return }
        guard store.queueVersion == lift.revision else {
            queueLift = nil
            return
        }
        let final = QueueLift(source: index, revision: lift.revision, translation: totalTranslation,
                              stride: queueRowStride, count: store.queue.count)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            queueLift = nil
            store.moveQueueTrack(from: index, to: final.destination, revision: lift.revision)
        }
    }

    private func cancelQueueLift(index: Int) {
        stopQueueAutoScroll()
        if queueLift?.source == index { queueLift = nil }
    }

    private func bottomTabs(palette: ArtworkPalette) -> some View {
        let glassEnabled = store.settings.liquidGlass

        return HStack(spacing: 0) {
            ForEach(NowPlayingInnerTab.allCases, id: \.self) { t in
                let selected = innerTab == t
                Button {
                    openPlayerTab(t)
                } label: {
                    VStack(spacing: 5) {
                        Text(t.rawValue)
                            .font(.system(size: 12, weight: selected ? .bold : .medium))
                            .foregroundColor(selected ? .white : AppColors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Capsule()
                            .fill(selected ? palette.accent : Color.clear)
                            .frame(width: 22, height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .navigationSelection(selected, glassEnabled: glassEnabled, accent: palette.accent, namespace: navigationSelection)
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

    private func sleepTimerSheet(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hẹn giờ tắt nhạc")
                .font(.system(size: 19, weight: .bold))
                .foregroundColor(.white)
            let presets: [(Int, String)] = [(0, "Tắt hẹn giờ"), (10, "10 phút"), (15, "15 phút"), (30, "30 phút"), (45, "45 phút"), (60, "60 phút")]
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(presets, id: \.0) { mins, label in
                    Button {
                        store.setSleepTimerMinutes(mins)
                        showSleepSheet = false
                    } label: {
                        Text(label)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.09)))
                    }
                }
            }
            Button {
                store.setSleepAfterCurrentTrack(!store.sleepAfterCurrentTrack)
                showSleepSheet = false
            } label: {
                Text(store.sleepAfterCurrentTrack ? "Đang chọn: Tắt sau khi hết bài này" : "Tắt sau khi hết bài này")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: 12).fill(store.sleepAfterCurrentTrack ? accent.opacity(0.35) : Color.white.opacity(0.09)))
            }
            Spacer()
        }
        .padding(20)
        .background(Color(hex: 0x101218).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct QueueLift {
    let source: Int
    let revision: UInt64
    let translation: CGFloat
    let destination: Int

    init(source: Int, revision: UInt64, translation: CGFloat, stride: CGFloat, count: Int) {
        self.source = source
        self.revision = revision
        self.translation = min(max(translation, -CGFloat(source) * stride), CGFloat(count - 1 - source) * stride)
        destination = source + Int((self.translation / stride).rounded())
    }

    func shift(for index: Int, stride: CGFloat) -> CGFloat {
        if source < index && index <= destination { return -stride }
        if destination <= index && index < source { return stride }
        return 0
    }
}

private struct PlayerScrubberFrameKey: PreferenceKey {
    static let defaultValue = CGRect.null

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = value.union(nextValue())
    }
}

private struct PlayerScrubber: View {
    let clock: PlaybackClock
    let active: Bool
    let resolving: Bool
    let qualityBadge: String
    let mixProgress: Float?
    let mixBpm: Float?
    let accent: Color
    let seek: (Float) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggingFraction: Double?
    @State private var isEditing = false
    @State private var dragStartedAt: TimeInterval = 0
    @State private var pendingSeek: (fraction: Double, until: TimeInterval)?

    var body: some View {
        PlaybackTimeView(clock: clock, active: active) { time in
            VStack(spacing: 6) {
                let liveFraction = min(max(Double(time.positionMs) / Double(max(time.durationMs, 1)), 0), 1)
                let now = ProcessInfo.processInfo.systemUptime
                // Safety guard: if iOS cancels a Slider touch without invoking onEditingChanged(false),
                // never allow isEditing/draggingFraction to freeze the scrubber permanently.
                let activelyDragging = isEditing && (now - dragStartedAt) < 12.0
                let heldFraction: Double? = {
                    guard !activelyDragging, let pending = pendingSeek else { return nil }
                    if abs(liveFraction - pending.fraction) <= 0.015 || now >= pending.until { return nil }
                    return pending.fraction
                }()
                let shownFraction = (activelyDragging ? draggingFraction : nil) ?? heldFraction ?? liveFraction
                Slider(
                    value: Binding(
                        get: { shownFraction },
                        set: { newVal in
                            let clamped = min(max(newVal, 0), 1)
                            dragStartedAt = ProcessInfo.processInfo.systemUptime
                            if isEditing {
                                draggingFraction = clamped
                            } else {
                                pendingSeek = (clamped, ProcessInfo.processInfo.systemUptime + 2.0)
                                seek(Float(clamped))
                            }
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        isEditing = editing
                        if editing {
                            dragStartedAt = ProcessInfo.processInfo.systemUptime
                            if draggingFraction == nil { draggingFraction = shownFraction }
                        } else if let fraction = draggingFraction {
                            pendingSeek = (fraction, ProcessInfo.processInfo.systemUptime + 2.0)
                            seek(Float(fraction))
                            draggingFraction = nil
                        }
                    }
                )
                .tint(mixProgress != nil ? accent : .white)
                .disabled(time.durationMs <= 0 || resolving)
                .onChange(of: active) { isActive in
                    if !isActive {
                        isEditing = false
                        draggingFraction = nil
                        pendingSeek = nil
                    }
                }
                .onDisappear {
                    isEditing = false
                    draggingFraction = nil
                    pendingSeek = nil
                }

                HStack {
                    let shownMs = (activelyDragging ? draggingFraction : heldFraction)
                        .map { Int64($0 * Double(time.durationMs)) } ?? time.positionMs
                    Text(formatTimeMs(shownMs))
                    Spacer()
                    if let mixProgress {
                        MixingLiquidBadge(progress: mixProgress, bpm: mixBpm, accent: accent, reduceMotion: reduceMotion)
                    } else if !qualityBadge.isEmpty {
                        Text(qualityBadge)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(formatTimeMs(time.durationMs))
                }
                .font(.system(size: 12).monospacedDigit())
                .foregroundColor(.white.opacity(0.68))
            }
        }
    }
}

private struct PlayerScrollTopKey: PreferenceKey {
    static let defaultValue = true

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value && nextValue()
    }
}

private struct MixingLiquidBadge: View {
    let progress: Float
    let bpm: Float?
    let accent: Color
    let reduceMotion: Bool
    @State private var shimmerOn: Bool = false

    var body: some View {
        let label = (bpm != nil && bpm! >= 40 && bpm! <= 220)
            ? "Mixing · \(Int(bpm!.rounded())) BPM"
            : "Mixing"
        HStack(spacing: 5) {
            Circle()
                .fill(accent)
                .frame(width: 6, height: 6)
                .opacity(reduceMotion ? 1.0 : (shimmerOn ? 1.0 : 0.45))
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .playerGlass(cornerRadius: 16)
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [accent.opacity(0.65), .white.opacity(0.85), accent.opacity(0.65)],
                        startPoint: shimmerOn ? .trailing : .leading,
                        endPoint: shimmerOn ? .leading : .trailing
                    ),
                    lineWidth: 1
                )
        )
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: true)) {
                shimmerOn = true
            }
        }
    }
}

struct SourceSwitcherSheet: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.probingSources {
                    HStack(spacing: 10) {
                        ProgressView().tint(store.accentColor)
                        Text("Đang kiểm tra các nguồn lossless...")
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .listRowBackground(Color.white.opacity(0.05))
                }

                Section("Tự động") {
                    Button {
                        store.switchActiveSource(.AUTO)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tự động (Lossless ưu tiên)")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.white)
                                Text("MySpoti / NCT Flow -> Qobuz Hi-Res -> Monochrome -> NetEase -> QQ Music -> JioSaavn -> YouTube")
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textSecondary)
                            }
                            Spacer()
                            if store.activeSourceOverride == .AUTO {
                                Image(systemName: "checkmark").foregroundColor(store.accentColor)
                            }
                        }
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }

                Section("Nguồn khả dụng") {
                    let allSources: [AudioSourceId] = [.NCT, .MYSPOTI, .QOBUZ_HIRES, .MONOCHROME, .NETEASE, .QQ_MUSIC, .JIOSAAVN, .YOUTUBE]
                    ForEach(allSources) { sid in
                        let cand = store.availableSources.first { $0.sourceId == sid }
                        let trace = store.resolveTrace.first { $0.sourceId == sid }
                        let isCurrent = store.activeAudio?.sourceId == sid
                        Button {
                            store.switchActiveSource(sid)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(sid.label)
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundColor(.white)
                                    if let c = cand {
                                        Text(c.qualityBadge())
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(c.lossless ? AppColors.spotifyGreen : store.accentColor)
                                    } else if let tr = trace {
                                        Text("\(tr.outcome) (\(tr.elapsedMs)ms)")
                                            .font(.system(size: 12))
                                            .foregroundColor(AppColors.textSecondary)
                                    } else {
                                        Text("Chạm để chuyển sang nguồn này")
                                            .font(.system(size: 12))
                                            .foregroundColor(AppColors.textSecondary)
                                    }
                                }
                                Spacer()
                                if isCurrent {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(store.accentColor)
                                }
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(hex: 0x0E1016))
            .navigationTitle("Chuyển nguồn phát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Quét lại") { store.probeCurrentTrackSources(force: true) }
                        .foregroundColor(store.accentColor)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct TrackActionsSheet: View {
    @ObservedObject var store: PlayerStore
    let track: TrackItem
    @Environment(\.dismiss) private var dismiss
    @State private var showingDetails = false

    private var shareURL: URL? {
        if track.isSpotify,
           track.spotifyTrackId.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil {
            return URL(string: "https://open.spotify.com/track/\(track.spotifyTrackId)")
        }
        return track.youtubeVideoID.flatMap { URL(string: "https://music.youtube.com/watch?v=\($0)") }
    }

    var body: some View {
        PlaylistActionSheet {
            HStack(spacing: 12) {
                AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 9, fallbackURLString: track.youtubeThumbnailURL)
                    .frame(width: 54, height: 54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title).font(.headline).accessibilityAddTraits(.isHeader)
                    Text([track.artist, track.album ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 6)
            Divider()
            if let shareURL {
                SpotifyShareButton(url: shareURL, title: track.title) {
                    PlaylistActionLabel(title: track.isSpotify ? "Chia sẻ liên kết" : "Chia sẻ bài hát",
                                        icon: "square.and.arrow.up", animated: true)
                }
                .buttonStyle(.plain)
            }
            PlaylistActionRow(title: "Thêm vào danh sách phát", icon: "plus.circle") {
                store.playlistEditorTarget = .track(track)
                dismiss()
            }
            Button {
                store.toggleLocalLike(track)
                dismiss()
            } label: {
                let liked = store.isLiked(track)
                let likeAccent = AppColors.providerAccent(track.libraryPlatform)
                HStack(spacing: 14) {
                    LikedSongsHeartIcon(size: 26, cornerRadius: 5, heartSize: 12, filled: true, platform: store.platform)
                        .frame(width: 28, height: 28)
                    Text(liked ? "Đã lưu trong Bài hát đã thích" : "Thêm vào Bài hát đã thích")
                        .font(.body.weight(.medium))
                        .foregroundStyle(liked ? likeAccent : .primary)
                    Spacer(minLength: 0)
                    if liked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(likeAccent)
                    }
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            ForEach(store.library(on: track.libraryPlatform).frequentPlaylists()) { playlist in
                PlaylistActionRow(title: playlist.title, subtitle: playlist.contains(track) ? "Đã thêm" : "Thêm nhanh",
                                  icon: playlist.contains(track) ? "checkmark.circle" : "music.note.list") {
                    do {
                        if !playlist.contains(track) { try store.library(on: track.libraryPlatform).toggleTrack(track, in: playlist.id) }
                        dismiss()
                    } catch {
                        store.statusMessage = "Không thể thêm vào danh sách phát."
                    }
                }
            }
            if store.currentTrack != nil {
                PlaylistActionRow(title: "Thêm vào danh sách chờ", icon: "text.append") {
                    store.appendToQueue(track)
                    dismiss()
                }
            } else {
                PlaylistActionRow(title: "Phát bài hát", icon: "play.fill") {
                    store.playTrack(track)
                    dismiss()
                }
            }
            if !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let primaryArtist = PlayerStore.primaryArtistName(from: track.artist)
                PlaylistActionRow(title: "Xem nghệ sĩ", subtitle: primaryArtist, icon: "person.crop.circle") {
                    dismiss()
                    Task { await store.openTrackArtist(track) }
                }
            }
            PlaylistActionRow(title: "Chi tiết bài hát", icon: "waveform") {
                if store.currentTrack?.libraryKey == track.libraryKey {
                    store.probeCurrentTrackSources(force: false)
                }
                showingDetails = true
            }
        }
        .sheet(isPresented: $showingDetails) {
            TrackDetailSheet(store: store, track: track)
                .appSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

struct TrackDetailSheet: View {
    @ObservedObject var store: PlayerStore
    let track: TrackItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let isCurrent = store.currentTrack?.libraryKey == track.libraryKey
        let active = isCurrent ? store.activeAudio : nil
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 12, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 68, height: 68)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title)
                                .font(.system(size: 17, weight: .bold))
                                .foregroundColor(.white)
                            Text(track.artist)
                                .font(.system(size: 13.5))
                                .foregroundColor(AppColors.textSecondary)
                            if let alb = track.album, !alb.isEmpty {
                                Text("Album: \(alb)")
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textMuted)
                            }
                        }
                    }
                }
                .listRowBackground(Color.white.opacity(0.05))

                Section("Thông tin luồng phát") {
                    detailRow("Trạng thái", active != nil ? active!.qualityBadge() : "Chưa phát")
                    detailRow("Nguồn", active?.sourceLabel ?? track.sourceTag)
                    if let bits = active?.bitDepth, bits > 0 {
                        detailRow("Bit depth", "\(bits)-bit")
                    }
                    if let sr = active?.sampleRate, sr > 0 {
                        detailRow("Tần số", "\(sr) Hz")
                    }
                    if let sz = active?.sizeBytes, sz > 0 {
                        detailRow("Dung lượng", String(format: "%.2f MB", Double(sz) / 1_048_576.0))
                    }
                    if let host = active?.streamHost {
                        detailRow("Máy chủ", host)
                    }
                    detailRow("Mã định danh", track.id)
                    if let isrc = track.isrc { detailRow("ISRC", isrc) }
                    if isCurrent, store.resolveMs > 0 { detailRow("Thời gian dò", "\(store.resolveMs) ms") }
                }
                .listRowBackground(Color.white.opacity(0.05))

                if isCurrent, !store.resolveTrace.isEmpty {
                    Section("Nhật ký dò nguồn") {
                        ForEach(store.resolveTrace) { entry in
                            HStack {
                                Image(systemName: entry.matched ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundColor(entry.matched ? AppColors.spotifyGreen : AppColors.textMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.sourceName)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.white)
                                    Text("\(entry.outcome) · \(entry.elapsedMs)ms")
                                        .font(.system(size: 12))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                            }
                            .listRowBackground(Color.white.opacity(0.05))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(hex: 0x0E1016))
            .navigationTitle("Chi tiết bài hát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func detailRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundColor(AppColors.textSecondary)
            Spacer()
            Text(v).foregroundColor(.white).multilineTextAlignment(.trailing)
        }
        .font(.system(size: 13.5))
    }
}

private extension TrackItem {
    var sourceTag: String { isSpotify ? "Spotify" : "YouTube Music" }
}

func formatTimeMs(_ ms: Int64) -> String {
    let totalSec = max(Int(ms / 1000), 0)
    if totalSec >= 3_600 {
        let h = totalSec / 3_600
        let m = (totalSec / 60) % 60
        let s = totalSec % 60
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    let m = totalSec / 60
    let s = totalSec % 60
    return String(format: "%d:%02d", m, s)
}

/// Synced 16:9 edge-to-edge YouTube Music video surface backed by `store.ytmVideoPlayer`
/// with Spotify-style video toolbar, synced lyrics captions, and landscape fullscreen mode.
private struct YouTubeMusicVideoSurface: View {
    @ObservedObject var store: PlayerStore
    let track: TrackItem?
    @Binding var videoMode: VideoDisplayMode
    @Binding var subtitlesEnabled: Bool

    private var isFullscreen: Bool { videoMode != .inline }
    private var isLandscape: Bool { videoMode == .landscapeFullscreen }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toolsVisible = false
    @State private var interaction = 0
    @State private var feedback: String?
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showingVideoSettings = false

    var body: some View {
        let visible = toolsVisible || scrubbing
        ZStack {
            Color.black
                .ignoresSafeArea(edges: isFullscreen ? .all : [])
            AsyncArtworkView(urlString: track?.artworkURL, cornerRadius: 0, fallbackURLString: track?.youtubeThumbnailURL)
                .opacity(store.youtubeVideoReady ? 0.0 : 0.65)
                .ignoresSafeArea(edges: isFullscreen ? .all : [])

            if store.youtubeVideoURL != nil {
                PodcastVideoSurface(player: store.ytmVideoPlayer, gravity: .resizeAspect, allowsPictureInPicture: false)
                    .opacity(store.youtubeVideoReady ? 1.0 : 0.01)
                    .ignoresSafeArea(edges: isFullscreen ? .all : [])
                    .allowsHitTesting(false)
            }

            if store.youtubeVideoLoading || (store.youtubeVideoURL != nil && !store.youtubeVideoReady && store.youtubeVideoError == nil) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.1)
            } else if let err = store.youtubeVideoError {
                VStack(spacing: 8) {
                    Text(err)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                    Button("Thử lại") {
                        store.resetYouTubeVideoPlayer(clearCounterpart: false)
                        store.youtubeVideoMode = true
                        store.loadYouTubeVideoForCurrentTrack()
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.18), in: Capsule())
                }
                .padding(12)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
            }

            // Tap anywhere outside buttons: only show/hide the toolbar overlay (never pause/play video)
            Button {
                if toolsVisible {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        toolsVisible = false
                    }
                } else {
                    revealTools()
                }
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(visible ? "Ẩn điều khiển video" : "Hiện điều khiển video")

            // Synced lyrics subtitle overlay (matches Spotify PodcastCaptionOverlay)
            if subtitlesEnabled {
                VStack {
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                        let lineText = activeLyricText(atMs: store.positionMs)
                        if !lineText.isEmpty {
                            PodcastCaptionOverlay(text: lineText)
                        }
                    }
                }
                .padding(.horizontal, isFullscreen ? 40 : 12)
                .padding(.bottom, visible ? (isFullscreen ? 96 : 52) : 12)
                .allowsHitTesting(false)
            }

            if visible {
                if videoMode == .landscapeFullscreen {
                    fullscreenControls
                        .transition(.opacity)
                } else if videoMode == .portraitFullscreen {
                    portraitFullscreenControls
                        .transition(.opacity)
                } else {
                    inlineControls
                        .transition(.opacity)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: visible)
        .onAppear {
            if isFullscreen {
                revealTools()
            }
            if let url = store.youtubeVideoURL {
                store.attachYouTubeVideoItemIfNeeded(url: url)
                store.syncYouTubeVideoPlayback()
            }
        }
        .onChange(of: store.youtubeVideoURL) { url in
            if let url {
                store.attachYouTubeVideoItemIfNeeded(url: url)
                store.syncYouTubeVideoPlayback()
            }
        }
        .onChange(of: store.isPlaying) { _ in
            store.syncYouTubeVideoPlayback()
        }
        .onChange(of: store.nowPlayingOpen) { _ in
            store.syncYouTubeVideoPlayback()
        }
        .task(id: store.youtubeVideoURL) {
            guard store.youtubeVideoURL != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                pollItemAndSync()
            }
        }
        .task(id: interaction) {
            guard interaction > 0 else { return }
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { feedback = nil }
            try? await Task.sleep(for: .milliseconds(2750))
            if !Task.isCancelled && !scrubbing {
                toolsVisible = false
            }
        }
        .onDisappear {
            toolsVisible = false
            feedback = nil
            // Only pause when leaving video mode or closing NowPlaying (not when switching inline <-> fullscreen).
            if !store.youtubeVideoMode || !store.nowPlayingOpen {
                store.ytmVideoPlayer.pause()
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if isFullscreen && value.translation.height > 75 && abs(value.translation.height) > abs(value.translation.width) * 1.4 {
                        exitFullscreen()
                    }
                }
        )
        .sheet(isPresented: $showingVideoSettings, onDismiss: revealTools) {
            YtmVideoSettingsSheet(store: store, subtitlesEnabled: $subtitlesEnabled)
                .appSheetBackground()
                .presentationDetents([.height(340), .medium])
                .presentationDragIndicator(.visible)
        }
    }

    private var inlineControls: some View {
        ZStack {
            Button {
                revealTools()
                store.togglePlayPause()
            } label: {
                Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.black.opacity(0.48), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(store.isPlaying ? "Tạm dừng" : "Phát")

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
                }
                Spacer()
                HStack(spacing: 4) {
                    Spacer()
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
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    private var fullscreenControls: some View {
        let durMs = max(store.durationMs, 1)
        let posMs = scrubbing ? Int64(scrubValue) : store.positionMs
        return ZStack {
            LinearGradient(
                colors: [.black.opacity(0.62), .clear, .clear, .black.opacity(0.76)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Top bar
                HStack(spacing: 12) {
                    Button {
                        exitFullscreen()
                    } label: {
                        videoIcon("chevron.down")
                    }
                    .accessibilityLabel("Thu nhỏ video")

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track?.title ?? "")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if let artist = track?.artist, !artist.isEmpty {
                            Text(artist)
                                .font(.system(size: 12.5))
                                .foregroundColor(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button {
                        revealTools()
                        subtitlesEnabled.toggle()
                    } label: {
                        videoIcon(subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble")
                    }
                    Button {
                        revealTools()
                        showingVideoSettings = true
                    } label: {
                        videoIcon("gearshape")
                    }
                    .accessibilityLabel("Cài đặt video")
                    Button {
                        exitFullscreen()
                    } label: {
                        videoIcon("arrow.down.right.and.arrow.up.left")
                    }
                    .accessibilityLabel("Thu nhỏ video")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()

                // Center transport controls
                HStack(spacing: 42) {
                    Button {
                        revealTools()
                        store.prevTrack()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }

                    Button {
                        revealTools()
                        store.togglePlayPause()
                    } label: {
                        Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 64, height: 64)
                            .background(Color.white.opacity(0.18), in: Circle())
                    }

                    Button {
                        revealTools()
                        store.nextTrack()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                }

                Spacer()

                // Bottom scrubber
                VStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { Double(posMs) },
                            set: { scrubValue = $0 }
                        ),
                        in: 0...Double(durMs),
                        onEditingChanged: { editing in
                            scrubbing = editing
                            revealTools()
                            if !editing {
                                store.seekToMs(Int64(scrubValue))
                            }
                        }
                    )
                    .tint(.white)

                    HStack {
                        Text(formatClock(posMs))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundColor(.white.opacity(0.85))
                        Spacer()
                        Text("-\(formatClock(max(durMs - posMs, 0)))")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 18)
            }
        }
        .buttonStyle(.plain)
    }

    private func videoIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: 40, height: 40)
            .background(Color.black.opacity(0.45), in: Circle())
            .contentShape(Rectangle())
    }

    private var portraitFullscreenControls: some View {
        let durMs = max(store.durationMs, 1)
        let posMs = scrubbing ? Int64(scrubValue) : store.positionMs
        return ZStack {
            LinearGradient(
                colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Top bar: collapse chevron | Artist | options
                HStack(spacing: 10) {
                    Button {
                        exitFullscreen()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Thu nhỏ video")

                    Spacer()

                    Text(track?.artist ?? "YouTube Music")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    Spacer()

                    Button {
                        if let t = track {
                            revealTools()
                            store.detailTrack = t
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Tùy chọn bài hát")
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                // Upper-right toolbar: captions & source/quality settings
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
                        store.probeCurrentTrackSources(force: false)
                        store.sourceSheetOpen = true
                    } label: {
                        videoIcon("gearshape")
                    }
                    .accessibilityLabel("Nguồn phát & chất lượng")
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)

                Spacer()

                // Center transport controls
                HStack(spacing: 42) {
                    Button {
                        revealTools()
                        store.prevTrack()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }

                    Button {
                        revealTools()
                        store.togglePlayPause()
                    } label: {
                        Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 64, height: 64)
                            .background(Color.white.opacity(0.18), in: Circle())
                    }

                    Button {
                        revealTools()
                        store.nextTrack()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                }

                Spacer()

                // Lower-right buttons: exit portrait fullscreen & rotate to landscape
                HStack(spacing: 10) {
                    Spacer()
                    Button {
                        exitFullscreen()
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
                        AsyncArtworkView(urlString: track?.artworkURL, cornerRadius: 8, fallbackURLString: track?.youtubeThumbnailURL)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track?.title ?? "")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            if let artist = track?.artist, !artist.isEmpty {
                                Text(artist)
                                    .font(.system(size: 13.5))
                                    .foregroundColor(.white.opacity(0.78))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        if let t = track {
                            Button {
                                revealTools()
                                store.detailTrack = t
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 26, weight: .regular))
                                    .foregroundColor(.white)
                                    .frame(width: 42, height: 42)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Lưu vào danh sách phát")
                        }
                    }

                    VStack(spacing: 6) {
                        Slider(
                            value: Binding(
                                get: { Double(posMs) },
                                set: { scrubValue = $0 }
                            ),
                            in: 0...Double(durMs),
                            onEditingChanged: { editing in
                                scrubbing = editing
                                revealTools()
                                if !editing {
                                    store.seekToMs(Int64(scrubValue))
                                }
                            }
                        )
                        .tint(.white)

                        HStack {
                            Text(formatClock(posMs))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundColor(.white.opacity(0.85))
                            Spacer()
                            Text("-\(formatClock(max(durMs - posMs, 0)))")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundColor(.white.opacity(0.85))
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
        }
        .buttonStyle(.plain)
    }

    private func exitFullscreen() {
        toolsVisible = false
        PodcastOrientationController.setLandscape(false)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            videoMode = .inline
        }
    }

    private func revealTools() {
        toolsVisible = true
        interaction &+= 1
    }

    private func activeLyricText(atMs ms: Int64) -> String {
        let lines = store.lyrics.lines
        guard !lines.isEmpty else { return "" }
        if let active = lines.last(where: { $0.startMs <= ms && ($0.endMs >= ms || $0.endMs <= $0.startMs) }) {
            return active.text
        }
        return ""
    }

    private func formatClock(_ ms: Int64) -> String {
        formatTimeMs(ms)
    }

    private func pollItemAndSync() {
        guard let item = store.ytmVideoPlayer.currentItem else { return }
        switch item.status {
        case .failed:
            store.fallbackYouTubeVideoToSecondary()
            return
        case .readyToPlay:
            if !store.youtubeVideoReady {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.markYouTubeVideoReady()
                }
            }
            store.syncYouTubeVideoPlayback()
        case .unknown:
            return
        @unknown default:
            return
        }
    }
}

/// Spotify-style Video Settings sheet for YouTube Music video mode (Quality, Captions, Playback Speed).
private struct YtmVideoSettingsSheet: View {
    @ObservedObject var store: PlayerStore
    @Binding var subtitlesEnabled: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var section: Section?

    private enum Section: String {
        case quality = "Chất lượng video"
        case speed = "Tốc độ phát"
    }

    private let qualityOptions: [(height: Int, label: String)] = [
        (0, "Tự động"),
        (1080, "1080p"),
        (720, "720p"),
        (480, "480p"),
        (360, "360p")
    ]

    private let speedOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var currentQualityLabel: String {
        qualityOptions.first(where: { $0.height == store.ytmVideoQualityHeight })?.label ?? "Tự động"
    }

    private var currentSpeedLabel: String {
        let s = store.settings.playbackSpeed
        return s == 1.0 ? "1x (Chuẩn)" : String(format: "%gx", s)
    }

    private func row(_ title: String, symbol: String, value: String? = nil,
                     checked: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 24)
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                Spacer()
                if let value {
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if checked {
                    Image(systemName: "checkmark")
                        .font(.headline)
                        .foregroundStyle(AppColors.providerAccent(store.platform))
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(section?.rawValue ?? "Cài đặt video")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .leading) {
                    Button {
                        if section == nil { dismiss() } else { section = nil }
                    } label: {
                        Image(systemName: section == nil ? "xmark" : "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(section == nil ? "Đóng" : "Quay lại")
                }
                .padding(.top, 8)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    switch section {
                    case nil:
                        row("Chất lượng video", symbol: "slider.horizontal.3", value: currentQualityLabel) {
                            section = .quality
                        }
                        row("Phụ đề (Lời bài hát)", symbol: subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble",
                            checked: subtitlesEnabled) {
                            subtitlesEnabled.toggle()
                        }
                        row("Tốc độ phát", symbol: "speedometer", value: currentSpeedLabel) {
                            section = .speed
                        }
                    case .quality:
                        ForEach(qualityOptions, id: \.height) { opt in
                            row(opt.label, symbol: "tv", checked: store.ytmVideoQualityHeight == opt.height) {
                                store.setYtmVideoQuality(height: opt.height)
                                section = nil
                            }
                        }
                    case .speed:
                        ForEach(speedOptions, id: \.self) { spd in
                            let label = spd == 1.0 ? "1x (Chuẩn)" : String(format: "%gx", spd)
                            row(label, symbol: "gauge.medium", checked: abs(store.settings.playbackSpeed - spd) < 0.01) {
                                store.updateSettings { $0.playbackSpeed = spd }
                                section = nil
                            }
                        }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

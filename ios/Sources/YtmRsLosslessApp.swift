import SwiftUI
import UIKit

@main
struct YtmRsLosslessApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // Hosted unit tests drive their own players and must not start the live feed.
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.clear
            } else {
                AppRoot()
            }
            #else
            AppRoot()
            #endif
        }
    }
}

private struct AppRoot: View {
    @StateObject private var store = PlayerStore()

    var body: some View {
        RootView(navigation: store.navigation, store: store)
            .environment(\.artworkRefreshGeneration, store.artworkRefreshGeneration)
            .preferredColorScheme(.dark)
    }
}

private struct MainTabVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var mainTabVisible: Bool {
        get { self[MainTabVisibleKey.self] }
        set { self[MainTabVisibleKey.self] = newValue }
    }
}

struct RootView: View {
    @ObservedObject var navigation: MainNavigation
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var navigationSelection
    @GestureState private var miniGestureActive = false
    @State private var miniAxis: PlayerDragAxis?
    @State private var miniVerticalOffset: CGFloat = 0
    @State private var miniTitleDrag: CGFloat?
    @State private var playerMounted = false
    @State private var playerTravel: CGFloat = 1
    @State private var hasAppeared = false
    @State private var keyboardVisible = false

    var body: some View {
        GeometryReader { bounds in
            let height = max(bounds.size.height + bounds.safeAreaInsets.bottom, 1)
            ZStack(alignment: .bottom) {
                mainInterface(playerHeight: height)
                    .allowsHitTesting(!store.nowPlayingOpen && !podcastExpanded)
                    .accessibilityHidden(store.nowPlayingOpen || podcastExpanded || store.playlistEditorTarget != nil)

                if store.podcastPlaybackEpisode != nil {
                    podcastPlayer
                        .frame(height: store.podcastMinimized ? MiniPlayerSurface.height : nil)
                        .frame(maxWidth: .infinity, maxHeight: store.podcastMinimized ? nil : .infinity)
                        .padding(.horizontal, store.podcastMinimized ? 12 : 0)
                        .padding(.bottom, store.podcastMinimized ? 64 : 0)
                        .opacity(keyboardVisible && store.podcastMinimized ? 0 : 1)
                        .animation(reduceMotion ? nil : PodcastDismissOffset.animation, value: store.podcastMinimized)
                }

                if playerMounted {
                    NowPlayingView(store: store, onDismissDrag: { distance in
                        guard store.nowPlayingOpen else { return }
                        if let distance {
                            playerTravel = min(max(distance / height, 0), 1)
                        } else {
                            withAnimation(playerAnimation) { playerTravel = 0 }
                        }
                    }, onSwipeDismiss: {
                        // Animate off-screen first using local @State only (zero PlayerStore re-render mid-flight),
                        // then flip store.nowPlayingOpen = false once off-screen so there is zero frame hitch.
                        let remaining = max(0.14, Double(1 - playerTravel) * 0.28)
                        withAnimation(.easeOut(duration: remaining)) {
                            playerTravel = 1
                        }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: UInt64((remaining + 0.02) * 1_000_000_000))
                            if playerTravel >= 0.99 && store.nowPlayingOpen {
                                store.nowPlayingOpen = false
                            }
                        }
                    })
                    .clipShape(RoundedRectangle(cornerRadius: (!reduceMotion && playerTravel > 0.005) ? 22 : 0, style: .continuous))
                    .offset(y: reduceMotion ? 0 : playerTravel * height)
                    .opacity(reduceMotion ? 1 - Double(playerTravel) : 1)
                    .allowsHitTesting(store.nowPlayingOpen && miniAxis == nil)
                    .accessibilityHidden(!store.nowPlayingOpen || store.playlistEditorTarget != nil)
                    .transition(.identity)
                    .onAppear {
                        if store.nowPlayingOpen { updatePlayerPresentation(open: true) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: "playerPresentation")
            .onAppear { updatePlayerPresentation(open: store.nowPlayingOpen) }
            .onChange(of: store.nowPlayingOpen) { updatePlayerPresentation(open: $0) }
            .onChange(of: store.isPlaying) { playing in
                if playing {
                    store.closePodcastPlayer()
                    store.spotifyPodcasts.stopPreview()
                }
            }
            .onChange(of: navigation.selected) { _ in
                store.showingSpotifyHistory = false
                store.spotifyPodcasts.stopPreview()
            }
            .onChange(of: store.platform) { _ in
                store.showingSpotifyHistory = false
                store.spotifyPodcasts.stopPreview()
            }
            .onChange(of: miniGestureActive) { active in
                if !active {
                    Task { @MainActor in
                        if !miniGestureActive && miniAxis != nil { finishMiniDrag() }
                    }
                }
            }
            .task(id: shouldUnmountPlayer) {
                guard shouldUnmountPlayer else { return }
                try? await Task.sleep(nanoseconds: 420_000_000)
                if !Task.isCancelled && shouldUnmountPlayer { playerMounted = false }
            }
        }
        .appDialog("Hủy tải xuống?", message: store.cancelDownloadCandidate.map {
            "Dừng tải xuống bài “\($0.title)”? Phần đang tải dở sẽ bị xóa."
        }, isPresented: Binding(
            get: { store.cancelDownloadCandidate != nil },
            set: { if !$0 { store.dismissCancelDownload() } }
        ), confirmTitle: "Hủy tải", cancelTitle: "Tiếp tục tải", role: .destructive) {
            store.confirmCancelDownload()
        }
        .appDialog("Hủy tải xuống?", message: store.cancelPodcastDownloadCandidate.map {
            "Dừng tải xuống tập “\($0.title)”? Phần đang tải dở sẽ bị xóa."
        }, isPresented: Binding(
            get: { store.cancelPodcastDownloadCandidate != nil },
            set: { if !$0 { store.dismissCancelPodcastDownload() } }
        ), confirmTitle: "Hủy tải", cancelTitle: "Tiếp tục tải", role: .destructive) {
            store.confirmCancelPodcastDownload()
        }
        .sheet(item: Binding<TrackItem?>(
            get: {
                if case .track(let track) = store.playlistEditorTarget { return track }
                return nil
            },
            set: { if $0 == nil, case .track = store.playlistEditorTarget { store.playlistEditorTarget = nil } }
        )) { track in
            PlaylistEditorSheet(
                store: store,
                library: store.library(on: track.libraryPlatform),
                track: track,
                onClose: { store.playlistEditorTarget = nil }
            )
            .id(track.libraryKey)
        }
        .sheet(item: Binding<SpotifyPodcastEpisode?>(
            get: {
                if case .episode(let episode) = store.playlistEditorTarget { return episode }
                return nil
            },
            set: { if $0 == nil, case .episode = store.playlistEditorTarget { store.playlistEditorTarget = nil } }
        )) { episode in
            PodcastSaveSheet(store: store, episode: episode)
        }
        .fullScreenCover(item: $store.podcastShorts) { selection in
            SpotifyPodcastShorts(store: store, selection: selection)
        }
        .environment(\.appLiquidGlass, store.settings.liquidGlass)
    }

    private var shouldUnmountPlayer: Bool {
        playerMounted && !store.nowPlayingOpen && miniAxis != .vertical && playerTravel >= 1
    }

    private var podcastExpanded: Bool { store.hasPodcastPlayer && !store.podcastMinimized }

    @ViewBuilder
    private var podcastPlayer: some View {
        if let video = store.podcastVideo {
            SpotifyPodcastVideoPlayer(store: store, episode: video.episode, startAt: video.startAt) { episode in
                store.podcastVideo = nil
                store.podcastPlaybackEpisode = episode
            }
            .id(video.id)
        } else if let episode = store.podcastPlaybackEpisode {
            SpotifyPodcastPlayer(store: store, episode: episode)
        }
    }

    private var playerAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .easeOut(duration: 0.32)
    }

    private func updatePlayerPresentation(open: Bool) {
        if open && !playerMounted {
            playerMounted = true
            return
        }
        withAnimation(playerAnimation) { playerTravel = open ? 0 : 1 }
    }

    private func mainInterface(playerHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if !showsArtworkDetail && (navigation.selected != .SEARCH || !store.searchActive) {
                    TopPlatformHeader(store: store)
                        .transition(.opacity)
                }
            }
            .animation(pageAnimation, value: store.searchActive)
            .animation(pageAnimation, value: showsArtworkDetail)
            screenContent
        }
        .opacity(hasAppeared || reduceMotion ? 1 : 0)
        .offset(y: hasAppeared || reduceMotion ? 0 : 12)
        .contentShape(Rectangle())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !keyboardVisible {
                bottomControls(accent: store.accentColor, playerHeight: playerHeight)
                    .transition(.identity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            keyboardVisible = false
        }
        .task(id: scenePhase, priority: .utility) {
            if scenePhase == .active { await store.checkLogins() }
        }
        .task(id: scenePhase == .active ? store.spotifySignedIn : nil, priority: .utility) {
            guard scenePhase == .active else { return }
            await store.spotifyPodcasts.monitorRecommendations()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            store.spotifyPodcasts.releaseTranscriptMemory()
            Task { await SpotifyCatalogCache.shared.releaseMemory() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { store.spotifyPodcasts.releaseTranscriptMemory() }
            if phase != .inactive {
                Task { await SpotifyCatalogCache.shared.setBackground(phase == .background) }
            }
            if phase != .active { store.savePlaybackSession() }
        }
        .background {
            Group {
                if store.personalPlaylistID != nil || store.collectionDetail?.kind == "playlist" {
                    playlistDetailSurface.ignoresSafeArea()
                } else if store.settings.themePreset == .AMOLED {
                    Color.black.ignoresSafeArea()
                } else {
                    KawarpMeshBackground(
                        palette: store.artworkPalette,
                        animate: store.settings.kawarpMesh && !store.settings.liquidGlass && !reduceMotion,
                        isVisible: !store.nowPlayingOpen || playerTravel > 0
                    )
                }
            }
            .allowsHitTesting(false)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: store.platform)
        }
        .onAppear {
            guard !hasAppeared else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.32)) {
                hasAppeared = true
            }
        }
        .sheet(item: Binding(
            get: { store.activeLogin.map { LoginIdent(platform: $0) } },
            set: { if $0 == nil { store.dismissLogin() } }
        )) { ident in
            LoginWebSheet(platform: ident.platform) { token in
                if ident.platform == .SPOTIFY {
                    store.onSpotifySignedIn(spDc: token)
                } else {
                    store.onGoogleSignedIn(cookie: token)
                }
            }
            .appSheetBackground()
        }
        .sheet(item: Binding(
            get: { store.nowPlayingOpen ? nil : store.detailTrack },
            set: { if $0 == nil { store.detailTrack = nil } }
        )) { dTrack in
            TrackActionsSheet(store: store, track: dTrack)
        }
    }

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.28)
    }

    private var showsArtworkDetail: Bool {
        store.likedSongsOpen || store.personalPlaylistID != nil || store.collectionDetail?.kind == "playlist"
            || store.podcastShow != nil || store.podcastEpisode != nil || store.showingSpotifyHistory
    }

    private var screenContent: some View {
        let showsDetail = store.collectionDetail != nil || showsArtworkDetail
        let selectedIdx = visibleTabs.firstIndex(of: navigation.selected) ?? 0
        return ZStack {
            ZStack {
                ForEach(MainTab.allCases, id: \.self) { tab in
                    let selected = tab == navigation.selected
                    let tabIdx = visibleTabs.firstIndex(of: tab) ?? 0
                    if selected || navigation.visited.contains(tab) {
                        EquatableView(content: FrozenTabContainer(active: selected && !showsDetail) {
                            tabContent(tab)
                        })
                            .environment(\.mainTabVisible, selected)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(selected ? 1 : 0)
                            .offset(x: (reduceMotion || selected) ? 0 : (tabIdx < selectedIdx ? -8 : 8))
                            .allowsHitTesting(selected)
                            .accessibilityHidden(!selected)
                            .zIndex(selected ? 1 : 0)
                            .transition(.identity)
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: navigation.selected)
            .allowsHitTesting(!showsDetail)
            .accessibilityHidden(showsDetail)

            if store.showingSpotifyHistory {
                SpotifyRecentScreen(store: store, podcasts: store.spotifyPodcasts, library: store.spotifyPersonalLibrary)
                    .modifier(DetailBackSwipe { store.showingSpotifyHistory = false })
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(0.5)
            }
            if let show = store.podcastShow {
                SpotifyPodcastShowScreen(store: store, show: show, podcasts: store.spotifyPodcasts)
                    .modifier(DetailBackSwipe(close: store.closeCollection))
                    .id(show.id)
                    .allowsHitTesting(store.podcastEpisode == nil)
                    .accessibilityHidden(store.podcastEpisode != nil)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            } else if store.likedSongsOpen {
                LikedSongsView(store: store)
                    .modifier(DetailBackSwipe(close: store.closeCollection))
                    .allowsHitTesting(store.podcastEpisode == nil)
                    .accessibilityHidden(store.podcastEpisode != nil)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            } else if let id = store.personalPlaylistID {
                PersonalPlaylistView(store: store, library: store.personalLibrary, playlistID: id)
                    .modifier(DetailBackSwipe(close: store.closeCollection))
                    .id(id)
                    .allowsHitTesting(store.podcastEpisode == nil)
                    .accessibilityHidden(store.podcastEpisode != nil)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            } else if let detail = store.collectionDetail {
                CollectionDetailView(store: store, detail: detail)
                    .modifier(DetailBackSwipe(close: store.closeCollection))
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            }
            if let episode = store.podcastEpisode {
                SpotifyPodcastEpisodeScreen(store: store, podcasts: store.spotifyPodcasts, episode: episode)
                    .modifier(DetailBackSwipe(close: store.closePodcastEpisode))
                    .id(episode.id)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .animation(pageAnimation, value: showsDetail)
        .animation(pageAnimation, value: store.podcastEpisode?.id)
    }

    @ViewBuilder
    private func tabContent(_ tab: MainTab) -> some View {
        switch tab {
        case .HOME:
            HomeScreen(store: store)
        case .SEARCH:
            SearchScreen(store: store)
                .id(store.platform)
        case .GENRES:
            SpotifyGenresScreen(store: store)
                .id(store.platform)
        case .LIBRARY:
            LibraryScreen(store: store, library: store.personalLibrary)
                .id(store.platform)
        case .SETTINGS:
            SettingsScreen(store: store)
        }
    }

    private func bottomControls(accent: Color, playerHeight: CGFloat) -> some View {
        VStack(spacing: 6) {
            if let msg = store.statusMessage, !store.nowPlayingOpen {
                Text(msg)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .playerGlass(cornerRadius: 20)
                    .padding(.horizontal, 16)
            }
            if store.hasPodcastPlayer {
                Color.clear.frame(height: MiniPlayerSurface.height)
            } else if let cur = store.currentTrack {
                miniPlayerBar(track: cur, accent: accent, height: playerHeight)
                    .padding(.horizontal, 12)
                    .transition(.identity)
                    .zIndex(2)
            }

            bottomNavBar(accent: accent)
                .zIndex(1)
        }
    }

    private func miniPlayerBar(track: TrackItem, accent: Color, height: CGFloat) -> some View {
        let palette = store.playingArtworkPalette ?? store.artworkPalette

        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    store.nowPlayingOpen = true
                } label: {
                    HStack(spacing: 11) {
                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 46, height: 46)

                        VStack(alignment: .leading, spacing: 2) {
                            MiniPlayerTitle(title: track.title, manualDrag: miniTitleDrag,
                                            active: !store.nowPlayingOpen || playerTravel > 0)
                                .id(track.id)
                            let badge = (store.settings.showQualityBadge && !store.qualityBadge.isEmpty) ? " · \(store.qualityBadge)" : ""
                            Text("\(track.artist)\(badge)")
                                .font(.system(size: 12))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .highPriorityGesture(miniPlayerSwipe(height: height))
                .accessibilityLabel("\(track.title), \(track.artist)")
                .accessibilityHint("Mở trình phát")

                PlaylistSaveButton(store: store, library: store.library(on: track.libraryPlatform), track: track, accent: accent)

                Button { store.togglePlayPause() } label: {
                    ZStack {
                        if store.isResolving || store.isBuffering {
                            ProgressView().tint(accent).scaleEffect(0.8)
                        } else {
                            Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.isPlaying ? "Tạm dừng" : "Phát")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            PlaybackTimeView(clock: store.playbackClock, active: !store.nowPlayingOpen || playerTravel > 0, minStepMs: 500) { time in
                MiniPlayerProgress(fraction: Double(time.positionMs) / Double(max(time.durationMs, 1)), accent: accent)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .modifier(MiniPlayerSurface(glassEnabled: store.settings.liquidGlass, palette: palette))
        .offset(y: reduceMotion ? 0 : miniVerticalOffset)
        .animation(pageAnimation, value: palette)
        .accessibilityAction(named: Text("Dừng phát")) { store.stopPlayback() }
    }

    private func miniPlayerSwipe(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .named("playerPresentation"))
            .updating($miniGestureActive) { _, active, _ in active = true }
            .onChanged { swipe in
                let drag = swipe.translation
                if miniAxis == nil { miniAxis = PlayerDragAxis(drag) }
                switch miniAxis {
                case .vertical:
                    miniVerticalOffset = min(max(drag.height, 0) * 0.8, 96)
                    guard drag.height < 0 || playerMounted else { return }
                    playerMounted = true
                    playerTravel = 1 - min(max(-drag.height / height, 0), 1)
                case .horizontal:
                    miniTitleDrag = drag.width
                case nil:
                    break
                }
            }
            .onEnded { swipe in
                let drag = swipe.translation
                let projected = swipe.predictedEndTranslation
                switch miniAxis {
                case .vertical:
                    if drag.height > 64 || (drag.height > 22 && projected.height > 110) {
                        withAnimation(.easeOut(duration: 0.22)) { store.stopPlayback() }
                    } else if drag.height < -82 || (drag.height < -24 && projected.height < -125) {
                        store.nowPlayingOpen = true
                    }
                case .horizontal:
                    switch MiniPlayerTrackSwipe(translation: drag.width, projected: projected.width) {
                    case .next: store.nextTrack()
                    case .previous: store.prevTrack()
                    case nil: break
                    }
                case nil:
                    break
                }
                finishMiniDrag()
            }
    }

    private func finishMiniDrag() {
        let wasVertical = miniAxis == .vertical
        miniAxis = nil
        miniTitleDrag = nil
        withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.88)) {
            miniVerticalOffset = 0
        }
        if wasVertical { updatePlayerPresentation(open: store.nowPlayingOpen) }
    }

    private var visibleTabs: [MainTab] {
        [.HOME, .SEARCH, .GENRES, .LIBRARY, .SETTINGS]
    }

    private func bottomNavBar(accent: Color) -> some View {
        let glassEnabled = store.settings.liquidGlass
        return HStack(spacing: 0) {
            ForEach(visibleTabs, id: \.self) { t in
                let selected = navigation.selected == t
                Button { store.selectTab(t) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.systemIcon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(selected ? accent : AppColors.textSecondary)
                            .scaleEffect((reduceMotion || !selected) ? 1.0 : 1.08)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                            .navigationSelection(selected, glassEnabled: glassEnabled, accent: accent, namespace: navigationSelection)
                        Text(t.title)
                            .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                            .foregroundColor(selected ? accent : AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 54)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.top, 4)
        .navigationDock(base: store.artworkPalette.darkBase, glassEnabled: glassEnabled)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: navigation.selected)
    }
}

private struct FrozenTabContainer<Content: View>: View, Equatable {
    let active: Bool
    let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        !lhs.active && !rhs.active
    }

    var body: some View {
        content()
    }
}

private struct DetailBackSwipe: ViewModifier {
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gesture = PodcastBackGesture()
    @State private var dragOffset: CGFloat = 0
    @State private var dismissing = false
    @GestureState private var active = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .shadow(color: dragOffset > 1 ? .black.opacity(0.32) : .clear, radius: 14, x: -6, y: 0)
            .offset(x: reduceMotion ? 0 : dragOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 14, coordinateSpace: .global)
                    .updating($active) { _, isActive, _ in isActive = true }
                    .onChanged { swipe in
                        guard !dismissing else { return }
                        gesture.update(swipe.translation)
                        dragOffset = gesture.offset
                    }
                    .onEnded { swipe in
                        guard !dismissing else { return }
                        let shouldClose = gesture.shouldClose(
                            swipe.translation,
                            projected: swipe.predictedEndTranslation.width
                        )
                        gesture = PodcastBackGesture()
                        if shouldClose {
                            if reduceMotion {
                                close()
                                return
                            }
                            dismissing = true
                            let screenWidth = max(UIScreen.main.bounds.width, 320)
                            let targetOffset = screenWidth + 24
                            let progress = min(max(dragOffset / screenWidth, 0), 1)
                            let remaining = max(0.13, Double(1 - progress) * 0.24)
                            // Glide smoothly off-screen using local @State only (zero snap-back, zero store re-render mid-flight),
                            // then remove the view without a duplicate transition once off-screen.
                            withAnimation(.easeOut(duration: remaining)) {
                                dragOffset = targetOffset
                            }
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: UInt64((remaining + 0.015) * 1_000_000_000))
                                var tx = Transaction(animation: nil)
                                tx.disablesAnimations = true
                                withTransaction(tx) {
                                    close()
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.92)) {
                                dragOffset = 0
                            }
                        }
                    }
            )
            .onChange(of: active) { isActive in
                if !isActive && !dismissing && dragOffset > 0 {
                    gesture = PodcastBackGesture()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.92)) {
                        dragOffset = 0
                    }
                }
            }
            .accessibilityAction(.escape) { close() }
    }
}

enum PlayerDragAxis: Equatable {
    case horizontal
    case vertical

    init(_ translation: CGSize) {
        self = abs(translation.width) > abs(translation.height) ? .horizontal : .vertical
    }
}

enum MiniPlayerTrackSwipe: Equatable {
    case previous
    case next

    init?(translation: CGFloat, projected: CGFloat) {
        let fastSwipe = abs(translation) > 20 && abs(projected) > 108 && translation * projected > 0
        guard abs(translation) > 64 || fastSwipe else { return nil }
        self = translation < 0 ? .next : .previous
    }
}

private struct LoginIdent: Identifiable {
    let platform: PlatformMode
    var id: String { platform.rawValue }
}

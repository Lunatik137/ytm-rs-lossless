import SwiftUI
import UIKit

@main
struct YtmRsLosslessApp: App {
    @StateObject private var store = PlayerStore()

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var navigationSelection
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.32, dampingFraction: 0.84)))
    private var miniPlayerDrag: CGSize = .zero
    @State private var hasAppeared = false
    @State private var keyboardVisible = false

    var body: some View {
        ZStack {
            mainInterface
                .allowsHitTesting(!store.nowPlayingOpen)
                .accessibilityHidden(store.nowPlayingOpen)

            if store.nowPlayingOpen {
                NowPlayingView(store: store)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                    .zIndex(1)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.38, dampingFraction: 0.90),
                   value: store.nowPlayingOpen)
    }

    private var mainInterface: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if store.tab != .SEARCH || !store.searchActive {
                    TopPlatformHeader(store: store)
                        .transition(.opacity)
                }
                screenContent
            }
            .opacity(hasAppeared || reduceMotion ? 1 : 0)
            .offset(y: hasAppeared || reduceMotion ? 0 : 12)
            .contentShape(Rectangle())
            .clipped()
            .animation(pageAnimation, value: store.searchActive)

            if !keyboardVisible {
                bottomControls(accent: store.accentColor)
                    .transition(.identity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            keyboardVisible = false
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { store.savePlaybackSession() }
        }
        .background {
            Group {
                if store.settings.themePreset == .AMOLED {
                    Color.black.ignoresSafeArea()
                } else {
                    KawarpMeshBackground(
                        palette: store.artworkPalette,
                        animate: store.settings.kawarpMesh && !reduceMotion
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
        }
        .sheet(item: Binding(
            get: { store.nowPlayingOpen ? nil : store.detailTrack },
            set: { if $0 == nil { store.detailTrack = nil } }
        )) { dTrack in
            TrackDetailSheet(store: store, track: dTrack)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(
            "Huỷ tải xuống?",
            isPresented: Binding(
                get: { store.cancelDownloadCandidate != nil },
                set: { if !$0 { store.dismissCancelDownload() } }
            )
        ) {
            Button("Tiếp tục tải", role: .cancel) {
                store.dismissCancelDownload()
            }
            Button("Huỷ tải", role: .destructive) {
                store.confirmCancelDownload()
            }
        } message: {
            if let t = store.cancelDownloadCandidate {
                Text("Dừng tải xuống bài \"\(t.title)\"? Phần dữ liệu đang tải dở sẽ bị xoá.")
            }
        }
    }

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.28)
    }

    private var screenContent: some View {
        let direction: CGFloat = store.platform == .SPOTIFY ? 1 : -1
        return ZStack {
            tabContent
                .id(store.tab)
                .id(store.platform)
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity.combined(with: .offset(x: 24 * direction)),
                    removal: .opacity.combined(with: .offset(x: -12 * direction))
                ))
                .allowsHitTesting(store.collectionDetail == nil)
                .accessibilityHidden(store.collectionDetail != nil)

            if let detail = store.collectionDetail {
                CollectionDetailView(store: store, detail: detail)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .clipped()
        .animation(pageAnimation, value: store.tab)
        .animation(pageAnimation, value: store.platform)
        .animation(pageAnimation, value: store.collectionDetail != nil)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch store.tab {
        case .HOME:
            HomeScreen(store: store)
        case .SEARCH:
            SearchScreen(store: store)
        case .LIBRARY:
            LibraryScreen(store: store)
        case .SETTINGS:
            SettingsScreen(store: store)
        }
    }

    private func bottomControls(accent: Color) -> some View {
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
            if let cur = store.currentTrack {
                miniPlayerBar(track: cur, accent: accent)
                    .padding(.horizontal, 12)
            }

            bottomNavBar(accent: accent)
        }
    }

    private func miniPlayerBar(track: TrackItem, accent: Color) -> some View {
        let dur = max(store.durationMs, 1)
        let frac = min(max(Double(store.positionMs) / Double(dur), 0), 1)
        let liked = store.likedIds.contains(track.id)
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
                            MiniPlayerTitle(title: track.title, drag: miniPlayerDrag)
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
                .highPriorityGesture(miniPlayerSwipe)
                .accessibilityLabel("\(track.title), \(track.artist)")
                .accessibilityHint("Mở trình phát")

                Button { store.toggleLike(track) } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 19))
                        .foregroundColor(liked ? accent : AppColors.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liked ? "Bỏ thích" : "Thích")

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

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.14))
                    Rectangle().fill(accent).frame(width: geo.size.width * CGFloat(frac))
                }
            }
            .frame(height: 2.5)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .modifier(MiniPlayerSurface(glassEnabled: store.settings.navigationLiquidGlass, palette: palette))
        .offset(y: miniPlayerLift)
        .animation(pageAnimation, value: palette)
    }

    private var miniPlayerLift: CGFloat {
        guard !reduceMotion, miniPlayerDrag.height < 0,
              abs(miniPlayerDrag.height) > abs(miniPlayerDrag.width) else { return 0 }
        return max(miniPlayerDrag.height * 0.72, -72)
    }

    private var miniPlayerSwipe: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($miniPlayerDrag) { gesture, state, _ in state = gesture.translation }
            .onEnded { gesture in
                let drag = gesture.translation
                if drag.height < -28 && abs(drag.height) > abs(drag.width),
                   drag.height < -54 || gesture.predictedEndTranslation.height < -95 {
                    store.nowPlayingOpen = true
                } else if drag.width > 90 && abs(drag.width) > abs(drag.height) * 1.4 {
                    store.nextTrack()
                }
            }
    }

    private func bottomNavBar(accent: Color) -> some View {
        let glassEnabled = store.settings.navigationLiquidGlass
        return HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { t in
                let selected = store.tab == t
                Button { store.selectTab(t) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.systemIcon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(selected ? accent : AppColors.textSecondary)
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
        .animation(pageAnimation, value: store.tab)
    }
}

private struct LoginIdent: Identifiable {
    let platform: PlatformMode
    var id: String { platform.rawValue }
}

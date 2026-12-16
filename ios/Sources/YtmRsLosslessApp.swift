import SwiftUI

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

    var body: some View {
        let s = store.settings
        let accent = store.accentColor

        ZStack(alignment: .bottom) {
            if s.themePreset == .AMOLED {
                Color.black.ignoresSafeArea()
            } else {
                KawarpMeshBackground(palette: store.artworkPalette, animate: s.kawarpMesh)
            }

            VStack(spacing: 0) {
                TopPlatformHeader(store: store)

                ZStack {
                    switch store.tab {
                    case .HOME: HomeScreen(store: store)
                    case .SEARCH: SearchScreen(store: store)
                    case .LIBRARY: LibraryScreen(store: store)
                    case .SETTINGS: SettingsScreen(store: store)
                    }

                    if let col = store.collectionDetail {
                        CollectionDetailView(store: store, detail: col)
                            .transition(.move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            bottomControls(accent: accent)
        }
        .fullScreenCover(isPresented: $store.nowPlayingOpen) {
            NowPlayingView(store: store)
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

    @ViewBuilder
    private func bottomControls(accent: Color) -> some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 6) { bottomControlStack(accent: accent) }
        } else {
            bottomControlStack(accent: accent)
        }
    }

    private func bottomControlStack(accent: Color) -> some View {
        VStack(spacing: 8) {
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

        return VStack(spacing: 0) {
            HStack(spacing: 11) {
                AsyncArtworkView(urlString: track.thumb, cornerRadius: 8)
                    .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    let badge = (store.settings.showQualityBadge && !store.qualityBadge.isEmpty) ? " · \(store.qualityBadge)" : ""
                    Text("\(track.artist)\(badge)")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button { store.toggleLike(track) } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 19))
                        .foregroundColor(liked ? accent : AppColors.textSecondary)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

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
                    .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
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
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .playerGlass(cornerRadius: 14, tint: store.artworkPalette.primary.opacity(0.22), interactive: true)
        .contentShape(Rectangle())
        .onTapGesture {
            store.nowPlayingOpen = true
        }
    }

    private func bottomNavBar(accent: Color) -> some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { t in
                let selected = store.tab == t
                Button { store.selectTab(t) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.systemIcon)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(selected ? accent : AppColors.textSecondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(selected ? accent.opacity(0.18) : Color.clear))
                        Text(t.title)
                            .font(.system(size: 10.5, weight: selected ? .bold : .medium))
                            .foregroundColor(selected ? accent : AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .playerGlass(cornerRadius: 27)
        .padding(.horizontal, 12)
        .padding(.bottom, 2)
    }
}

private struct LoginIdent: Identifiable {
    let platform: PlatformMode
    var id: String { platform.rawValue }
}

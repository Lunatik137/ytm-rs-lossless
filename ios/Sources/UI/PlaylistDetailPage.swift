import SwiftUI
import UIKit

struct PlaylistArtworkSource: Equatable {
    var cover: Data?
    var url: String?
    var fallbackURL: String?

    func palette() async -> ArtworkPalette? {
        if let cover, let image = UIImage(data: cover),
           let palette = ArtworkPalette.extract(from: image) {
            return palette
        }
        let candidates = ArtworkURL.candidates(primary: url, fallback: fallbackURL)
        guard let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 320),
              !Task.isCancelled else { return nil }
        return ArtworkPalette.extract(from: image)
    }
}

extension PersonalPlaylist {
    var artworkSource: PlaylistArtworkSource {
        PlaylistArtworkSource(cover: cover, url: tracks.first?.artworkURL ?? episodes.first?.artwork,
                              fallbackURL: tracks.first?.youtubeThumbnailURL)
    }
}

let playlistDetailSurface = Color(hex: 0x121212)

/// Iconic Liked Songs square: purple-to-pink gradient with thumbs-up on YouTube Music,
/// purple-to-lavender gradient with heart on Spotify.
struct LikedSongsHeartIcon: View {
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 8
    var heartSize: CGFloat = 22
    var filled: Bool = true
    var platform: PlatformMode = .SPOTIFY

    var body: some View {
        ZStack {
            if platform == .YOUTUBE {
                LinearGradient(
                    colors: [Color(hex: 0x8B7EFF), Color(hex: 0xBD6CE8), Color(hex: 0xF362AF)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Image(systemName: filled ? "hand.thumbsup.fill" : "hand.thumbsup")
                    .font(.system(size: heartSize, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                LinearGradient(
                    colors: [Color(hex: 0x450AF5), Color(hex: 0x8E8EE5), Color(hex: 0xC4EFD9)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: filled ? "heart.fill" : "heart")
                    .font(.system(size: heartSize, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Spotify-style vertical mini preview card with stacked-deck strip and an entrance
/// animation where two white border arcs split/glide around the edges then converge
/// into a complete rounded border.
struct PlaylistPreviewButton: View {
    let artworkURL: String?
    let fallbackURL: String?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var splitPhase: CGFloat = 0
    @State private var borderSpan: CGFloat = 0.08
    @State private var borderOpacity: Double = 0.95

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .trailing) {
                // Stacked card peek strip on the right edge
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Color.white.opacity(0.62))
                    .frame(width: 4, height: 32)
                    .offset(x: 4.5)

                AsyncArtworkView(urlString: artworkURL, cornerRadius: 6, fallbackIcon: "music.note", fallbackURLString: fallbackURL)
                    .frame(width: 32, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        ZStack {
                            let startA = 0.22 + splitPhase * 0.28
                            let endA = min(1.0, startA + borderSpan)
                            let overflowA = max(0, (startA + borderSpan) - 1.0)

                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .trim(from: startA, to: endA)
                                .stroke(Color.white.opacity(borderOpacity), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            if overflowA > 0 {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .trim(from: 0, to: overflowA)
                                    .stroke(Color.white.opacity(borderOpacity), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            }

                            let rawStartB = 0.72 + splitPhase * 0.28
                            let startB = rawStartB >= 1.0 ? rawStartB - 1.0 : rawStartB
                            let endB = min(1.0, startB + borderSpan)
                            let overflowB = max(0, (startB + borderSpan) - 1.0)

                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .trim(from: startB, to: endB)
                                .stroke(Color.white.opacity(borderOpacity), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            if overflowB > 0 {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .trim(from: 0, to: overflowB)
                                    .stroke(Color.white.opacity(borderOpacity), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            }
                        }
                    }
            }
            .padding(.trailing, 5)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Xem preview danh sách phát")
        .onAppear {
            if reduceMotion {
                splitPhase = 1.0
                borderSpan = 0.50
                borderOpacity = 0.45
                return
            }
            splitPhase = 0
            borderSpan = 0.09
            borderOpacity = 0.95
            withAnimation(.easeInOut(duration: 0.85).delay(0.12)) {
                splitPhase = 1.0
                borderSpan = 0.50
            }
            withAnimation(.easeOut(duration: 0.35).delay(1.05)) {
                borderOpacity = 0.45
            }
        }
    }
}

/// Spotify-style dark capsule pill button (+ Thêm, Chỉnh sửa, Tên và thông tin chi tiết).
struct PlaylistPillActionButton: View {
    let icon: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Color.white.opacity(0.11), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Big circular Spotify-green Play/Pause button + Shuffle toggle.
struct PlaylistPrimaryPlaybackControls: View {
    @ObservedObject var store: PlayerStore
    let tracks: [TrackItem]
    let onPlay: () -> Void

    private var isPlayingThisCollection: Bool {
        guard store.isPlaying, let current = store.currentTrack else { return false }
        return tracks.contains(where: { $0.libraryKey == current.libraryKey })
    }

    var body: some View {
        let accent = AppColors.providerAccent(store.platform)
        let onAccent: Color = store.platform == .SPOTIFY ? .black : .white
        HStack(spacing: 14) {
            Button {
                store.toggleShuffle()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(store.shuffleEnabled ? accent : Color.white.opacity(0.75))
                    Circle()
                        .fill(store.shuffleEnabled ? accent : Color.clear)
                        .frame(width: 4, height: 4)
                }
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Phát ngẫu nhiên")

            Button {
                let currentInCollection = store.currentTrack.map { cur in
                    tracks.contains(where: { $0.libraryKey == cur.libraryKey })
                } ?? false
                if isPlayingThisCollection || currentInCollection {
                    store.togglePlayPause()
                } else {
                    onPlay()
                }
            } label: {
                Image(systemName: isPlayingThisCollection ? "pause.fill" : "play.fill")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(onAccent)
                    .offset(x: isPlayingThisCollection ? 0 : 1.5)
                    .frame(width: 52, height: 52)
                    .background(accent, in: Circle())
                    .shadow(color: accent.opacity(0.28), radius: 10, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlayingThisCollection ? "Tạm dừng" : "Phát danh sách")
        }
    }
}

/// Dedicated Spotify-style Liked Songs screen ("Bài hát đã thích").
struct LikedSongsView: View {
    @ObservedObject var store: PlayerStore
    @State private var showingPreview = false
    @State private var showingAddPicker = false
    @State private var confirmingDownload = false
    @State private var details: TrackItem?
    @State private var refresh = 0

    private var tracks: [TrackItem] {
        store.platform == .SPOTIFY ? store.spotifyLibrary.likedTracks : store.ytmLibrary.liked
    }

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: Color(hex: 0x2B44B5), location: 0.0),
                    .init(color: Color(hex: 0x1A2968), location: 0.24),
                    .init(color: playlistDetailSurface, location: 0.48),
                    .init(color: playlistDetailSurface, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button(action: store.closeCollection) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quay lại")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Bài hát đã thích")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                                .accessibilityAddTraits(.isHeader)
                            Text("\(tracks.count) bài hát")
                                .font(.subheadline)
                                .foregroundStyle(AppColors.textSecondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)

                        HStack(spacing: 16) {
                            if !tracks.isEmpty {
                                PlaylistPreviewButton(
                                    artworkURL: tracks.first?.artworkURL,
                                    fallbackURL: tracks.first?.youtubeThumbnailURL
                                ) {
                                    showingPreview = true
                                }
                            }
                            Button {
                                confirmingDownload = true
                            } label: {
                                Image(systemName: "arrow.down.circle")
                                    .font(.system(size: 22))
                                    .foregroundStyle(tracks.isEmpty ? AppColors.textSecondary.opacity(0.45) : AppColors.textSecondary)
                                    .frame(width: 36, height: 44)
                            }
                            .buttonStyle(.plain)
                            .disabled(tracks.isEmpty)
                            .accessibilityLabel("Tải xuống danh sách")

                            Spacer()

                            PlaylistPrimaryPlaybackControls(store: store, tracks: tracks) {
                                guard !tracks.isEmpty else { return }
                                let list = store.shuffleEnabled ? tracks.shuffled() : tracks
                                store.playQueue(list, startIndex: 0)
                            }
                            .disabled(tracks.isEmpty)
                            .opacity(tracks.isEmpty ? 0.45 : 1)
                        }
                        .padding(.horizontal, 16)

                        Button {
                            showingAddPicker = true
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "plus")
                                    .font(.system(size: 20, weight: .regular))
                                    .foregroundStyle(Color.white.opacity(0.75))
                                    .frame(width: 48, height: 48)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                Text("Thêm bài hát")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if tracks.isEmpty {
                            Text("Các bài hát bạn nhấn thích sẽ xuất hiện tại đây.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 32)
                        } else {
                            LazyVStack(spacing: 4) {
                                LibraryTrackRows(store: store, tracks: tracks, onInfo: { details = $0 },
                                                 onRemoveFromPlaylist: { track in
                                    store.toggleLocalLike(track)
                                })
                            }
                        }
                    }
                    .padding(.bottom, 28)
                }
                .refreshable {
                    await store.loadLibrary(force: true)?.value
                    refresh += 1
                }
            }
        }
        .fullScreenCover(isPresented: $showingPreview) {
            PlaylistTrackPreviewFeedView(store: store, title: "Bài hát đã thích", tracks: tracks)
        }
        .sheet(isPresented: $showingAddPicker) {
            NavigationStack {
                ScrollView {
                    PlaylistAddSection(
                        store: store,
                        mode: store.platform,
                        tracks: tracks,
                        episodes: [],
                        refresh: refresh,
                        addTrack: { track in
                            if !store.isLiked(track) { store.toggleLocalLike(track) }
                        },
                        addEpisode: { _ in }
                    )
                    .padding(.top, 12)
                }
                .background(playlistDetailSurface.ignoresSafeArea())
                .navigationTitle("Thêm vào Bài hát đã thích")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Xong") { showingAddPicker = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .sheet(item: $details) { TrackActionsSheet(store: store, track: $0) }
        .appDialog(
            "Tải xuống danh sách?",
            message: "Tải \(tracks.count) bài hát trong “Bài hát đã thích” về máy để nghe ngoại tuyến?",
            isPresented: $confirmingDownload,
            confirmTitle: "Tải xuống",
            cancelTitle: "Hủy"
        ) {
            for t in tracks { store.downloadTrack(t) }
        }
    }
}

struct PlaylistDetailPage<Artwork: View, Controls: View, Content: View>: View {
    let title: String
    let subtitle: String
    let description: String
    let tracks: [TrackItem]
    var loading = false
    var tracksUnavailable = false
    var episodesCount = 0
    let source: PlaylistArtworkSource
    let onBack: () -> Void
    let onRefresh: () async -> Void
    var onEdit: (() -> Void)?
    var onCover: (() -> Void)?
    @ViewBuilder let artwork: (CGFloat) -> Artwork
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.artworkRefreshGeneration) private var refreshGeneration
    @State private var armed = false
    @State private var revealedRow: UUID?
    @State private var artworkPalette: ArtworkPalette?

    private struct PaletteRequest: Equatable {
        let source: PlaylistArtworkSource
        let generation: UInt
    }

    var body: some View {
        let request = PaletteRequest(source: source, generation: refreshGeneration)
        return ZStack(alignment: .top) {
            GeometryReader { bounds in
                ZStack(alignment: .top) {
                    playlistDetailSurface
                    LinearGradient(
                        stops: [
                            .init(color: (artworkPalette?.primary ?? Color(hex: 0x5A3A20)).opacity(0.92), location: 0.0),
                            .init(color: (artworkPalette?.secondary ?? Color(hex: 0x2B1D12)).opacity(0.75), location: 0.34),
                            .init(color: playlistDetailSurface, location: 0.68),
                            .init(color: playlistDetailSurface, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: max(560, bounds.size.height * 0.72))
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quay lại")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        playlistHeader
                        controls()
                            .padding(.horizontal, 16)
                        content()
                            .environment(\.playlistSwipeRow, $revealedRow)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: tracks.count + episodesCount)
                    .padding(.top, 2)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await onRefresh() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: request) {
            let palette = await request.source.palette()
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                artworkPalette = palette
            }
        }
    }

    private var isEmptyPlaylist: Bool {
        tracks.isEmpty && episodesCount == 0
    }

    @ViewBuilder
    private func coverView(size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let onCover {
            Button(action: onCover) {
                artwork(size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chỉnh sửa ảnh bìa")
        } else {
            artwork(size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    private var playlistHeader: some View {
        let creatorInitial = subtitle.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "S"
        let activePlatform = PlatformMode(rawValue: UserDefaults.standard.string(forKey: "catalog_platform") ?? "") ?? .YOUTUBE
        return VStack(alignment: .leading, spacing: 12) {
            if isEmptyPlaylist {
                // Horizontal compact header when the playlist is empty
                HStack(alignment: .center, spacing: 16) {
                    coverView(size: dynamicTypeSize.isAccessibilitySize ? 124 : 112, cornerRadius: 14)
                        .shadow(color: .black.opacity(0.28), radius: 12, x: 0, y: 6)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 10) {
                            Text(title)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.white)
                                .accessibilityAddTraits(.isHeader)
                                .onTapGesture { onEdit?() }
                            Spacer(minLength: 4)
                            if let onEdit {
                                Button("Thay đổi", action: onEdit)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 30)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                                    .buttonStyle(.plain)
                            }
                        }
                        if !subtitle.isEmpty {
                            HStack(spacing: 7) {
                                Text(creatorInitial)
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(activePlatform == .SPOTIFY ? .black : .white)
                                    .frame(width: 20, height: 20)
                                    .background(AppColors.providerAccent(activePlatform), in: Circle())
                                Text(subtitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        HStack(spacing: 5) {
                            Image(systemName: "globe")
                                .font(.system(size: 12))
                            Text(trackSummary)
                                .font(.footnote)
                        }
                        .foregroundStyle(AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                // Spotify-style centered large hero cover when the playlist has items
                HStack {
                    Spacer()
                    coverView(size: dynamicTypeSize.isAccessibilitySize ? 200 : 224, cornerRadius: 6)
                        .shadow(color: .black.opacity(0.42), radius: 22, x: 0, y: 12)
                    Spacer()
                }
                .padding(.bottom, 4)

                Text(title)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                    .onTapGesture { onEdit?() }

                if !subtitle.isEmpty {
                    HStack(spacing: 8) {
                        Text(creatorInitial)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(activePlatform == .SPOTIFY ? .black : .white)
                            .frame(width: 22, height: 22)
                            .background(AppColors.providerAccent(activePlatform), in: Circle())
                        Text(subtitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 13))
                    Text(trackSummary)
                        .font(.system(size: 13))
                }
                .foregroundStyle(AppColors.textSecondary)
            }

            if !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
                    .onTapGesture { onEdit?() }
            }
        }
        .padding(.horizontal, 16)
    }

    private var trackSummary: String {
        if loading && tracks.isEmpty { return "Đang tải bài hát…" }
        if tracksUnavailable && tracks.isEmpty { return "Chưa tải được bài hát" }
        let seconds = tracks.reduce(0) { $0 + max(0, $1.effectiveDurationSec) }
        if tracks.isEmpty { return episodesCount > 0 ? "\(episodesCount) tập" : "0 bài hát · 0 phút" }
        let items = episodesCount > 0 ? "\(tracks.count) bài hát · \(episodesCount) tập" : "\(tracks.count) bài hát"
        if seconds == 0 { return items }
        let minutes = seconds / 60
        let duration = minutes == 0 ? "< 1 phút" : "\(minutes) phút"
        return "\(items) · \(duration)"
    }
}

struct PlaylistIconButton: View {
    let icon: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .playerGlass(cornerRadius: 15, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct PlaylistEditButton: View {
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 6) {
                Text("Chỉnh sửa").lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2.bold())
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .playerGlass(cornerRadius: 15, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Đang mở" : "Đã thu gọn")
    }
}

struct PlaylistEditChoices: View {
    @Binding var expanded: Bool
    let profile: () -> Void
    let contents: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PlaylistActionRow(title: "Sửa hồ sơ", icon: "pencil") {
                expanded = false
                profile()
            }
            Divider()
            PlaylistActionRow(title: "Chỉnh sửa danh sách phát", icon: "list.bullet.indent") {
                expanded = false
                contents()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .playerGlass(cornerRadius: 18)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

struct PlaylistItemsEditor: View {
    let store: PlayerStore
    let original: [PlaylistDraftItem]
    let separateEpisodes: Bool
    let save: ([PlaylistDraftItem]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var items: [PlaylistDraftItem]
    @State private var selecting = false
    @State private var revealedRow: UUID?
    @State private var selected = Set<Int>()
    @State private var confirming = false
    @State private var saving = false
    @State private var error: String?

    init(store: PlayerStore, tracks: [TrackItem], episodes: [SpotifyPodcastEpisode],
         order: [String]? = nil, separateEpisodes: Bool = false,
         save: @escaping ([PlaylistDraftItem]) async throws -> Void) {
        self.store = store
        self.separateEpisodes = separateEpisodes
        self.save = save
        let rows = PlaylistDraftItem.items(tracks: tracks, episodes: episodes, order: order)
        original = rows
        _items = State(initialValue: rows)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button("Hủy") { confirming = true }
                    .frame(minWidth: 60, minHeight: 44).playerGlass(cornerRadius: 22, interactive: true)
                Text("Chỉnh sửa danh sách phát")
                    .font(.subheadline.bold()).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
                Button(action: commit) {
                    Group {
                        if saving { ProgressView() } else { Text("Lưu") }
                    }
                    .foregroundStyle(AppColors.providerAccent(store.platform))
                    .frame(minWidth: 60, minHeight: 44).playerGlass(cornerRadius: 22, interactive: true)
                }
                .disabled(items.map(\.id) == original.map(\.id))
            }
            .font(.subheadline.bold()).padding(.horizontal, 16).padding(.top, 16)

            List {
                if separateEpisodes {
                    rows(items.filter { $0.track != nil }, offset: 0)
                    if items.contains(where: { $0.episode != nil }) {
                        Section("Tập podcast") {
                            rows(items.filter { $0.episode != nil }, offset: items.filter { $0.track != nil }.count)
                        }
                    }
                } else {
                    rows(items, offset: 0)
                }
            }
            .environment(\.playlistSwipeRow, $revealedRow)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: items.count)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(selecting ? .inactive : .active))
            .overlay {
                if items.isEmpty { Text("Danh sách phát trống").foregroundStyle(.secondary) }
            }
            HStack {
                Button(selecting ? "Xong" : "Chọn") {
                    selected.removeAll()
                    selecting.toggle()
                }
                .frame(maxWidth: .infinity, minHeight: 42)
                .background(.white.opacity(0.13), in: Capsule())
                if selecting {
                    Button("Xóa (\(selected.count))") {
                        items.removeAll { selected.contains($0.id) }
                        selected.removeAll()
                        selecting = false
                    }
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(Color.red.opacity(0.22), in: Capsule())
                    .disabled(selected.isEmpty)
                }
            }
            .font(.subheadline.bold()).padding(.horizontal, 16).padding(.bottom, 8)
        }
        .buttonStyle(.plain)
        .disabled(saving)
        .background(Color(hex: 0x202020).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .appDialog("Hủy chỉnh sửa?", message: "Các thay đổi chưa lưu sẽ bị bỏ.",
                   isPresented: $confirming, confirmTitle: "Bỏ thay đổi", cancelTitle: "Tiếp tục sửa",
                   role: .destructive) { dismiss() }
        .libraryError($error)
    }

    private func rows(_ group: [PlaylistDraftItem], offset: Int) -> some View {
        ForEach(group) { item in
            HStack(spacing: 10) {
                Button {
                    if selecting { toggle(item.id) }
                    else { items.removeAll { $0.id == item.id } }
                } label: {
                    Image(systemName: selecting ? (selected.contains(item.id) ? "checkmark.circle.fill" : "circle") : "minus.circle")
                        .foregroundColor(selected.contains(item.id) ? AppColors.providerAccent(store.platform) : .secondary)
                        .frame(width: 36, height: 44)
                }
                .accessibilityLabel(selecting ? (selected.contains(item.id) ? "Bỏ chọn" : "Chọn") : "Xóa khỏi danh sách")
                Button {
                    if selecting { toggle(item.id) }
                    else if let track = item.track { store.playTrack(track) }
                    else if let episode = item.episode {
                        store.playPodcast(episode, playlist: items.compactMap(\.episode))
                    }
                } label: {
                    HStack(spacing: 12) {
                        AsyncArtworkView(urlString: item.track?.artworkURL ?? item.episode?.artwork, cornerRadius: 4)
                            .frame(width: 48, height: 48)
                            .overlay {
                                if !selecting {
                                    Image(systemName: "play.fill").font(.caption).foregroundStyle(.white).shadow(radius: 4)
                                }
                            }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.track?.title ?? item.episode?.title ?? "").font(.body).lineLimit(1)
                            Text(item.track?.artist ?? item.episode?.show?.title ?? "Podcast")
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .playlistDeleteSwipe(enabled: !selecting) { items.removeAll { $0.id == item.id } }
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 16))
        }
        .onMove { source, destination in
            items.move(fromOffsets: IndexSet(source.map { $0 + offset }), toOffset: destination + offset)
        }
    }

    private func toggle(_ id: Int) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func commit() {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await save(items)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private enum PlaylistSwipeRowKey: EnvironmentKey {
    static let defaultValue: Binding<UUID?> = .constant(nil)
}

private extension EnvironmentValues {
    var playlistSwipeRow: Binding<UUID?> {
        get { self[PlaylistSwipeRowKey.self] }
        set { self[PlaylistSwipeRowKey.self] = newValue }
    }
}

extension View {
    @ViewBuilder
    func playlistDeleteSwipe(enabled: Bool = true, remove: @escaping () -> Void) -> some View {
        if enabled { modifier(PlaylistDeleteRow(remove: remove)) }
        else { self }
    }
}

private struct PlaylistDeleteRow: ViewModifier {
    let remove: () -> Void
    @Environment(\.playlistSwipeRow) private var revealed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var id = UUID()
    @State private var translation: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    private var open: Bool { revealed.wrappedValue == id }

    private func settle(_ show: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            translation = 0
            if show { revealed.wrappedValue = id }
            else if open { revealed.wrappedValue = nil }
        }
    }

    func body(content: Content) -> some View {
        let width = PlaylistDeleteSwipe.width
        let distance = PlaylistDeleteSwipe.distance(wasOpen: open, translation: translation, rowWidth: rowWidth)
        let armed = PlaylistDeleteSwipe.commits(wasOpen: open, translation: translation, rowWidth: rowWidth)
        return content
            .overlay {
                if open { Color.clear.contentShape(Rectangle()).onTapGesture { settle(false) } }
            }
            .offset(x: -distance)
            .overlay(alignment: .trailing) {
                Button {
                    settle(false)
                    remove()
                } label: {
                    Image(systemName: "trash.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: width)
                        .frame(width: distance, alignment: armed ? .leading : .trailing)
                        .frame(maxHeight: .infinity)
                        .background(Color.red)
                        .clipped()
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Xóa khỏi danh sách phát")
                .buttonStyle(.plain)
                .allowsHitTesting(open)
                .accessibilityHidden(!open)
            }
            .clipped()
            .background {
                GeometryReader { bounds in
                    Color.clear
                        .onAppear { rowWidth = bounds.size.width }
                        .onChange(of: bounds.size.width) { rowWidth = $0 }
                }
            }
            .modifier(PlayerPagePan(excludesPoint: { _ in false }, changed: { x in
                if !open && revealed.wrappedValue != nil { revealed.wrappedValue = nil }
                translation = x
            }, ended: { x, projected in
                if PlaylistDeleteSwipe.commits(wasOpen: open, translation: x, rowWidth: rowWidth) {
                    settle(false)
                    remove()
                } else {
                    settle(PlaylistDeleteSwipe.opens(wasOpen: open, translation: x, projected: projected))
                }
            }, cancelled: { settle(open) }))
            .transition(.asymmetric(insertion: .identity, removal: .move(edge: .leading).combined(with: .opacity)))
            .accessibilityAction(named: Text("Xóa khỏi danh sách phát"), remove)
            .onDisappear { if open { revealed.wrappedValue = nil } }
    }
}

struct PlaylistEpisodeRow: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    var playlist: [SpotifyPodcastEpisode]?
    var mixedSelection: (rows: [PlaylistDraftItem], id: Int)?
    var onPlay: (() -> Void)?

    var body: some View {
        let downloaded = store.isPodcastDownloaded(episode.id)
        HStack(spacing: 12) {
            Button {
                onPlay?()
                if let mixedSelection { store.playMixedPlaylist(mixedSelection.rows, startingAt: mixedSelection.id) }
                else { store.playPodcast(episode, playlist: playlist) }
            } label: {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 6, fallbackIcon: "mic")
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(episode.title).font(.body).lineLimit(1)
                        Text(episode.show?.title ?? "Podcast")
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            CircularDownloadButton(
                isDownloaded: downloaded,
                progress: store.podcastDownloadProgress[episode.id],
                accent: store.accentColor,
                size: 28
            ) {
                store.downloadPodcast(episode)
            }
            .accessibilityLabel(downloaded ? "Đã tải xuống" : "Tải tập podcast")
            SpotifyEpisodeOptions(store: store, episode: episode,
                                  onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                                  onDetails: { store.openPodcastEpisode(episode, playlist: playlist, mixedSelection: mixedSelection) })
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

struct MixedPlaylistRows: View {
    @ObservedObject var store: PlayerStore
    let rows: [PlaylistDraftItem]
    var onInfo: ((TrackItem) -> Void)?
    var onPlay: (() -> Void)?
    var remove: ((PlaylistDraftItem) -> Void)?

    var body: some View {
        LazyVStack(spacing: 4) {
            ForEach(rows) { item in
                if let track = item.track {
                    LibraryTrackRows(store: store, tracks: [track], onInfo: onInfo,
                                     onRemoveFromPlaylist: remove.map { handler in { _ in handler(item) } },
                                     playSelection: { play(item) })
                } else if let episode = item.episode {
                    PlaylistEpisodeRow(store: store, episode: episode, mixedSelection: (rows, item.id), onPlay: onPlay)
                        .playlistDeleteSwipe(enabled: remove != nil) { remove?(item) }
                }
            }
        }
    }

    private func play(_ item: PlaylistDraftItem) {
        onPlay?()
        store.playMixedPlaylist(rows, startingAt: item.id)
    }
}

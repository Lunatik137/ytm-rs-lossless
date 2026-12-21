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

let playlistDetailSurface = Color(hex: 0x101115)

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
        return VStack(spacing: 0) {
            HStack {
                PlaylistIconButton(icon: "chevron.left", title: "Quay lại", action: onBack)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    playlistHeader
                    controls()
                        .padding(.horizontal, 18)
                    content()
                        .environment(\.playlistSwipeRow, $revealedRow)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: tracks.count + episodesCount)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await onRefresh() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { bounds in
                ZStack(alignment: .top) {
                    playlistDetailSurface
                    LinearGradient(
                        colors: [
                            artworkPalette?.primary ?? Color(hex: 0x42454D),
                            artworkPalette?.secondary ?? Color(hex: 0x292C33)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .opacity(0.65)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.16),
                                .init(color: .black.opacity(0.65), location: 0.48),
                                .init(color: .black.opacity(0.16), location: 0.82),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .frame(height: min(440, bounds.size.height * 0.9))
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .task(id: request) {
            let palette = await request.source.palette()
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                artworkPalette = palette
            }
        }
    }

    @ViewBuilder private var cover: some View {
        let size: CGFloat = dynamicTypeSize.isAccessibilitySize ? 128 : 112
        if let onCover {
            Button {
                if armed { armed = false; onCover() }
                else { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { armed = true } }
            } label: {
                artwork(size)
                    .blur(radius: armed ? 4 : 0)
                    .overlay {
                        if armed {
                            Color.black.opacity(0.38)
                            Image(systemName: "pencil").font(.title).foregroundStyle(.white)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(armed ? "Mở trình chỉnh sửa ảnh bìa" : "Hiện nút sửa ảnh bìa")
            .task(id: armed) {
                guard armed else { return }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                armed = false
            }
        } else {
            artwork(size)
        }
    }

    private var playlistHeader: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                cover
                    .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 6)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                        .onTapGesture { onEdit?() }
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline.weight(.medium))
                    }
                    Text(trackSummary).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .onTapGesture { onEdit?() }
            }
        }
        .padding(.horizontal, 18)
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
                    .foregroundStyle(AppColors.spotifyGreen)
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
                        .foregroundColor(selected.contains(item.id) ? AppColors.spotifyGreen : .secondary)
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
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    var playlist: [SpotifyPodcastEpisode]?
    var mixedSelection: (rows: [PlaylistDraftItem], id: Int)?
    var onPlay: (() -> Void)?

    var body: some View {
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

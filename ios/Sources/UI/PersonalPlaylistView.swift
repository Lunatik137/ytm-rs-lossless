import SwiftUI

struct PersonalPlaylistView: View {
    private enum Panel: String, Identifiable {
        case actions, edit, add, share
        var id: Self { self }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let playlistID: UUID

    @State private var panel: Panel?
    @State private var afterActions: (() -> Void)?
    @State private var editingCover = false
    @State private var details: TrackItem?
    @State private var suggestionOffset = 0
    @State private var refreshingSuggestions = false
    @State private var error: String?

    var body: some View {
        if let playlist = library.playlists.first(where: { $0.id == playlistID }) {
            PlaylistDetailPage(title: playlist.title, subtitle: "Danh sách phát cá nhân", description: playlist.description,
                               tracks: playlist.tracks, episodesCount: playlist.episodes.count,
                               source: playlist.artworkSource, onBack: store.closeCollection) { size in
                Button { editingCover = true } label: {
                    PlaylistCover(playlist: playlist, size: size, platform: store.platform)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .frame(width: 30, height: 30)
                                .playerGlass(cornerRadius: 10)
                                .padding(6)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chỉnh sửa ảnh bìa")
            } controls: {
                playlistControls(playlist)
            } content: {
                if !playlist.tracks.isEmpty {
                    LazyVStack(spacing: 4) {
                        LibraryTrackRows(store: store, tracks: playlist.tracks, onInfo: { details = $0 },
                                         onPlay: { try? library.recordPlaylistPlayback(playlist.id) })
                    }
                }
                if !playlist.episodes.isEmpty {
                    SectionHeaderView(title: "Tập podcast")
                    ForEach(playlist.episodes) { episode in
                        Button {
                            store.openPodcastEpisode(episode)
                        } label: {
                            HStack(spacing: 12) {
                                AsyncArtworkView(urlString: episode.artwork, cornerRadius: 8, fallbackIcon: "mic")
                                    .frame(width: 48, height: 48)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(episode.title).lineLimit(2)
                                    if let show = episode.show { Text(show.title).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 16)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button { panel = .add } label: {
                    Label("Thêm bài hát", systemImage: "plus")
                        .font(.headline)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 48)
                        .foregroundStyle(Color(hex: 0x12141B))
                        .background(.white, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 18)

                suggestions(for: playlist)
            }
            .tint(store.accentColor)
            .sheet(item: $details) { TrackActionsSheet(store: store, track: $0) }
            .sheet(item: $panel, onDismiss: advancePanel) { destination in
                switch destination {
                case .actions:
                    actions(for: playlist)
                case .edit:
                    PlaylistForm(library: library, draft: playlist, platform: store.platform)
                case .add:
                    LibraryCatalogPicker(store: store, library: library, mode: store.platform, playlistID: playlistID)
                case .share:
                    PlaylistShareSheet(content: PlaylistShareContent(playlist: playlist))
                }
            }
            .fullScreenCover(isPresented: $editingCover) {
                PlaylistForm(library: library, draft: playlist, platform: store.platform, coverOnly: true)
            }
            .libraryError($error)
            .task {
                if suggestionCandidates(for: playlist).isEmpty {
                    await store.loadHome(force: false)?.value
                }
            }
        } else {
            Button("Quay lại", action: store.closeCollection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: 0x101115))
        }
    }

    private func playlistControls(_ playlist: PersonalPlaylist) -> some View {
        HStack(spacing: 10) {
            PlaylistIconButton(icon: "square.and.arrow.up", title: "Chia sẻ playlist") { panel = .share }
            PlaylistIconButton(icon: "ellipsis", title: "Tùy chọn playlist") { panel = .actions }
            Spacer(minLength: 2)
            Button {
                panel = .edit
            } label: {
                Text("Chỉnh sửa")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 13)
                    .frame(minHeight: 44)
                    .playerGlass(cornerRadius: 15, interactive: true)
            }
            .buttonStyle(.plain)
            if !playlist.tracks.isEmpty {
                PlaylistIconButton(icon: "play.fill", title: "Phát playlist") {
                    try? library.recordPlaylistPlayback(playlist.id)
                    store.playQueue(playlist.tracks)
                }
            }
        }
    }

    private func suggestions(for playlist: PersonalPlaylist) -> some View {
        let candidates = suggestionCandidates(for: playlist)
        let offset = candidates.isEmpty ? 0 : suggestionOffset % candidates.count
        let visible = (Array(candidates.dropFirst(offset)) + candidates.prefix(offset)).prefix(4)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Bài hát đề xuất")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if refreshingSuggestions || (visible.isEmpty && store.loadingHome) {
                    ProgressView().accessibilityLabel("Đang tải đề xuất")
                } else {
                    PlaylistIconButton(icon: "arrow.clockwise", title: "Làm mới đề xuất") {
                        if candidates.count > 4 {
                            suggestionOffset = (offset + 4) % candidates.count
                        } else {
                            Task {
                                refreshingSuggestions = true
                                defer { refreshingSuggestions = false }
                                await store.loadHome(force: true)?.value
                                suggestionOffset = 0
                            }
                        }
                    }
                }
            }
            if visible.isEmpty && !store.loadingHome && !refreshingSuggestions {
                Text("Chưa có bài hát đề xuất.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(visible, id: \.libraryKey) { track in
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                        .frame(width: 46, height: 46)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(track.artist).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Button {
                        addSuggestion(track)
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Thêm \(track.title) vào playlist")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
    }

    private func suggestionCandidates(for playlist: PersonalPlaylist) -> [TrackItem] {
        let sourceTracks: [TrackItem]
        if store.platform == .SPOTIFY {
            sourceTracks = store.spotifyHome.recommendedTracks + store.spotifyHome.recentlyPlayed
                + store.spotifyLibrary.likedTracks + store.spotifyHome.shelves.flatMap(\.tracks)
        } else {
            sourceTracks = store.ytmHome.quickPicks + store.ytmLibrary.liked + store.ytmHome.shelves.flatMap(\.tracks)
        }
        var seen = Set(playlist.tracks.map(\.libraryKey))
        return sourceTracks.filter { !$0.id.isEmpty && seen.insert($0.libraryKey).inserted }
    }

    private func addSuggestion(_ track: TrackItem) {
        guard let playlist = library.playlists.first(where: { $0.id == playlistID }), !playlist.contains(track) else { return }
        do { try library.toggleTrack(track, in: playlistID) }
        catch { self.error = error.localizedDescription }
    }

    private func actions(for playlist: PersonalPlaylist) -> some View {
        PlaylistActionSheet {
            HStack(spacing: 14) {
                PlaylistCover(playlist: playlist, size: 54, platform: store.platform)
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.title).font(.headline).lineLimit(2)
                    Text(playlist.itemSummary).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 8)

            Divider().padding(.bottom, 4)
            PlaylistActionRow(title: "Chia sẻ", icon: "square.and.arrow.up") { dismissActions { panel = .share } }
            PlaylistActionRow(title: "Thêm bài hát", icon: "plus.circle") { dismissActions { panel = .add } }
            PlaylistActionRow(title: "Tên và mô tả", icon: "pencil") { dismissActions { panel = .edit } }
            PlaylistActionRow(title: "Chỉnh sửa ảnh bìa", icon: "photo") { dismissActions { editingCover = true } }
        }
    }

    private func dismissActions(_ action: @escaping () -> Void) {
        afterActions = action
        panel = nil
    }

    private func advancePanel() {
        let action = afterActions
        afterActions = nil
        action?()
    }
}

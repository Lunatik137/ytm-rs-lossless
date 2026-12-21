import SwiftUI

struct PersonalPlaylistView: View {
    private enum Panel: String, Identifiable {
        case actions, edit, share
        var id: Self { self }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let playlistID: UUID

    @State private var editExpanded = false
    @State private var pendingRemoval: PlaylistDraftItem?
    @State private var itemDraft: PersonalPlaylist?
    @State private var panel: Panel?
    @State private var afterActions: (() -> Void)?
    @State private var editingCover = false
    @State private var details: TrackItem?
    @State private var refresh = 0
    @State private var error: String?

    var body: some View {
        if let playlist = library.playlists.first(where: { $0.id == playlistID }) {
            PlaylistDetailPage(title: playlist.title, subtitle: "Danh sách phát cá nhân", description: playlist.description,
                               tracks: playlist.tracks, episodesCount: playlist.episodes.count,
                               source: playlist.artworkSource, onBack: store.closeCollection,
                               onRefresh: {
                do { try library.reloadPlaylists() } catch { self.error = error.localizedDescription }
                refresh += 1
            }, onEdit: { panel = .edit }, onCover: { editingCover = true }) { size in
                PlaylistCover(playlist: playlist, size: size, platform: store.platform)
            } controls: {
                VStack(spacing: 10) {
                    playlistControls(playlist)
                    if editExpanded {
                        PlaylistEditChoices(expanded: $editExpanded, profile: { panel = .edit },
                                            contents: { itemDraft = playlist })
                    }
                }
                .animation(.easeInOut(duration: 0.18), value: editExpanded)
            } content: {
                if !playlist.tracks.isEmpty {
                    LazyVStack(spacing: 4) {
                        LibraryTrackRows(store: store, tracks: playlist.tracks, onInfo: { details = $0 },
                                         onPlay: { try? library.recordPlaylistPlayback(playlist.id) },
                                         onRemoveFromPlaylist: { track in
                            if let index = playlist.tracks.firstIndex(of: track) {
                                pendingRemoval = PlaylistDraftItem(id: index, track: track, episode: nil)
                            }
                        })
                    }
                }
                if !playlist.episodes.isEmpty {
                    SectionHeaderView(title: "Tập podcast")
                    ForEach(PlaylistRowIndex.rows(playlist.episodes, by: \.id)) { row in
                        let index = row.index
                        let episode = playlist.episodes[index]
                        Button {
                            if episode.hasVideo {
                                try? library.recordPlaylistPlayback(playlist.id)
                                store.playPodcast(episode, playlist: playlist.episodes)
                            } else {
                                store.openPodcastEpisode(episode, playlist: playlist.episodes)
                            }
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
                        .playlistDeleteSwipe {
                            pendingRemoval = PlaylistDraftItem(id: playlist.tracks.count + index, track: nil, episode: episode)
                        }
                    }
                }

                PlaylistAddSection(store: store, mode: store.platform, tracks: playlist.tracks,
                                   episodes: playlist.episodes, refresh: refresh, addTrack: { track in
                    guard let current = library.playlists.first(where: { $0.id == playlistID }), !current.contains(track) else { return }
                    try library.toggleTrack(track, in: playlistID)
                }, addEpisode: { episode in
                    guard let current = library.playlists.first(where: { $0.id == playlistID }), !current.contains(episode) else { return }
                    try library.toggleEpisode(episode, in: playlistID)
                })
            }
            .tint(store.accentColor)
            .sheet(item: $itemDraft) { draft in
                PlaylistItemsEditor(store: store, tracks: draft.tracks, episodes: draft.episodes, separateEpisodes: true) {
                    try library.saveItems($0, original: draft)
                    refresh += 1
                }
            }
            .sheet(item: $details) { TrackActionsSheet(store: store, track: $0) }
            .sheet(item: $panel, onDismiss: advancePanel) { destination in
                switch destination {
                case .actions:
                    actions(for: playlist)
                case .edit:
                    editor(playlist, coverOnly: false)
                case .share:
                    PlaylistShareSheet(content: PlaylistShareContent(playlist: playlist))
                }
            }
            .fullScreenCover(isPresented: $editingCover) {
                editor(playlist, coverOnly: true)
            }
            .appDialog("Xóa khỏi danh sách phát?", message: pendingRemoval?.track?.title ?? pendingRemoval?.episode?.title,
                       isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                       confirmTitle: "Xóa", cancelTitle: "Hủy", role: .destructive) {
                guard let item = pendingRemoval else { return }
                var rows = PlaylistDraftItem.items(tracks: playlist.tracks, episodes: playlist.episodes)
                guard rows.indices.contains(item.id), rows[item.id].uri == item.uri else { return }
                rows.remove(at: item.id)
                do {
                    try library.saveItems(rows, original: playlist)
                    refresh += 1
                } catch { self.error = error.localizedDescription }
            }
            .libraryError($error)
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
            PlaylistEditButton(expanded: $editExpanded)
            if !playlist.tracks.isEmpty {
                PlaylistIconButton(icon: "play.fill", title: "Phát playlist") {
                    try? library.recordPlaylistPlayback(playlist.id)
                    store.playQueue(playlist.tracks)
                }
            } else if let first = playlist.episodes.first {
                PlaylistIconButton(icon: "play.fill", title: "Phát playlist") {
                    try? library.recordPlaylistPlayback(playlist.id)
                    store.playPodcast(first, playlist: playlist.episodes)
                }
            }
        }
    }

    private func editor(_ playlist: PersonalPlaylist, coverOnly: Bool) -> some View {
        PlaylistForm(draft: playlist, platform: store.platform, coverOnly: coverOnly, onDelete: {
            try library.removePlaylist(playlist.id)
            store.closeCollection()
        }, onSave: { draft, _ in
            guard library.playlists.contains(where: { $0.id == playlist.id }) else { throw CocoaError(.fileNoSuchFile) }
            try library.savePlaylist(draft)
        })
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

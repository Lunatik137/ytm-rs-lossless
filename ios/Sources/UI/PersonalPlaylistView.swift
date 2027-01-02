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
    @State private var showingPreview = false
    @State private var showingAddPicker = false
    @State private var confirmingDownload = false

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
                if !playlist.tracks.isEmpty && !playlist.episodes.isEmpty {
                    MixedPlaylistRows(store: store, rows: PlaylistDraftItem.items(tracks: playlist.tracks, episodes: playlist.episodes),
                                      onInfo: { details = $0 }, onPlay: { try? library.recordPlaylistPlayback(playlist.id) },
                                      remove: { pendingRemoval = $0 })
                } else if !playlist.tracks.isEmpty {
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
                if playlist.tracks.isEmpty && !playlist.episodes.isEmpty {
                    SectionHeaderView(title: "Tập podcast")
                    ForEach(PlaylistRowIndex.rows(playlist.episodes, by: \.id)) { row in
                        let index = row.index
                        let episode = playlist.episodes[index]
                        PlaylistEpisodeRow(store: store, episode: episode, playlist: playlist.episodes,
                                           onPlay: { try? library.recordPlaylistPlayback(playlist.id) })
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
            .fullScreenCover(isPresented: $showingPreview) {
                let previewItems = PlaylistDraftItem.items(tracks: playlist.tracks, episodes: playlist.episodes)
                PlaylistTrackPreviewFeedView(store: store, title: playlist.title, items: previewItems)
            }
            .sheet(isPresented: $showingAddPicker) {
                NavigationStack {
                    ScrollView {
                        PlaylistAddSection(
                            store: store,
                            mode: store.platform,
                            tracks: playlist.tracks,
                            episodes: playlist.episodes,
                            refresh: refresh,
                            addTrack: { track in
                                guard let current = library.playlists.first(where: { $0.id == playlistID }), !current.contains(track) else { return }
                                try library.toggleTrack(track, in: playlistID)
                            },
                            addEpisode: { episode in
                                guard let current = library.playlists.first(where: { $0.id == playlistID }), !current.contains(episode) else { return }
                                try library.toggleEpisode(episode, in: playlistID)
                            }
                        )
                        .padding(.top, 12)
                    }
                    .background(playlistDetailSurface.ignoresSafeArea())
                    .navigationTitle("Thêm vào danh sách phát")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Xong") { showingAddPicker = false }
                        }
                    }
                }
                .preferredColorScheme(.dark)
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
            .appDialog(
                "Tải xuống danh sách?",
                message: "Tải \(playlist.tracks.count) bài hát trong “\(playlist.title)” về máy để nghe ngoại tuyến?",
                isPresented: $confirmingDownload,
                confirmTitle: "Tải xuống",
                cancelTitle: "Hủy"
            ) {
                for t in playlist.tracks { store.downloadTrack(t) }
            }
        } else {
            Button("Quay lại", action: store.closeCollection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: 0x101115))
        }
    }

    private func playlistControls(_ playlist: PersonalPlaylist) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                if !playlist.tracks.isEmpty || !playlist.episodes.isEmpty {
                    PlaylistPreviewButton(
                        artworkURL: playlist.tracks.first?.artworkURL ?? playlist.episodes.first?.artwork,
                        fallbackURL: playlist.tracks.first?.youtubeThumbnailURL ?? playlist.episodes.first?.show?.artwork
                    ) {
                        showingPreview = true
                    }
                }
                Button {
                    confirmingDownload = true
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.white.opacity(playlist.tracks.isEmpty ? 0.35 : 0.80))
                        .frame(width: 34, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(playlist.tracks.isEmpty)
                .accessibilityLabel("Tải xuống danh sách")

                Button { panel = .share } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.white.opacity(0.80))
                        .frame(width: 34, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chia sẻ playlist")

                Button { panel = .actions } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.white.opacity(0.80))
                        .frame(width: 34, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tùy chọn playlist")

                Spacer(minLength: 4)

                if !playlist.tracks.isEmpty {
                    PlaylistPrimaryPlaybackControls(store: store, tracks: playlist.tracks) {
                        try? library.recordPlaylistPlayback(playlist.id)
                        if playlist.episodes.isEmpty {
                            let list = store.shuffleEnabled ? playlist.tracks.shuffled() : playlist.tracks
                            store.playQueue(list, startIndex: 0)
                        } else {
                            store.playMixedPlaylist(PlaylistDraftItem.items(tracks: playlist.tracks, episodes: playlist.episodes))
                        }
                    }
                } else if let first = playlist.episodes.first {
                    Button {
                        try? library.recordPlaylistPlayback(playlist.id)
                        store.playPodcast(first, playlist: playlist.episodes)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(store.platform == .SPOTIFY ? .black : .white)
                            .offset(x: 1.5)
                            .frame(width: 52, height: 52)
                            .background(AppColors.providerAccent(store.platform), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    PlaylistPillActionButton(icon: "plus", title: "Thêm") {
                        showingAddPicker = true
                    }
                    PlaylistPillActionButton(icon: "line.3.horizontal", title: "Chỉnh sửa") {
                        itemDraft = playlist
                    }
                    PlaylistPillActionButton(icon: "pencil", title: "Tên và thông tin chi tiết") {
                        panel = .edit
                    }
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

import SwiftUI

struct PersonalPlaylistView: View {
    private enum Panel: String, Identifiable {
        case actions, edit, cover, add, share
        var id: Self { self }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let playlistID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var panel: Panel?
    @State private var nextPanel: Panel?
    @State private var details: TrackItem?

    var body: some View {
        NavigationStack {
            if let playlist = library.playlists.first(where: { $0.id == playlistID }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .center, spacing: 16) {
                            PlaylistCover(playlist: playlist, size: 108)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(playlist.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                Text("\(playlist.tracks.count) bài hát").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 22))
                        .padding(.horizontal, 16)

                        if !playlist.description.isEmpty {
                            Text(playlist.description)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .textSelection(.enabled)
                        }

                        HStack {
                            if !playlist.tracks.isEmpty {
                                Button { store.playQueue(playlist.tracks) } label: {
                                    Label("Phát", systemImage: "play.fill")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button { panel = .add } label: {
                                Label("Thêm bài hát", systemImage: "plus")
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 16)

                        LazyVStack(spacing: 4) {
                            LibraryTrackRows(store: store, tracks: playlist.tracks) { details = $0 }
                        }
                    }
                    .padding(.vertical, 12)
                }
                .navigationTitle("Playlist")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { panel = .share } label: {
                            Image(systemName: "square.and.arrow.up").accessibilityLabel("Chia sẻ playlist")
                        }
                        Button { panel = .actions } label: {
                            Image(systemName: "ellipsis").accessibilityLabel("Tùy chọn playlist")
                        }
                    }
                }
                .sheet(item: $details) { TrackDetailSheet(store: store, track: $0) }
                .sheet(item: $panel, onDismiss: advancePanel) { destination in
                    switch destination {
                    case .actions:
                        actions(for: playlist)
                    case .edit, .cover:
                        PlaylistForm(library: library, draft: playlist, coverOnly: destination == .cover)
                    case .add:
                        LibraryCatalogPicker(store: store, library: library, mode: store.platform, playlistID: playlistID)
                    case .share:
                        PlaylistShareSheet(content: PlaylistShareContent(playlist: playlist))
                    }
                }
            } else {
                Button("Đóng") { dismiss() }
            }
        }
        .tint(store.accentColor)
    }

    private func actions(for playlist: PersonalPlaylist) -> some View {
        PlaylistActionSheet {
            HStack(spacing: 14) {
                PlaylistCover(playlist: playlist, size: 54)
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.title).font(.headline).lineLimit(2)
                    Text("\(playlist.tracks.count) bài hát").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 8)

            Divider().padding(.bottom, 4)
            PlaylistActionRow(title: "Chia sẻ", icon: "square.and.arrow.up") { dismissActions(to: .share) }
            PlaylistActionRow(title: "Thêm bài hát", icon: "plus.circle") { dismissActions(to: .add) }
            PlaylistActionRow(title: "Tên và mô tả", icon: "pencil") { dismissActions(to: .edit) }
            PlaylistActionRow(title: "Đổi ảnh bìa", icon: "photo") { dismissActions(to: .cover) }
        }
    }

    private func dismissActions(to destination: Panel) {
        nextPanel = destination
        panel = nil
    }

    private func advancePanel() {
        guard let nextPanel else { return }
        self.nextPanel = nil
        panel = nextPanel
    }
}

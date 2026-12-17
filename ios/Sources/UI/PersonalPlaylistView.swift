import SwiftUI

struct PersonalPlaylistView: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    let playlistID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var adding = false
    @State private var sharing = false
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
                            Button { adding = true } label: {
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
                        Button { editing = true } label: { Image(systemName: "pencil").accessibilityLabel("Chỉnh sửa playlist") }
                        Button { sharing = true } label: {
                            Image(systemName: "square.and.arrow.up").accessibilityLabel("Chia sẻ playlist")
                        }
                    }
                }
                .sheet(isPresented: $editing) { PlaylistForm(library: library, draft: playlist) }
                .sheet(isPresented: $adding) {
                    LibraryCatalogPicker(store: store, library: library, mode: store.platform, playlistID: playlistID)
                }
                .sheet(item: $details) { TrackDetailSheet(store: store, track: $0) }
                .sheet(isPresented: $sharing) {
                    PlaylistShareSheet(content: PlaylistShareContent(playlist: playlist))
                }
            } else {
                Button("Đóng") { dismiss() }
            }
        }
        .tint(store.accentColor)
    }
}

import SwiftUI

struct PodcastSaveSheet: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @ObservedObject private var library: PersonalLibrary
    @ObservedObject private var podcasts: SpotifyPodcastStore
    @Environment(\.dismiss) private var dismiss
    @State private var height: PresentationDetent = .height(300)
    @State private var selected: Set<UUID>
    @State private var bookmark: Bool?
    @State private var remote: [CardItem] = []
    @State private var pending = Set<String>()
    @State private var creating = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    init(store: PlayerStore, episode: SpotifyPodcastEpisode) {
        self.store = store
        self.episode = episode
        let library = store.spotifyPersonalLibrary
        self.library = library
        self.podcasts = store.spotifyPodcasts
        _selected = State(initialValue: Set(library.playlists.filter { $0.contains(episode) }.map(\.id)))
    }

    private var bookmarked: Bool { bookmark ?? podcasts.savedEpisodeIDs.contains(episode.id) }
    private var expanded: Bool { height == .large }

    var body: some View {
        VStack(spacing: 0) {
            if expanded {
                HStack {
                    Button("Hủy") { dismiss() }
                    Spacer()
                    Button("Xong", action: save)
                }
                .font(.subheadline.bold())
                .padding(.horizontal, 16)
                .frame(height: 44)
            }
            HStack {
                Text("Đã lưu vào").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Danh sách phát mới") { creating = true }
                    .font(.subheadline.bold()).foregroundStyle(AppColors.spotifyGreen)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, expanded ? 6 : 0)
            ScrollView {
                LazyVStack(spacing: 0) {
                    if podcasts.signedIn {
                        destination("Tập của bạn", subtitle: bookmarked ? "Đã lưu" : "Thư viện Spotify",
                                    checked: bookmarked) {
                            tile("bookmark.fill", color: Color(hex: 0x006450), tint: AppColors.spotifyGreen)
                        } action: {
                            bookmark = !bookmarked
                        }
                        Divider().padding(.vertical, 8)
                    }
                    ForEach(library.playlists) { playlist in
                        destination(playlist.title, subtitle: playlist.itemSummary, checked: selected.contains(playlist.id)) {
                            PlaylistCover(playlist: playlist, size: 48, platform: .SPOTIFY)
                        } action: {
                            if selected.remove(playlist.id) == nil { selected.insert(playlist.id) }
                        }
                    }
                    ForEach(remote, id: \.id) { playlist in
                        let added = podcasts.episodePlaylistIDs[episode.id]?.contains(playlist.id) == true
                        destination(playlist.title, subtitle: added ? "Đã thêm" : playlist.subtitle,
                                    checked: added || pending.contains(playlist.id)) {
                            if playlist.thumb == nil {
                                tile("music.note")
                            } else {
                                AsyncArtworkView(urlString: playlist.thumb, cornerRadius: 4)
                                    .frame(width: 48, height: 48)
                            }
                        } action: {
                            if pending.remove(playlist.id) == nil { pending.insert(playlist.id) }
                        }
                        .disabled(added)
                    }
                    if loading { ProgressView().padding() }
                    destination("Danh sách phát mới", subtitle: "", checked: nil) {
                        tile("plus")
                    } action: {
                        creating = true
                    }
                    if !expanded { done }
                }
            }
            if expanded { done }
        }
        .padding(.top, 18)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .disabled(saving)
        .background(Color(hex: 0x1E1E1E).opacity(expanded ? 1 : 0.52).ignoresSafeArea())
        .appSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.height(300), .large], selection: $height)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
        .libraryError($error)
        .onChange(of: podcasts.sessionID) { _ in dismiss() }
        .task {
            guard store.isLibrarySignedIn(on: .SPOTIFY) else { return }
            let cached = store.spotifyLibrary.playlists
            loading = cached.isEmpty
            let cards = cached.isEmpty ? await store.playlists(on: .SPOTIFY) : cached
            var seen = Set(remote.map(\.id))
            remote += cards.filter {
                $0.isRegularPlaylist && !library.isHidden(.providerPlaylist($0, on: .SPOTIFY)) && seen.insert($0.id).inserted
            }
            loading = false
            await podcasts.refreshSavedEpisodes([episode])
        }
        .sheet(isPresented: $creating) {
            PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(
                from: library.playlists.map(\.title) + remote.map(\.title)
            )) { title in
                if store.isLibrarySignedIn(on: .SPOTIFY) {
                    let card = try await store.createPlaylist(title: title, on: .SPOTIFY)
                    remote.insert(card, at: 0)
                    pending.insert(card.id)
                } else {
                    let playlist = PersonalPlaylist(title: title)
                    try library.savePlaylist(playlist)
                    selected.insert(playlist.id)
                }
                height = .large
            }
        }
    }

    private var done: some View {
        Button(action: save) {
            Group {
                if saving { ProgressView().tint(.black) }
                else { Text("Xong").font(.headline).foregroundStyle(.black) }
            }
            .padding(.horizontal, 24)
            .frame(minHeight: 48)
            .background(AppColors.spotifyGreen, in: Capsule())
        }
        .padding(.vertical, 12)
    }

    private func tile(_ icon: String, color: Color = .white.opacity(0.06), tint: Color = .secondary) -> some View {
        Image(systemName: icon).font(.title2).foregroundStyle(tint)
            .frame(width: 48, height: 48).background(color, in: RoundedRectangle(cornerRadius: 4))
    }

    private func destination<Cover: View>(_ title: String, subtitle: String, checked: Bool?,
                                          @ViewBuilder cover: () -> Cover, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                cover().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if let checked {
                    Image(systemName: checked ? "checkmark.circle.fill" : "plus.circle")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(checked ? AppColors.spotifyGreen : Color.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8).contentShape(Rectangle())
        }
        .accessibilityAddTraits(checked == true ? .isSelected : [])
    }

    private func save() {
        guard !saving else { return }
        saving = true
        let session = podcasts.sessionID
        Task {
            defer { saving = false }
            do {
                guard session == podcasts.sessionID else { return }
                if let bookmark, bookmark != podcasts.savedEpisodeIDs.contains(episode.id) {
                    try await podcasts.toggleSavedEpisode(episode)
                }
                for playlist in remote where pending.contains(playlist.id) {
                    guard session == podcasts.sessionID else { return }
                    try await store.addToPlaylist(playlist, episode: episode)
                    pending.remove(playlist.id)
                }
                guard session == podcasts.sessionID else { return }
                try library.setMembership(for: episode, selected: selected)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

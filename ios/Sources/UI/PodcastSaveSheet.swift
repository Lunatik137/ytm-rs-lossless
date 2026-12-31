import SwiftUI

struct PodcastSaveSheet: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @ObservedObject private var library: PersonalLibrary
    @ObservedObject private var podcasts: SpotifyPodcastStore
    @Environment(\.dismiss) private var dismiss
    @State private var height: PresentationDetent = .medium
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

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Hủy") { dismiss() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minHeight: 44)
                Spacer()
                Button("Danh sách phát mới") { creating = true }
                    .font(.subheadline.bold())
                    .foregroundStyle(AppColors.spotifyGreen)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 18)

            HStack {
                Text("Lưu vào")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 10)

            Divider().opacity(0.18)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(library.playlists) { playlist in
                        destination(
                            playlist.title,
                            subtitle: playlist.tracks.isEmpty && playlist.episodes.isEmpty ? "Trống" : playlist.itemSummary,
                            badge: nil,
                            checked: selected.contains(playlist.id)
                        ) {
                            PlaylistCover(playlist: playlist, size: 48, platform: .SPOTIFY)
                        } action: {
                            if selected.remove(playlist.id) == nil { selected.insert(playlist.id) }
                        }
                    }
                    ForEach(remote, id: \.id) { playlist in
                        let added = podcasts.episodePlaylistIDs[episode.id]?.contains(playlist.id) == true
                        destination(
                            playlist.title,
                            subtitle: added ? "Đã thêm" : (playlist.subtitle.isEmpty ? "Danh sách phát" : playlist.subtitle),
                            badge: nil,
                            checked: added || pending.contains(playlist.id)
                        ) {
                            if playlist.thumb == nil {
                                tile("music.note")
                            } else {
                                AsyncArtworkView(urlString: playlist.thumb, cornerRadius: 6)
                                    .frame(width: 48, height: 48)
                            }
                        } action: {
                            if pending.remove(playlist.id) == nil { pending.insert(playlist.id) }
                        }
                        .disabled(added)
                    }
                    if podcasts.signedIn {
                        destination(
                            "Tập của bạn",
                            subtitle: "\(podcasts.savedEpisodeIDs.count) tập",
                            badge: "Mặc định",
                            checked: bookmarked
                        ) {
                            tile("bookmark.fill", color: Color(hex: 0x006450), tint: AppColors.spotifyGreen)
                        } action: {
                            bookmark = !bookmarked
                        }
                    }
                    if loading { ProgressView().padding(.vertical, 16) }
                }
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
            done
        }
        .padding(.top, 14)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .disabled(saving)
        .background(Color(hex: 0x1A1B1E).ignoresSafeArea())
        .appSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large], selection: $height)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving)
        .libraryError($error)
        .onChange(of: podcasts.sessionID) { _ in dismiss() }
        .task {
            guard store.isLibrarySignedIn(on: .SPOTIFY) else { return }
            loading = true
            let cards = await store.editablePlaylists(on: .SPOTIFY)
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

    private func tile(_ icon: String, color: Color = .white.opacity(0.08), tint: Color = .secondary) -> some View {
        Image(systemName: icon).font(.title3).foregroundStyle(tint)
            .frame(width: 48, height: 48).background(color, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func destination<Cover: View>(_ title: String, subtitle: String, badge: String?, checked: Bool?,
                                          @ViewBuilder cover: () -> Cover, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                cover().accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if let badge {
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let checked {
                    Image(systemName: checked ? "checkmark.circle.fill" : "plus.circle")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(checked ? AppColors.spotifyGreen : Color.white.opacity(0.68))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 10).contentShape(Rectangle())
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

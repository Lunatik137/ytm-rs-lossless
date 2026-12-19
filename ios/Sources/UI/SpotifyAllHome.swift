import SwiftUI

struct SpotifyAllHome: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingHistory = false
    @State private var pickedHistoryItem: Shortcut?

    private enum Shortcut: Identifiable {
        case track(TrackItem), playlist(CardItem), show(SpotifyPodcastShow), episode(SpotifyPodcastListeningEntry)

        var id: String {
            switch self {
            case .track(let track): return track.libraryKey
            case .playlist(let playlist): return "playlist:\(playlist.id)"
            case .show(let show): return "show:\(show.id)"
            case .episode(let entry): return "episode:\(entry.id)"
            }
        }

        var title: String {
            switch self {
            case .track(let track): return track.title
            case .playlist(let playlist): return playlist.title
            case .show(let show): return show.title
            case .episode(let entry): return entry.episode.title
            }
        }

        var artwork: String? {
            switch self {
            case .track(let track): return track.artworkURL
            case .playlist(let playlist): return playlist.thumb
            case .show(let show): return show.artwork
            case .episode(let entry): return entry.episode.artwork ?? entry.episode.show?.artwork
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let artworkSize = min(174, max(108, width * 0.35))
            let home = store.spotifyHome
            let playlists = store.spotifyLibrary.playlists.filter(\.isRegularPlaylist)
                .filter { !store.spotifyPersonalLibrary.isHidden(.providerPlaylist($0, on: .SPOTIFY)) }
            let history = listeningHistory(home.recentlyPlayed)
            let shortcuts = shortcuts(for: home, history: history, playlists: playlists)
            let shows = podcasts.feed?.shows ?? []
            let videos = podcasts.feed?.recommendedShorts ?? []
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if let error = store.error {
                        ErrorBannerView(message: error) { store.refreshAll() }.padding(.horizontal, 16)
                    }
                    if !shortcuts.isEmpty { shortcutGrid(shortcuts) }
                    if !history.isEmpty { recentShelf(history) }
                    if !shows.isEmpty { showShelf(shows, artworkSize: artworkSize) }
                    if !home.recommendedTracks.isEmpty { listeningShelf(home.recommendedTracks, width: width) }
                    ForEach(Array(home.shelves.enumerated()), id: \.offset) { _, shelf in
                        let cards = shelf.cards.filter { $0.track == nil }
                        if !cards.isEmpty { cardShelf(homeTitle(shelf.title), cards: cards, artworkSize: artworkSize) }
                    }
                    if !playlists.isEmpty {
                        cardShelf("Playlist của bạn", cards: playlists, artworkSize: artworkSize)
                    }
                    let artists = (store.providerArtists[.SPOTIFY] ?? []).map(\.card)
                    if !artists.isEmpty {
                        cardShelf("Nghệ sĩ bạn theo dõi", cards: artists, artworkSize: artworkSize)
                    }
                    if let featured = home.shelves.lazy.flatMap(\.cards).first(where: \.isRegularPlaylist) {
                        VStack(alignment: .leading, spacing: 10) {
                            heading("Playlist nổi bật")
                            SpotifyHomeFeaturedPlaylist(playlist: featured) { store.openCard(featured) }
                                .padding(.horizontal, 16)
                        }
                    }
                    if let video = videos.first {
                        VStack(alignment: .leading, spacing: 10) {
                            heading("Video podcast")
                            SpotifyPodcastVideoCard(store: store, podcasts: podcasts, episode: video) {
                                store.openPodcastShorts(videos, startingAt: video.id)
                            }
                            .padding(.horizontal, 16)
                            .onDisappear {
                                if podcasts.previewID == video.id { podcasts.stopPreview() }
                            }
                        }
                        PodcastShortShelf(store: store, videos: videos, horizontalInset: 16)
                    }
                    if shortcuts.isEmpty && shows.isEmpty && home.shelves.isEmpty {
                        if store.loadingHome || podcasts.loadingFeed {
                            ProgressView("Đang tải trang chủ…").frame(maxWidth: .infinity).padding(20)
                        } else if store.error == nil {
                            ErrorBannerView(message: "Chưa tải được nội dung Spotify.") {
                                Task { await refresh() }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 22)
            }
        }
        .task(id: podcasts.sessionID) {
            async let feed: Void = podcasts.refreshFeed(force: false)
            async let artists: Void = store.refreshLibraryArtists()
            _ = await (feed, artists)
        }
        .onDisappear { podcasts.stopPreview() }
        .refreshable { await refresh() }
        .sheet(isPresented: $showingHistory, onDismiss: {
            if let item = pickedHistoryItem {
                pickedHistoryItem = nil
                open(item)
            }
        }) {
            NavigationStack {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(listeningHistory(store.spotifyHome.recentlyPlayed)) { item in
                            Button {
                                pickedHistoryItem = item
                                showingHistory = false
                            } label: {
                                HStack(spacing: 12) {
                                    AsyncArtworkView(urlString: item.artwork, cornerRadius: 8)
                                        .frame(width: 46, height: 46)
                                    Text(item.title).font(.subheadline).lineLimit(2)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .navigationTitle("Nghe gần đây")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Đóng") { showingHistory = false } }
                }
            }
        }
    }

    private func listeningHistory(_ providerTracks: [TrackItem]) -> [Shortcut] {
        let episodes = podcasts.listeningHistory.map(Shortcut.episode)
        let tracks = (store.recentlyPlayedSpotifyTracks + providerTracks).map(Shortcut.track)
        var seen = Set<String>()
        return (episodes + tracks).filter { seen.insert($0.id).inserted }
    }

    private func shortcuts(for home: SpotifyHomeResponse, history: [Shortcut], playlists: [CardItem]) -> [Shortcut] {
        var choices = Array(history.prefix(2))
        if let show = podcasts.followed?.first ?? podcasts.feed?.shows.first { choices.append(.show(show)) }
        choices += playlists.prefix(2).map(Shortcut.playlist)
        choices += home.recommendedTracks.map(Shortcut.track)
        var seen = Set<String>()
        return Array(choices.lazy.filter { seen.insert($0.id).inserted }.prefix(6))
    }

    private func shortcutGrid(_ choices: [Shortcut]) -> some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
            ForEach(choices) { shortcut in
                Button { open(shortcut) } label: {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: shortcut.artwork, cornerRadius: 9)
                            .frame(width: 42, height: 42)
                        Text(shortcut.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(minHeight: 56)
                    .background(Color(hex: 0x242B35), in: RoundedRectangle(cornerRadius: 13))
                    .contentShape(RoundedRectangle(cornerRadius: 13))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
    }

    private func open(_ shortcut: Shortcut) {
        switch shortcut {
        case .track(let track): store.playTrack(track)
        case .playlist(let playlist): store.openCard(playlist)
        case .show(let show): store.openPodcastShow(show)
        case .episode(let entry): store.playPodcast(entry.episode)
        }
    }

    private func recentShelf(_ history: [Shortcut]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nghe gần đây").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Xem tất cả") { showingHistory = true }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(history.prefix(12)) { item in
                        Button { open(item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                AsyncArtworkView(urlString: item.artwork, cornerRadius: 10)
                                    .frame(width: 102, height: 102)
                                Text(item.title).font(.caption.weight(.semibold)).lineLimit(1)
                                if case .episode(let entry) = item {
                                    ProgressView(value: entry.fraction).tint(store.accentColor)
                                        .accessibilityLabel("Tiến độ tập podcast")
                                }
                            }
                            .frame(width: 102, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func showShelf(_ shows: [SpotifyPodcastShow], artworkSize: CGFloat) -> some View {
        let cards = shows.map { show in
            CardItem(title: show.title, subtitle: show.publisher, thumb: show.artwork, kind: "show", id: show.id)
        }
        return VStack(alignment: .leading, spacing: 10) {
            heading("Khám phá chương trình podcast")
            CardShelfRow(cards: cards, artworkSize: artworkSize) { card in
                if let show = shows.first(where: { $0.id == card.id }) { store.openPodcastShow(show) }
            }
        }
    }

    private func listeningShelf(_ tracks: [TrackItem], width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Bắt đầu nghe")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(Array(stride(from: 0, to: tracks.count, by: 3)), id: \.self) { start in
                        VStack(spacing: 2) {
                            LibraryTrackRows(store: store, tracks: Array(tracks[start..<min(start + 3, tracks.count)]))
                        }
                        .frame(width: max(0, min(440, width - 36)))
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func cardShelf(_ title: String, cards: [CardItem], artworkSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading(title)
            CardShelfRow(cards: cards, artworkSize: artworkSize) { store.openCard($0) }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 16)
    }

    private func homeTitle(_ title: String) -> String {
        switch title.lowercased() {
        case "popular albums": return "Album nổi tiếng"
        case "popular albums and singles": return "Album và đĩa đơn nổi tiếng"
        case "popular artists": return "Nghệ sĩ phổ biến"
        case "recommended radio": return "Đài phát đề xuất"
        case "charts": return "Bảng xếp hạng"
        case "made for you", "for you": return "Dành cho bạn"
        case "new releases for you": return "Mới phát hành dành cho bạn"
        case "top hits playlists": return "Playlist thịnh hành"
        case "chill & late night": return "Nhạc thư giãn"
        case "trending picks": return "Đang thịnh hành"
        case "jump back in": return "Nghe tiếp"
        default: return title
        }
    }

    private func refresh() async {
        let home = store.refreshAll()
        async let feed: Void = podcasts.refreshFeed()
        async let artists: Void = store.refreshLibraryArtists()
        await home.value
        _ = await (feed, artists)
    }
}

private struct SpotifyHomeFeaturedPlaylist: View {
    let playlist: CardItem
    let open: () -> Void
    @State private var palette: ArtworkPalette?

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                AsyncArtworkView(urlString: playlist.thumb, cornerRadius: 12, fallbackIcon: "music.note.list")
                    .frame(width: 82, height: 82)
                VStack(alignment: .leading, spacing: 7) {
                    Text(playlist.title).font(.headline).lineLimit(2)
                    if !playlist.subtitle.isEmpty {
                        Text(playlist.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Label("Mở playlist", systemImage: "arrow.right").font(.caption.weight(.semibold))
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(15)
            .background {
                RoundedRectangle(cornerRadius: 17)
                    .fill((palette?.secondary ?? Color(hex: 0x343F56)).opacity(0.78))
            }
            .contentShape(RoundedRectangle(cornerRadius: 17))
        }
        .buttonStyle(.plain)
        .task(id: playlist.thumb) {
            let result = await PlaylistArtworkSource(url: playlist.thumb).palette()
            if !Task.isCancelled { palette = result }
        }
    }
}

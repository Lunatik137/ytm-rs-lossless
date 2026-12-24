import SwiftUI

struct SpotifyAllHome: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
            let mergedShelves = home.shelves.filter { shelf in
                !(shelf.title == "Nghe gần đây" && !history.isEmpty)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if let error = store.error, shortcuts.isEmpty, history.isEmpty, home.shelves.isEmpty, shows.isEmpty, videos.isEmpty {
                        ErrorBannerView(message: error) { store.refreshAll() }.padding(.horizontal, 16)
                    }
                    if !shortcuts.isEmpty { shortcutGrid(shortcuts) }
                    if !history.isEmpty { recentShelf(history) }
                    if !shows.isEmpty { showShelf(shows, artworkSize: artworkSize) }
                    if !home.recommendedTracks.isEmpty { listeningShelf(home.recommendedTracks, width: width) }
                    ForEach(mergedShelves) { shelf in
                        let cards = shelf.cards.filter { $0.track == nil }
                        if !cards.isEmpty { cardShelf(shelf.title, cards: cards, artworkSize: artworkSize) }
                    }
                    if !playlists.isEmpty {
                        cardShelf("Playlist của bạn", cards: playlists, artworkSize: artworkSize)
                    }
                    let artists = (store.providerArtists[.SPOTIFY] ?? []).map(\.card)
                    if !artists.isEmpty {
                        cardShelf("Nghệ sĩ bạn theo dõi", cards: artists, artworkSize: artworkSize)
                    }
                    let libraryPlaylistIDs = Set(playlists.map(\.id))
                    let featured = mergedShelves.lazy.flatMap(\.cards)
                        .first(where: { $0.isRegularPlaylist && !libraryPlaylistIDs.contains($0.id) })
                        ?? mergedShelves.lazy.flatMap(\.cards).first(where: \.isRegularPlaylist)
                    if let featured {
                        VStack(alignment: .leading, spacing: 10) {
                            heading("Playlist nổi bật")
                            SpotifyHomeFeaturedPlaylist(playlist: featured) { store.openCard(featured) }
                                .padding(.horizontal, 16)
                        }
                    }
                    if let video = videos.first {
                        VStack(alignment: .leading, spacing: 10) {
                            heading("Video podcast")
                            SpotifyPodcastVideoCard(store: store, podcasts: podcasts, episode: video)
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
            if store.providerArtists[.SPOTIFY] == nil { await store.refreshLibraryArtists() }
            await feed
        }
        .onDisappear { podcasts.stopPreview() }
        .refreshable { await refresh() }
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
        return Array(choices.filter { seen.insert($0.id).inserted }.prefix(6))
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
                Button("Xem tất cả") {
                    podcasts.stopPreview()
                    store.showingSpotifyHistory = true
                }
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

    private func refresh() async {
        store.loadLibrary(force: false, on: .SPOTIFY)
        Task(priority: .utility) { await podcasts.refreshFeed() }
        Task(priority: .utility) { await store.refreshLibraryArtists(onlyIfStale: true) }
        await store.refreshHomePage()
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

struct SpotifyRecentScreen: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    @ObservedObject var library: PersonalLibrary
    @State private var musicOnly = true
    @State private var filter: Activity?
    @State private var expanded = Set<String>()

    private enum Activity: String, CaseIterable {
        case saved = "Đã lưu"
        case played = "Đã nghe"
    }

    private struct Row: Identifiable {
        let id: String
        let date: Date?
        let title: String
        let subtitle: String
        let artwork: String?
        let saved: Bool
        var playlist: PersonalPlaylist?
        var tracks: [TrackItem] = []
        let open: () -> Void
    }

    private var rows: [Row] {
        var result: [Row] = []
        let liked = store.spotifyLibrary.likedTracks
        let savedKeys = Set(liked.map(\.libraryKey))
        let history = store.recentlyPlayedSpotifyTracks + store.spotifyHome.recentlyPlayed
        let tracks = filter == .saved ? liked : history
        var seen = Set<String>()
        var albums: [String: Int] = [:]
        for track in tracks where seen.insert(track.libraryKey).inserted {
            let date = filter == .saved ? nil : store.spotifyPlayDates[track.libraryKey]
            if let date, let album = track.album, !album.isEmpty {
                let key = "\(Calendar.current.startOfDay(for: date)):\(track.artist):\(album)"
                if let index = albums[key] {
                    result[index].tracks.append(track)
                } else {
                    albums[key] = result.count
                    result.append(Row(id: "album:\(key)", date: date, title: album,
                                      subtitle: "Album · \(track.artist)", artwork: track.artworkURL,
                                      saved: false, tracks: [track], open: { store.playTrack(track) }))
                }
            } else {
                result.append(Row(id: track.libraryKey, date: date, title: track.title,
                                  subtitle: "Bài hát · \(track.artist)", artwork: track.artworkURL,
                                  saved: savedKeys.contains(track.libraryKey), open: { store.playTrack(track) }))
            }
        }
        if !musicOnly {
            for entry in podcasts.listeningHistory {
                let episode = entry.episode
                let saved = podcasts.isSaved(episode, in: library)
                if filter == .saved && !saved { continue }
                result.append(Row(id: "episode:\(entry.id)", date: entry.playedAt, title: episode.title,
                                  subtitle: episode.show?.title ?? "Podcast", artwork: episode.artwork ?? episode.show?.artwork,
                                  saved: saved, open: { store.playPodcast(episode) }))
            }
        }
        for list in library.playlists {
            if musicOnly && list.tracks.isEmpty && !list.episodes.isEmpty { continue }
            let dates = library.playlistDates(list.id)
            for action in Activity.allCases where filter == nil || filter == action {
                if action == .played && dates.played == nil { continue }
                let played = action == .played
                result.append(Row(id: "\(action):\(list.id)", date: played ? dates.played : dates.added,
                                  title: list.title, subtitle: played ? "Đã phát · Danh sách phát" : "Danh sách phát · \(list.itemSummary)",
                                  artwork: nil, saved: !played, playlist: list, tracks: list.tracks,
                                  open: { store.openPersonalPlaylist(list.id) }))
            }
        }
        if filter == .saved {
            for card in store.spotifyLibrary.playlists where card.isRegularPlaylist &&
                !library.isHidden(.providerPlaylist(card, on: .SPOTIFY)) {
                result.append(Row(id: "playlist:\(card.id)", date: nil, title: card.title,
                                  subtitle: card.subtitle.isEmpty ? "Danh sách phát" : card.subtitle,
                                  artwork: card.thumb, saved: true, open: { store.openCard(card) }))
            }
        }
        return result
    }

    var body: some View {
        let days = SpotifyRecentDay.grouped(rows) { $0.date }
        VStack(spacing: 0) {
            Text("Gần đây").font(.subheadline.bold())
                .frame(maxWidth: .infinity).frame(height: 48)
                .overlay(alignment: .leading) {
                    Button { store.showingSpotifyHistory = false } label: {
                        Image(systemName: "chevron.left").font(.headline)
                            .frame(width: 44, height: 44).background(Color.white.opacity(0.08), in: Circle())
                    }
                    .accessibilityLabel("Quay lại")
                }
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if musicOnly || filter != nil {
                        Button { musicOnly = false; filter = nil } label: {
                            Image(systemName: "xmark").frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.09), in: Circle())
                        }
                        .accessibilityLabel("Bỏ bộ lọc")
                    }
                    chip("Nhạc", selected: musicOnly) { musicOnly.toggle() }
                    ForEach(Activity.allCases, id: \.self) { action in
                        chip(action.rawValue, selected: filter == action) { filter = filter == action ? nil : action }
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 16)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if days.isEmpty {
                        Text("Chưa có hoạt động phù hợp").foregroundStyle(.secondary)
                    }
                    ForEach(days) { day in
                        Text(heading(day.id)).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        ForEach(day.items) { row in
                            recentRow(row)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .id("\(musicOnly)-\(filter?.rawValue ?? "")")
        }
        .buttonStyle(.plain)
        .foregroundColor(.white)
        .background(Color(hex: 0x121212).ignoresSafeArea())
        .onAppear {
            if store.recentlyPlayedSpotifyTracks.isEmpty && store.spotifyHome.recentlyPlayed.isEmpty {
                musicOnly = false
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline).padding(.horizontal, 12).frame(minHeight: 32)
                .foregroundColor(selected ? .black : .white)
                .background(selected ? AppColors.spotifyGreen : Color.white.opacity(0.09), in: Capsule())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func heading(_ date: Date?) -> String {
        guard let date else { return "Chưa rõ ngày" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Hôm nay" }
        if calendar.isDateInYesterday(date) { return "Hôm qua" }
        return "Ngày \(calendar.component(.day, from: date)) Thg \(calendar.component(.month, from: date)), \(calendar.component(.year, from: date))"
    }

    private func recentRow(_ row: Row) -> some View {
        let isExpanded = expanded.contains(row.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button {
                    if row.playlist != nil || row.tracks.isEmpty { row.open() } else { store.playQueue(row.tracks) }
                } label: {
                    HStack(spacing: 12) {
                        if let playlist = row.playlist {
                            PlaylistCover(playlist: playlist, size: 64, platform: .SPOTIFY)
                        } else {
                            AsyncArtworkView(urlString: row.artwork, cornerRadius: 4).frame(width: 64, height: 64)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(row.title).font(.body).lineLimit(2)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                if row.saved {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(AppColors.spotifyGreen)
                                }
                                Text(row.playlist != nil || row.tracks.isEmpty ? row.subtitle : "\(row.subtitle) · Đã phát \(row.tracks.count) bài hát")
                                    .foregroundStyle(.secondary).lineLimit(2)
                            }.font(.subheadline)
                        }
                        Spacer(minLength: 0)
                        if row.tracks.isEmpty { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                    }.contentShape(Rectangle())
                }
                if !row.tracks.isEmpty {
                    Button {
                        if isExpanded { expanded.remove(row.id) } else { expanded.insert(row.id) }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up.circle" : "chevron.down.circle")
                            .font(.title3).foregroundStyle(.secondary).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(isExpanded ? "Thu gọn" : "Xem danh sách bài hát")
                }
            }
            if isExpanded {
                ForEach(row.tracks, id: \.libraryKey) { track in
                    Button { store.playTrack(track) } label: {
                        Label(track.title, systemImage: "music.note").font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                    }.padding(.leading, 36)
                }
            }
        }
    }
}

import SwiftUI

struct PlaylistAddSection: View {
    @ObservedObject var store: PlayerStore
    let mode: PlatformMode
    let tracks: [TrackItem]
    let episodes: [SpotifyPodcastEpisode]
    let refresh: Int
    let addTrack: (TrackItem) async throws -> Void
    let addEpisode: (SpotifyPodcastEpisode) async throws -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingPicker = false
    @State private var pool: [TrackItem] = []
    @State private var rotation = 0
    @State private var offset = 0
    @State private var loading = true
    @State private var adding: String?
    @State private var error: String?

    private var candidates: [TrackItem] {
        PlaylistSuggestions.candidates(pool, excluding: tracks, mode: mode)
    }

    var body: some View {
        let available = candidates
        VStack(alignment: .leading, spacing: 16) {
            pill("Thêm vào danh sách phát này", icon: true) { showingPicker = true }
                .disabled(adding != nil)
            Text("Các bài hát được đề xuất").font(.headline).padding(.top, 14)
            if available.isEmpty {
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Chưa tìm thấy bài mới. Thử làm mới hoặc tìm kiếm bài hát.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(PlaylistSuggestions.page(available, offset: offset), id: \.libraryKey) { track in
                PlaylistAddRow(title: track.title, subtitle: track.artist, artwork: track.artworkURL,
                               fallback: track.youtubeThumbnailURL, busy: adding == track.libraryKey,
                               play: { store.playTrack(track) }, add: { add(track) })
                    .transition(.asymmetric(insertion: .opacity,
                                            removal: .offset(y: -145).combined(with: .opacity)))
                    .disabled(adding != nil)
            }
            pill("Làm mới") {
                if available.count > 5 {
                    offset = (offset + 5) % available.count
                } else {
                    rotation += 1
                }
            }.disabled(loading || adding != nil)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.43, dampingFraction: 0.79), value: tracks.count)
        .padding(.horizontal, 16)
        .task(id: [refresh, rotation]) {
            loading = true
            let suggestions = await store.playlistSuggestions(for: tracks, on: mode, rotation: rotation + refresh)
            guard !Task.isCancelled else { return }
            if !suggestions.isEmpty || pool.isEmpty { pool = suggestions }
            offset = 0
            loading = false
        }
        .sheet(isPresented: $showingPicker) {
            PlaylistAddPicker(store: store, podcasts: store.spotifyPodcasts, mode: mode,
                              suggestions: available, tracks: tracks, episodes: episodes,
                              addTrack: addTrack, addEpisode: addEpisode)
        }
        .libraryError($error)
    }

    private func pill(_ title: String, icon: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if icon { Image(systemName: "plus") }
                Text(title).font(.subheadline.bold())
            }
            .foregroundStyle(.black).padding(.horizontal, 17).padding(.vertical, 9)
            .background(.white, in: Capsule()).frame(minHeight: 44)
        }.buttonStyle(.plain).frame(maxWidth: .infinity)
    }

    private func add(_ track: TrackItem) {
        guard adding == nil else { return }
        let availableCount = candidates.count
        adding = track.libraryKey
        Task {
            defer { adding = nil }
            do {
                try await addTrack(track)
                if availableCount <= 1 { rotation += 1 }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}

private struct PlaylistAddRow: View {
    let title: String
    let subtitle: String
    let artwork: String?
    var fallback: String?
    var busy = false
    var added = false
    let play: () -> Void
    let add: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: play) {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: artwork, cornerRadius: 5, fallbackURLString: fallback)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.body)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }
            Button(action: add) {
                Group {
                    if busy { ProgressView() }
                    else { Image(systemName: added ? "checkmark.circle.fill" : "plus.circle").font(.title2) }
                }.frame(width: 44, height: 44)
            }
            .foregroundStyle(added ? Color.green : Color.white.opacity(0.72))
            .accessibilityLabel(added ? "Đã thêm \(title)" : "Thêm \(title)")
            .disabled(added || busy)
        }.buttonStyle(.plain)
    }
}

private struct PlaylistAddPicker: View {
    enum Category: String, Hashable {
        case songs = "Bài hát", recent = "Mới phát gần đây", episodes = "Tập"
        case albums = "Album", playlists = "Danh sách phát", artists = "Nghệ sĩ", podcasts = "Podcast"
    }
    struct Request: Equatable {
        var term: String
        var category: Category
        var card: CardItem?
        var show: SpotifyPodcastShow?
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let mode: PlatformMode
    let suggestions: [TrackItem]
    let tracks: [TrackItem]
    let episodes: [SpotifyPodcastEpisode]
    let addTrack: (TrackItem) async throws -> Void
    let addEpisode: (SpotifyPodcastEpisode) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var searching = false
    @State private var category = Category.songs
    @State private var query = ""
    @State private var card: CardItem?
    @State private var show: SpotifyPodcastShow?
    @State private var results = SearchResponse()
    @State private var shows: [SpotifyPodcastShow] = []
    @State private var episodeResults: [SpotifyPodcastEpisode] = []
    @State private var loading = false
    @State private var added = Set<String>()
    @State private var saving: String?
    @State private var error: String?

    private var request: Request {
        Request(term: query.trimmingCharacters(in: .whitespacesAndNewlines), category: category, card: card, show: show)
    }

    var body: some View {
        let pending = request
        VStack(spacing: 18) {
            Text(card?.title ?? show?.title ?? (searching ? "Tìm" : "Thêm vào danh sách phát"))
                .font(.headline).lineLimit(1).padding(.horizontal, 46)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .leading) {
                    if searching {
                        Button(action: back) {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                                .playerGlass(cornerRadius: 22, interactive: true)
                        }.accessibilityLabel("Quay lại")
                    }
                }
            if card == nil && show == nil && (!searching || !pending.term.isEmpty) { filters }
            if searching && pending.term.isEmpty {
                Spacer()
                Text("Phát nội dung bạn thích").font(.title3.bold())
                Text("Tìm nội dung bất kỳ.").foregroundStyle(.secondary)
                Spacer()
            } else if loading {
                ProgressView().frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 16) { rows }
                }.scrollDismissesKeyboard(.interactively)
            }
            if card == nil && show == nil { searchBar }
        }
        .padding(.horizontal, 16).padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x1C1C20).ignoresSafeArea())
        .preferredColorScheme(.dark).buttonStyle(.plain)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(saving != nil)
        .task(id: pending) { await load(pending) }
        .libraryError($error)
    }

    private var filters: some View {
        var options: [Category] = searching ? [.songs, .albums, .playlists, .artists] : [.songs, .recent]
        if mode == .SPOTIFY {
            if searching { options.append(.podcasts) }
            options.append(.episodes)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(options, id: \.self) { option in
                    Button { category = option } label: {
                        Text(option.rawValue).font(.subheadline).padding(.horizontal, 15).padding(.vertical, 8)
                            .foregroundStyle(category == option ? Color.black : .white)
                            .background(category == option ? store.accentColor : Color.white.opacity(0.08), in: Capsule())
                    }
                }
            }
        }
    }

    private var searchBar: some View {
        HStack {
            if searching {
                TextField("Tìm kiếm", text: $query).focused($focused).submitLabel(.search)
                    .autocorrectionDisabled().tint(store.accentColor)
                if !query.isEmpty {
                    Button { query = ""; focused = true } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Xóa từ khóa")
                }
            } else {
                Button {
                    category = .songs
                    searching = true
                } label: {
                    Label("Bạn muốn thêm bài hát nào?", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 48).background(Color.white.opacity(0.06), in: Capsule())
        .onChange(of: searching) { focused = $0 }
    }

    private func back() {
        if card != nil || show != nil { card = nil; show = nil }
        else { searching = false; query = ""; category = .songs }
    }

    @ViewBuilder private var rows: some View {
        if show != nil || category == .episodes {
            if episodeResults.isEmpty { empty }
            ForEach(episodeResults) { episode in
                let key = "episode:" + episode.id
                PlaylistAddRow(title: episode.title, subtitle: episode.show?.title ?? episode.releaseDate,
                               artwork: episode.artwork, busy: saving == key,
                               added: added.contains(key) || episodes.contains { $0.id == episode.id },
                               play: { dismiss(); store.openPodcastEpisode(episode) },
                               add: { insert(key) { try await addEpisode(episode) } })
            }
        } else if category == .podcasts {
            if shows.isEmpty { empty }
            ForEach(shows) { item in
                link(item.title, item.publisher, item.artwork) { focused = false; show = item }
            }
        } else if category == .songs || category == .recent || card != nil {
            let source = !searching && category == .songs ? suggestions : results.tracks + results.videos
            let songs = PlaylistSuggestions.candidates(source, excluding: [], mode: mode)
            if songs.isEmpty { empty }
            ForEach(songs, id: \.libraryKey) { song in
                PlaylistAddRow(title: song.title, subtitle: song.artist, artwork: song.artworkURL,
                               fallback: song.youtubeThumbnailURL, busy: saving == song.libraryKey,
                               added: added.contains(song.libraryKey) || tracks.contains { $0.libraryKey == song.libraryKey },
                               play: { store.playTrack(song) },
                               add: { insert(song.libraryKey) { try await addTrack(song) } })
            }
        } else {
            let cards = category == .albums ? results.albums : category == .artists ? results.artists : results.playlists
            if cards.isEmpty { empty }
            ForEach(cards, id: \.id) { item in
                link(item.title, item.subtitle, item.thumb) { focused = false; card = item }
            }
        }
    }

    private var empty: some View {
        Text("Không có kết quả.").foregroundStyle(.secondary).padding()
    }

    private func link(_ title: String, _ subtitle: String, _ url: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                AsyncArtworkView(urlString: url, cornerRadius: 5).frame(width: 48, height: 48)
                VStack(alignment: .leading) {
                    Text(title)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }.lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
            }
        }
    }

    private func insert(_ key: String, action: @escaping () async throws -> Void) {
        guard saving == nil, !added.contains(key) else { return }
        saving = key
        Task {
            defer { saving = nil }
            do { try await action(); added.insert(key) }
            catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    private func load(_ pending: Request) async {
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        var response = SearchResponse()
        var series: [SpotifyPodcastShow] = []
        var items: [SpotifyPodcastEpisode] = []
        do {
            if let card = pending.card {
                response.tracks = try await store.playlistContents(card, on: mode).tracks
            } else if let show = pending.show {
                items = try await podcasts.episodes(for: show, offset: 0).items
            } else if pending.term.isEmpty {
                if pending.category == .episodes {
                    await podcasts.refreshFeed(force: false)
                    items = podcasts.listeningHistory.map(\.episode) + podcasts.latest + (podcasts.feed?.episodes ?? [])
                } else if pending.category == .recent {
                    response.tracks = store.playlistRecent(on: mode)
                }
            } else {
                try await Task.sleep(nanoseconds: mode == .SPOTIFY ? 300_000_000 : 280_000_000)
                switch pending.category {
                case .podcasts: series = try await podcasts.search(pending.term, offset: 0).items
                case .episodes: items = try await store.playlistEpisodes(matching: pending.term)
                default: response = try await store.searchLibraryCatalog(pending.term, on: mode)
                }
            }
        } catch {
            if !Task.isCancelled && pending == request { self.error = error.localizedDescription }
        }
        guard !Task.isCancelled, pending == request else { return }
        results = response
        shows = series
        var seen = Set<String>()
        episodeResults = items.filter { seen.insert($0.id).inserted }
    }
}

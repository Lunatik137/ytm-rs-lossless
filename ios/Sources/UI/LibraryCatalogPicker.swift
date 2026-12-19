import SwiftUI

struct LibraryCatalogPicker: View {
    private enum TrackDestination {
        case local(UUID)
        case provider(CollectionDetail)
    }
    private struct Request: Equatable {
        let term: String
        let mode: PlatformMode
        let retry: Int
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    private let destination: TrackDestination?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var artistSearchFocused: Bool
    let mode: PlatformMode
    @State private var query = ""
    @State private var retry = 0
    @State private var results = SearchResponse()
    @State private var completedRequest: Request?
    @State private var searchFailed = false
    @State private var selected: [SavedArtist] = []
    @State private var savingArtists = false
    @State private var addedTracks = Set<String>()
    @State private var addingTrack = false
    @State private var artistSuggestions: [PlatformMode: [CardItem]] = [:]
    @State private var nextArtistPage: String?
    @State private var discoveryIndex = 0
    @State private var loadedArtistPages = Set<String>()
    @State private var loadingMoreArtists = false
    @State private var artistPageTask: Task<Void, Never>?
    @State private var error: String?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var request: Request { Request(term: term, mode: mode, retry: retry) }
    private var ready: Bool { completedRequest == request }
    private var discoveryQueries: [String] {
        switch mode {
        case .SPOTIFY:
            return ["genre:v-pop", "genre:pop", "genre:k-pop", "genre:j-pop"]
        case .YOUTUBE:
            return ["nhạc việt", "Vietnamese pop", "K-pop", "J-pop"]
        }
    }
    private var hasMoreArtists: Bool {
        term.isEmpty ? discoveryIndex < discoveryQueries.count : nextArtistPage != nil
    }
    private var knownArtists: [CardItem] { suggestedArtists + (artistSuggestions[mode] ?? []) }

    private var suggestedArtists: [CardItem] {
        let shelves = mode == .SPOTIFY ? store.spotifyHome.shelves : store.ytmHome.shelves
        let saved = library.visibleArtists(including: store.syncedArtists)
            .filter { $0.platform == mode }.map(\.card)
        return saved + shelves.flatMap(\.cards).filter { $0.kind == "artist" }
    }

    init(store: PlayerStore, library: PersonalLibrary, mode: PlatformMode, playlistID: UUID?) {
        self.store = store
        self.library = library
        destination = playlistID.map(TrackDestination.local)
        self.mode = mode
    }

    init(store: PlayerStore, playlist: CollectionDetail) {
        self.store = store
        library = store.library(on: playlist.platform)
        mode = playlist.platform
        destination = .provider(playlist)
    }

    var body: some View {
        let activeRequest = request
        let suggestionMode: PlatformMode? = term.isEmpty ? mode : nil
        return Group {
            if let destination {
                trackPicker(destination)
            } else {
                artistPicker
                    .task { await store.refreshLibraryArtists() }
                    .task(id: suggestionMode) {
                        if let suggestionMode { await fillArtistSuggestions(for: suggestionMode) }
                    }
            }
        }
        .tint(store.accentColor)
        .interactiveDismissDisabled(savingArtists || addingTrack)
        .libraryError($error)
        .task(id: activeRequest) { await search(activeRequest) }
        .onDisappear { artistPageTask?.cancel() }
    }

    private func trackPicker(_ destination: TrackDestination) -> some View {
        NavigationStack {
            VStack(spacing: 12) {
                TextField("Tìm bài hát", text: $query)
                    .submitLabel(.search)
                    .padding(12)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)

                ScrollView {
                    catalogResults {
                        trackResults(destination)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 8)
            .navigationTitle("Thêm bài hát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() }.disabled(addingTrack) }
            }
        }
    }

    private var artistPicker: some View {
        VStack(spacing: 0) {
            artistHeader
            ScrollView {
                VStack(spacing: 14) {
                    if !selected.isEmpty {
                        selectedArtists
                    }
                    catalogResults {
                        artistResults
                            .transition(reduceMotion ? .opacity : .offset(y: 14).combined(with: .opacity))
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                artistFooter
            }
        }
        .frame(maxWidth: 660)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(
                colors: [Color(hex: 0x172030), Color(hex: 0x0D1018), Color(hex: 0x0D1018)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
    }

    private var artistHeader: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 48, height: 44)
                        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 15))
                }
                .accessibilityLabel("Đóng")

                Spacer()

                Text(mode == .SPOTIFY ? "Spotify" : "YouTube Music")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Text("Chọn nghệ sĩ bạn thích")
                .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.semibold))
                    .accessibilityHidden(true)
                TextField("Tìm nghệ sĩ", text: $query, prompt: Text("Tìm nghệ sĩ").foregroundColor(Color(hex: 0x4D5769)))
                    .focused($artistSearchFocused)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { artistSearchFocused = false }
                if !query.isEmpty {
                    Button { query = ""; artistSearchFocused = true } label: {
                        Image(systemName: "xmark.circle.fill")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Xóa từ khóa")
                }
            }
            .foregroundStyle(Color(hex: 0x172030))
            .tint(Color(hex: 0x1B5A66))
            .padding(.leading, 15)
            .padding(.trailing, query.isEmpty ? 15 : 4)
            .frame(minHeight: 48)
            .background(Color(hex: 0xE3E9F4), in: RoundedRectangle(cornerRadius: 15))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var artistFooter: some View {
        Button {
            if selected.isEmpty {
                dismiss()
            } else {
                Task { await saveArtists() }
            }
        } label: {
            HStack(spacing: 8) {
                Text(savingArtists ? "Đang lưu…" : "Xong")
                    .fontWeight(.bold)
                if !selected.isEmpty {
                    Text("\(selected.count)")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.13), in: Capsule())
                }
            }
            .foregroundStyle(Color(hex: 0x102832))
            .padding(.horizontal, 28)
            .frame(minWidth: 144, minHeight: 50)
            .background(Color(hex: 0x91E2D4), in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .disabled(savingArtists)
        .accessibilityHint(selected.isEmpty ? "Đóng màn hình" : "Lưu nghệ sĩ đã chọn")
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color(hex: 0x111722))
    }

    private var selectedArtists: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(selected) { artist in
                    Button { toggle(artist) } label: {
                        Label(artist.card.title, systemImage: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.09), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Bỏ chọn \(artist.card.title)")
                }
            }
            .padding(.horizontal, 18)
        }
    }

    @ViewBuilder
    private func catalogResults<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if !term.isEmpty && !ready {
            ProgressView().padding(36)
                .accessibilityLabel("Đang tìm kiếm")
        } else if !term.isEmpty && searchFailed {
            message("Không thể tìm kiếm. Hãy kiểm tra kết nối rồi thử lại.")
            Button("Thử lại") { retry += 1 }
        } else {
            content()
        }
    }

    private var artistResults: some View {
        let local = term.isEmpty ? knownArtists : knownArtists.filter {
            ArtistSearchPage.name($0.title, startsWith: term)
        }
        let remote = ready ? results.artists : []
        let cards = term.isEmpty ? local + remote : remote + local
        let artists = ArtistSearchPage.ranked(cards, for: term).map { SavedArtist(platform: mode, card: $0) }
        let columns = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top),
                            count: dynamicTypeSize.isAccessibilitySize ? 2 : 3)
        let savedIDs = Set(library.visibleArtists(including: store.syncedArtists).map(\.id))
        let selectedIDs = Set(selected.map(\.id))
        return LazyVStack {
            if artists.isEmpty {
                if !hasMoreArtists {
                    message(term.isEmpty ? "Nhập tên để tìm nghệ sĩ muốn lưu." : "Không tìm thấy nghệ sĩ.")
                }
            } else {
                LazyVGrid(columns: columns, spacing: 25) {
                    ForEach(artists) { artist in
                        artistCell(artist, saved: savedIDs.contains(artist.id), chosen: selectedIDs.contains(artist.id))
                    }
                }
                .padding(.horizontal, 18)
            }
            if ready && hasMoreArtists {
                let page = nextArtistPage
                let index = discoveryIndex
                Button {
                    loadMoreArtists(after: page, discoveryIndex: index)
                } label: {
                    if loadingMoreArtists {
                        ProgressView().padding(8)
                    } else {
                        Text("Xem thêm nghệ sĩ").font(.subheadline.weight(.semibold)).padding(8)
                    }
                }
                .disabled(loadingMoreArtists)
                .task(id: "\(index):\(page ?? "")") { loadMoreArtists(after: page, discoveryIndex: index) }
            }
        }
    }

    private func artistCell(_ artist: SavedArtist, saved: Bool, chosen: Bool) -> some View {
        Button { toggle(artist) } label: {
            VStack(spacing: 9) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 0, fallbackIcon: "person.fill")
                            .clipShape(Circle())
                    }
                    .overlay {
                        if chosen {
                            Circle().strokeBorder(Color(hex: 0x91E2D4), lineWidth: 3)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if chosen || saved {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Color(hex: 0x102832))
                                .frame(width: 28, height: 28)
                                .background(Color(hex: chosen ? 0x91E2D4 : 0xCCD6E5), in: Circle())
                                .padding(2)
                                .background(Color(hex: 0x101723), in: Circle())
                                .accessibilityHidden(true)
                        }
                    }
                    .scaleEffect(chosen && !reduceMotion ? 1.05 : 1)
                    .offset(y: chosen && !reduceMotion ? -4 : 0)
                Text(artist.card.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saved)
        .accessibilityValue(saved ? "Đã lưu" : chosen ? "Đã chọn" : "Chưa chọn")
    }

    @ViewBuilder
    private func trackResults(_ destination: TrackDestination) -> some View {
        let source = term.isEmpty ? (mode == .SPOTIFY ? store.spotifyHome.recommendedTracks : store.ytmHome.quickPicks) : results.tracks + results.videos
        let existing: Set<String>
        let provider: Bool
        switch destination {
        case .local(let id):
            existing = Set(library.playlists.first { $0.id == id }?.tracks.map(\.libraryKey) ?? [])
            provider = false
        case .provider(let playlist):
            existing = Set(playlist.tracks.map(\.libraryKey)).union(addedTracks)
            provider = true
        }
        var seen = Set<String>()
        let tracks = source.filter { !$0.id.isEmpty && seen.insert($0.libraryKey).inserted }
        if tracks.isEmpty {
            message(term.isEmpty ? "Nhập tên bài hát hoặc nghệ sĩ để tìm." : "Không tìm thấy bài hát.")
        }
        LazyVStack(spacing: 4) {
            ForEach(tracks, id: \.libraryKey) { track in
                let added = existing.contains(track.libraryKey)
                Button {
                    switch destination {
                    case .local(let id):
                        do { try library.toggleTrack(track, in: id) }
                        catch { self.error = error.localizedDescription }
                    case .provider(let playlist):
                        Task { await addTrack(track, to: playlist) }
                    }
                } label: {
                    HStack(spacing: 12) {
                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title).foregroundStyle(.primary).lineLimit(1)
                            Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                            .font(.title3)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(provider && (addingTrack || added))
                .accessibilityValue(added ? "Đã thêm" : "Chưa thêm")
            }
        }
    }

    private func addTrack(_ track: TrackItem, to playlist: CollectionDetail) async {
        guard !addingTrack, track.libraryPlatform == playlist.platform else { return }
        addingTrack = true
        defer { addingTrack = false }
        do {
            try await store.addToPlaylist(playlist.playlistCard, track: track)
            addedTracks.insert(track.libraryKey)
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).padding(24)
    }

    private func fillArtistSuggestions(for source: PlatformMode) async {
        let recent = source == .SPOTIFY
            ? store.spotifyHome.recentlyPlayed.map(\.artist)
            : store.recentlyPlayedYouTubeArtists
        let starterNames = ["Shiki", "Obito", "JustaTee", "BigDaddy", "tlinh", "SOOBIN", "Vũ.", "Orange",
                            "HIEUTHUHAI", "Sơn Tùng M-TP", "Mỹ Tâm", "Đen", "Hoàng Thùy Linh", "MIN"]
        var known = suggestedArtists + (artistSuggestions[source] ?? [])
        var seen = Set(known.map { $0.title.lowercased() })
        let featured = source == .SPOTIFY ? store.spotifyHome.recommendedTracks : store.ytmHome.quickPicks
        let names = starterNames + recent + featured.map(\.artist)

        for name in names where !name.isEmpty && seen.insert(name.lowercased()).inserted {
            guard !Task.isCancelled, source == mode, term.isEmpty else { return }
            guard let response = try? await store.searchLibraryArtists(name, on: source),
                  !Task.isCancelled, source == mode, term.isEmpty,
                  let artist = response.artists.first(where: {
                      !$0.id.isEmpty && $0.title.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                  }),
                  !known.contains(where: { $0.id == artist.id }) else { continue }
            known.append(artist)
            artistSuggestions[source, default: []].append(artist)
        }
    }

    private func search(_ pending: Request) async {
        guard !Task.isCancelled, pending == request else { return }
        artistPageTask?.cancel()
        nextArtistPage = nil
        discoveryIndex = 0
        loadedArtistPages.removeAll()
        loadingMoreArtists = false
        if pending.term.isEmpty {
            completedRequest = pending
            searchFailed = false
            results = SearchResponse()
            return
        }
        completedRequest = nil
        searchFailed = false
        do {
            try await Task.sleep(nanoseconds: 240_000_000)
            let response: SearchResponse
            let continuation: String?
            if destination == nil {
                let page = try await store.searchLibraryArtists(pending.term, on: pending.mode)
                response = SearchResponse(query: pending.term, artists: page.artists)
                continuation = page.continuation
            } else {
                response = try await store.searchLibraryCatalog(pending.term, on: pending.mode)
                continuation = nil
            }
            guard !Task.isCancelled, pending == request else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.74)) {
                results = response
                nextArtistPage = continuation
                completedRequest = pending
            }
        } catch {
            guard !Task.isCancelled, pending == request else { return }
            let matches = destination == nil ? knownArtists.filter { ArtistSearchPage.name($0.title, startsWith: pending.term) } : []
            results = SearchResponse(query: pending.term, artists: matches)
            searchFailed = matches.isEmpty
            completedRequest = pending
        }
    }

    private func loadMoreArtists(after token: String?, discoveryIndex index: Int) {
        guard ready, hasMoreArtists, !loadingMoreArtists, token == nextArtistPage, index == discoveryIndex else { return }
        let pending = request
        let isDiscovering = pending.term.isEmpty
        let query = isDiscovering ? discoveryQueries[index] : pending.term
        loadingMoreArtists = true
        artistPageTask = Task {
            do {
                let page = try await store.searchLibraryArtists(query, on: pending.mode, continuation: token)
                guard !Task.isCancelled, pending == request, completedRequest == pending else { return }
                var ids = Set(results.artists.map(\.id))
                results.artists.append(contentsOf: page.artists.filter { ids.insert($0.id).inserted })
                if let token { loadedArtistPages.insert(token) }
                nextArtistPage = page.continuation.flatMap { loadedArtistPages.contains($0) ? nil : $0 }
                if isDiscovering && nextArtistPage == nil {
                    discoveryIndex += 1
                    loadedArtistPages.removeAll()
                }
                loadingMoreArtists = false
            } catch {
                guard !Task.isCancelled, pending == request, completedRequest == pending else { return }
                loadingMoreArtists = false
                self.error = error.localizedDescription
            }
        }
    }

    private func toggle(_ artist: SavedArtist) {
        guard !savingArtists else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.55)) {
            if let index = selected.firstIndex(where: { $0.id == artist.id }) {
                selected.remove(at: index)
            } else {
                selected.append(artist)
            }
        }
    }

    private func saveArtists() async {
        guard !savingArtists else { return }
        savingArtists = true
        defer { savingArtists = false }
        do {
            try await store.addLibraryArtists(selected, on: mode)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            let saved = Set((store.providerArtists[mode] ?? []).map(\.id))
            selected.removeAll { saved.contains($0.id) }
            self.error = error.localizedDescription
        }
    }
}

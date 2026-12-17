import SwiftUI
import UniformTypeIdentifiers

struct LibraryScreen: View {
    private enum Panel: Identifiable {
        case actions, entryActions(Entry), create, createOnProvider(PlatformMode), playlist(UUID)

        enum ID: Hashable {
            case actions, entryActions(LibraryEntryID), create, createOnProvider(PlatformMode), playlist(UUID)
        }

        var id: ID {
            switch self {
            case .actions: return .actions
            case .entryActions(let entry): return .entryActions(entry.id)
            case .create: return .create
            case .createOnProvider(let platform): return .createOnProvider(platform)
            case .playlist(let id): return .playlist(id)
            }
        }
    }

    private enum Entry: Identifiable {
        case playlist(PersonalPlaylist)
        case providerPlaylist(CardItem, PlatformMode)
        case artist(SavedArtist)

        var id: LibraryEntryID {
            switch self {
            case .playlist(let playlist): return .playlist(playlist.id)
            case .providerPlaylist(let card, let platform): return .providerPlaylist(card, on: platform)
            case .artist(let artist): return .artist(artist.id)
            }
        }

        var title: String {
            switch self {
            case .playlist(let playlist): return playlist.title
            case .providerPlaylist(let card, _): return card.title
            case .artist(let artist): return artist.card.title
            }
        }

        var deleteTitle: String {
            switch self {
            case .playlist: return "Xóa playlist"
            case .providerPlaylist: return "Ẩn khỏi thư viện"
            case .artist: return "Bỏ nghệ sĩ"
            }
        }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    @State private var showingDownloads = false
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var panel: Panel?
    @State private var afterPanelDismiss: (() -> Void)?
    @State private var choosingArtists = false
    @State private var importing = false
    @State private var error: String?
    @State private var playlistToDelete: PersonalPlaylist?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var signedIn: Bool { store.platform == .SPOTIFY ? store.spotifySignedIn : store.ytmSignedIn }

    var body: some View {
        let downloadsOnly = showingDownloads
        return VStack(alignment: .leading, spacing: 12) {
            header

            List {
                if library.loadError != nil {
                    Text("Không thể đọc thư viện trên thiết bị.")
                        .foregroundStyle(.secondary)
                        .padding(16)
                        .libraryListRow()
                }
                if showingDownloads {
                    downloadsContent
                } else {
                    content
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.refreshDownloads()
                if !downloadsOnly {
                    await store.refreshAll().value
                }
            }
        }
        .padding(.top, 8)
        .sheet(item: $panel, onDismiss: handlePanelDismissal) { panel in
            switch panel {
            case .actions:
                addActions
            case .entryActions(let entry):
                entryActions(entry)
            case .create:
                PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: library.playlists.map(\.title))) { name in
                    let playlist = PersonalPlaylist(title: name)
                    try library.savePlaylist(playlist)
                    afterPanelDismiss = {
                        showingDownloads = false
                        query = ""
                        searching = false
                        self.panel = .playlist(playlist.id)
                    }
                }
            case .createOnProvider(let mode):
                let playlists = mode == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
                PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: playlists.map(\.title))) { title in
                    try await store.createPlaylist(title: title, on: mode, firstTrack: nil)
                }
            case .playlist(let id):
                PersonalPlaylistView(store: store, library: library, playlistID: id)
            }
        }
        .fullScreenCover(isPresented: $choosingArtists) {
            LibraryCatalogPicker(store: store, library: library, mode: store.platform, playlistID: nil)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.spotubePlaylist]) { result in
            do {
                let id = try library.importPlaylist(from: result.get())
                panel = .playlist(id)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .confirmationDialog("Xóa playlist?", isPresented: Binding(
            get: { playlistToDelete != nil },
            set: { if !$0 { playlistToDelete = nil } }
        ), titleVisibility: .visible, presenting: playlistToDelete) { playlist in
            Button("Xóa playlist", role: .destructive) {
                updateLibrary { try library.removePlaylist(playlist.id) }
            }
        } message: { playlist in
            Text("Xóa “\(playlist.title)” khỏi thư viện Spotube?")
        }
        .libraryError($error)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(showingDownloads ? "Nhạc đã tải" : "Thư viện")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    showingDownloads.toggle()
                } label: {
                    Image(systemName: showingDownloads ? "arrow.uturn.backward" : "arrow.down.to.line")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(showingDownloads ? "Về thư viện" : "Nhạc đã tải")
                Button {
                    searching.toggle()
                    searchFocused = searching
                    if !searching { query = "" }
                } label: {
                    Image(systemName: searching ? "xmark" : "magnifyingglass")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(searching ? "Đóng tìm kiếm" : "Tìm trong thư viện")
                Button {
                    searchFocused = false
                    panel = .actions
                } label: {
                    Image(systemName: "plus")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .background(store.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityLabel("Thêm vào thư viện")
            }
            .buttonStyle(.plain)

            if searching {
                TextField("Tìm bài hát, playlist hoặc nghệ sĩ", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .padding(12)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(.horizontal, 16)
    }

    private var addActions: some View {
        PlaylistActionSheet {
            Text("Thêm vào thư viện")
                .font(.system(.title2, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 5)
            PlaylistActionRow(title: "Tạo danh sách phát", subtitle: "Lưu và sắp xếp các bài hát trong Spotube.",
                              icon: "music.note.list") {
                dismissActions { panel = .create }
            }
            if signedIn {
                PlaylistActionRow(title: store.platform == .SPOTIFY ? "Tạo trên Spotify" : "Tạo trên YouTube Music",
                                  icon: "cloud") {
                    let mode = store.platform
                    dismissActions { panel = .createOnProvider(mode) }
                }
            }
            PlaylistActionRow(title: "Thêm nghệ sĩ", icon: "person.badge.plus") {
                dismissActions { choosingArtists = true }
            }
            PlaylistActionRow(title: "Nhập playlist", icon: "square.and.arrow.down") {
                dismissActions { importing = true }
            }
            if library.hasHiddenPlaylists(on: store.platform) {
                PlaylistActionRow(title: "Hiện lại playlist đã ẩn", icon: "eye") {
                    let platform = store.platform
                    dismissActions { updateLibrary { try library.restoreHiddenPlaylists(on: platform) } }
                }
            }
            if !signedIn {
                PlaylistActionRow(title: "Đăng nhập dịch vụ nhạc", icon: "person.crop.circle") {
                    dismissActions { store.openLogin(store.platform) }
                }
            }
        }
    }

    private func dismissActions(_ action: @escaping () -> Void) {
        afterPanelDismiss = action
        panel = nil
    }

    private func handlePanelDismissal() {
        let action = afterPanelDismiss
        afterPanelDismiss = nil
        action?()
    }

    @ViewBuilder
    private var content: some View {
        let platform = store.platform
        let providerCards = platform == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
        var providerIDs = Set<LibraryEntryID>()
        let providerPlaylists = providerCards.filter { card in
            let id = LibraryEntryID.providerPlaylist(card, on: platform)
            return card.isRegularPlaylist && !library.isHidden(id)
                && matches(card.title, card.subtitle) && providerIDs.insert(id).inserted
        }.map { Entry.providerPlaylist($0, platform) }
        let playlists = library.playlists.filter { matches($0.title, $0.description) }.map(Entry.playlist) + providerPlaylists
        let artists = library.artists.filter { matches($0.card.title) }.map(Entry.artist)
        let pinned = (playlists + artists).filter { library.isPinned($0.id) }
        let unpinnedPlaylists = playlists.filter { !library.isPinned($0.id) }
        let unpinnedArtists = artists.filter { !library.isPinned($0.id) }
        let tracks = term.isEmpty ? [] : matchingTracks(in: store.downloadedTracks + library.playlists.flatMap(\.tracks))

        if !pinned.isEmpty {
            SectionHeaderView(title: "Đã ghim").libraryListRow()
            ForEach(pinned, content: entryRow)
        }

        if !unpinnedPlaylists.isEmpty {
            SectionHeaderView(title: "Danh sách phát").libraryListRow()
            ForEach(unpinnedPlaylists, content: entryRow)
        }

        if !tracks.isEmpty {
            SectionHeaderView(title: "Bài hát").libraryListRow()
            LibraryTrackRows(store: store, tracks: tracks)
                .libraryListRow()
        }

        if !unpinnedArtists.isEmpty || term.isEmpty {
            SectionHeaderView(title: "Nghệ sĩ").libraryListRow()
            ForEach(unpinnedArtists, content: entryRow)
            if term.isEmpty {
                Button { choosingArtists = true } label: {
                    libraryRow("Thêm nghệ sĩ", subtitle: nil) {
                        Image(systemName: "person.badge.plus")
                            .frame(width: 56, height: 56)
                            .background(.white.opacity(0.08), in: Circle())
                    }
                }
                .buttonStyle(.plain)
                .libraryListRow()
            }
        }

        if !term.isEmpty && playlists.isEmpty && artists.isEmpty && tracks.isEmpty {
            empty("Không tìm thấy nội dung phù hợp.").libraryListRow()
        } else if term.isEmpty && playlists.isEmpty {
            Button { panel = .create } label: {
                Label("Tạo playlist đầu tiên", systemImage: "plus").padding(16)
            }
            .buttonStyle(.plain)
            .libraryListRow()
        }
    }

    private func entryRow(_ entry: Entry) -> some View {
        let pinned = library.isPinned(entry.id)
        let pinTitle = pinned ? "Bỏ ghim" : "Ghim"
        let pinIcon = pinned ? "pin.slash" : "pin"
        return libraryRow(entry.title, subtitle: subtitle(for: entry), pinned: pinned) {
            entryArtwork(entry)
        }
        .simultaneousGesture(
            LongPressGesture().exclusively(before: TapGesture()).onEnded { gesture in
                switch gesture {
                case .first(true): showEntryActions(entry)
                case .second: open(entry)
                default: break
                }
            }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(entry) }
        .accessibilityAction(named: Text("Tùy chọn")) { showEntryActions(entry) }
        .swipeActions(edge: .leading) {
            Button { updateLibrary { try library.togglePin(entry.id) } } label: {
                Label(pinTitle, systemImage: pinIcon)
            }
            .tint(store.accentColor)
        }
        .swipeActions(edge: .trailing) {
            Button { requestRemoval(entry) } label: {
                Label(entry.deleteTitle, systemImage: "trash")
            }
            .tint(.red)
        }
        .libraryListRow()
    }

    private func showEntryActions(_ entry: Entry) {
        searchFocused = false
        panel = .entryActions(entry)
    }

    private func entryActions(_ entry: Entry) -> some View {
        let pinned = library.isPinned(entry.id)
        return PlaylistActionSheet {
            HStack(spacing: 14) {
                entryArtwork(entry)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).font(.headline)
                    Text(subtitle(for: entry)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, 8)
            Divider()
            PlaylistActionRow(title: pinned ? "Bỏ ghim" : "Ghim", icon: pinned ? "pin.slash" : "pin") {
                dismissActions { updateLibrary { try library.togglePin(entry.id) } }
            }
            PlaylistActionRow(title: entry.deleteTitle, icon: "trash") {
                dismissActions { requestRemoval(entry) }
            }
        }
    }

    @ViewBuilder
    private func entryArtwork(_ entry: Entry) -> some View {
        switch entry {
        case .playlist(let playlist):
            PlaylistCover(playlist: playlist, size: 56)
        case .providerPlaylist(let card, _):
            AsyncArtworkView(urlString: card.thumb, cornerRadius: 10).frame(width: 56, height: 56)
        case .artist(let artist):
            AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 28, fallbackIcon: "person.fill")
                .frame(width: 56, height: 56)
        }
    }

    private func subtitle(for entry: Entry) -> String {
        switch entry {
        case .playlist(let playlist): return "\(playlist.tracks.count) bài hát"
        case .providerPlaylist(_, let platform): return providerName(platform)
        case .artist(let artist): return providerName(artist.platform)
        }
    }

    private func open(_ entry: Entry) {
        switch entry {
        case .playlist(let playlist):
            panel = .playlist(playlist.id)
        case .providerPlaylist(let card, _):
            store.openCard(card)
        case .artist(let artist):
            if artist.platform != store.platform { store.switchPlatform(to: artist.platform) }
            store.openCard(artist.card)
        }
    }

    private func requestRemoval(_ entry: Entry) {
        switch entry {
        case .playlist(let playlist):
            playlistToDelete = playlist
        case .providerPlaylist(let card, let platform):
            updateLibrary { try library.hideProviderPlaylist(card, on: platform) }
        case .artist(let artist):
            updateLibrary { try library.removeArtist(artist) }
        }
    }

    private func updateLibrary(_ change: () throws -> Void) {
        do { try change() }
        catch { self.error = error.localizedDescription }
    }

    private func providerName(_ platform: PlatformMode) -> String {
        platform == .SPOTIFY ? "Spotify" : "YouTube Music"
    }

    @ViewBuilder
    private var downloadsContent: some View {
        let tracks = matchingTracks(in: store.downloadedTracks)
        if tracks.isEmpty {
            empty(term.isEmpty ? "Nhạc bạn tải xuống sẽ xuất hiện ở đây." : "Không tìm thấy bài đã tải.")
                .libraryListRow()
        } else {
            LibraryTrackRows(store: store, tracks: tracks)
                .libraryListRow()
        }
    }

    private func matchingTracks(in candidates: [TrackItem]) -> [TrackItem] {
        var seen = Set<String>()
        return candidates.filter { matches($0.title, $0.artist, $0.album ?? "") && seen.insert($0.libraryKey).inserted }
    }

    private func matches(_ fields: String...) -> Bool {
        if term.isEmpty { return true }
        return fields.joined(separator: " ").range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func libraryRow<Art: View>(_ title: String, subtitle: String?, pinned: Bool = false, @ViewBuilder art: () -> Art) -> some View {
        HStack(spacing: 14) {
            art()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if pinned {
                Image(systemName: "pin.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(store.accentColor)
                    .accessibilityLabel("Đã ghim")
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private func empty(_ message: String) -> some View {
        Text(message)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(24)
    }
}

struct LibraryTrackRows: View {
    @ObservedObject var store: PlayerStore
    let tracks: [TrackItem]
    var onInfo: ((TrackItem) -> Void)?

    var body: some View {
        let downloadedKeys = Set(store.downloadedTracks.map(\.libraryKey))
        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
            let downloaded = downloadedKeys.contains(track.libraryKey)
            TrackRowView(
                track: track,
                highlight: store.currentTrack?.libraryKey == track.libraryKey,
                accent: store.accentColor,
                isDownloaded: downloaded,
                downloadProgress: store.downloadProgress[track.id],
                onDownload: { store.downloadTrack(track) },
                onDeleteDownload: downloaded && track.localPath != nil ? { store.deleteDownload(track.id) } : nil,
                onInfo: {
                    store.probeCurrentTrackSources(force: false)
                    if let onInfo {
                        onInfo(track)
                    } else {
                        store.detailTrack = track
                    }
                }
            ) {
                store.playQueue(tracks, startIndex: index)
            }
        }
    }
}

extension View {
    fileprivate func libraryListRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    func libraryError(_ message: Binding<String?>) -> some View {
        alert("Thư viện", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("Đóng", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

extension CardItem {
    var isRegularPlaylist: Bool {
        kind == "playlist" && !id.isEmpty && !["LM", "VLLM", "collection", "liked"].contains(id)
    }
}

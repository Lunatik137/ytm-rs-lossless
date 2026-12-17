import SwiftUI
import UniformTypeIdentifiers

struct LibraryScreen: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all = "Tất cả"
        case playlists = "Playlist"
        case downloads = "Đã tải"
        case artists = "Nghệ sĩ"

        var id: Self { self }
    }

    private enum Panel: Identifiable {
        case create, createOnProvider(PlatformMode), artists, playlist(UUID)

        var id: String {
            switch self {
            case .create: return "create"
            case .createOnProvider(let mode): return "create:\(mode.rawValue)"
            case .artists: return "artists"
            case .playlist(let id): return id.uuidString
            }
        }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    @State private var filter = Filter.all
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var panel: Panel?
    @State private var importing = false
    @State private var error: String?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var signedIn: Bool { store.platform == .SPOTIFY ? store.spotifySignedIn : store.ytmSignedIn }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Picker("Nội dung thư viện", selection: $filter) {
                ForEach(Filter.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if library.loadError != nil {
                        Text("Không thể đọc thư viện trên thiết bị.")
                            .foregroundStyle(.secondary)
                            .padding(16)
                    }
                    content
                }
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.top, 8)
        .sheet(item: $panel) { panel in
            switch panel {
            case .create:
                PlaylistForm(library: library, draft: PersonalPlaylist(title: ""))
            case .createOnProvider(let mode):
                PlaylistForm(library: library, draft: PersonalPlaylist(title: ""), createRemotely: { title in
                    try await store.createPlaylist(title: title, on: mode, firstTrack: nil)
                })
            case .artists:
                LibraryCatalogPicker(store: store, library: library, mode: store.platform, playlistID: nil)
            case .playlist(let id):
                PersonalPlaylistView(store: store, library: library, playlistID: id)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.spotubePlaylist]) { result in
            do {
                let id = try library.importPlaylist(from: result.get())
                panel = .playlist(id)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .libraryError($error)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Thư viện")
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    filter = .downloads
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Nhạc đã tải")
                Button {
                    searching.toggle()
                    searchFocused = searching
                    if !searching { query = "" }
                } label: {
                    Image(systemName: searching ? "xmark" : "magnifyingglass")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(searching ? "Đóng tìm kiếm" : "Tìm trong thư viện")
                Menu {
                    Button { panel = .create } label: { Label("Tạo playlist", systemImage: "music.note.list") }
                    Button { panel = .artists } label: { Label("Thêm nghệ sĩ", systemImage: "person.badge.plus") }
                    Button { importing = true } label: { Label("Nhập playlist", systemImage: "square.and.arrow.down") }
                    if signedIn {
                        Button { panel = .createOnProvider(store.platform) } label: {
                            Label(store.platform == .SPOTIFY ? "Tạo trên Spotify" : "Tạo trên YouTube Music", systemImage: "cloud")
                        }
                    } else {
                        Button {
                            store.openLogin(store.platform)
                        } label: {
                            Label("Đăng nhập dịch vụ nhạc", systemImage: "person.crop.circle")
                        }
                    }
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

    @ViewBuilder
    private var content: some View {
        let playlists = library.playlists.filter { matches($0.title, $0.description) }
        let providerPlaylists = (store.platform == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists)
            .filter { $0.isRegularPlaylist && matches($0.title, $0.subtitle) }
        let artists = library.artists.filter { matches($0.card.title) }
        let showPlaylists = filter == .all || filter == .playlists
        let showArtists = filter == .all || filter == .artists
        let showTracks = filter == .downloads || (filter == .all && !term.isEmpty)
        let tracks = showTracks ? matchingTracks : []

        if showPlaylists && (!playlists.isEmpty || !providerPlaylists.isEmpty) {
            SectionHeaderView(title: "Danh sách phát")
            ForEach(playlists) { playlist in
                Button { panel = .playlist(playlist.id) } label: {
                    libraryRow(playlist.title, subtitle: "\(playlist.tracks.count) bài hát") {
                        PlaylistCover(playlist: playlist, size: 56)
                    }
                }
                .buttonStyle(.plain)
            }
            ForEach(providerPlaylists, id: \.uniqueKey) { card in
                Button { store.openCard(card) } label: {
                    libraryRow(card.title, subtitle: store.platform == .SPOTIFY ? "Spotify" : "YouTube Music") {
                        AsyncArtworkView(urlString: card.thumb, cornerRadius: 10).frame(width: 56, height: 56)
                    }
                }
                .buttonStyle(.plain)
            }
        }

        if showTracks && !tracks.isEmpty {
            SectionHeaderView(title: filter == .downloads ? "Nhạc đã tải" : "Bài hát")
            LibraryTrackRows(store: store, tracks: tracks)
        }

        if showArtists && (!artists.isEmpty || term.isEmpty) {
            SectionHeaderView(title: "Nghệ sĩ")
            ForEach(artists) { artist in
                Button {
                    if artist.platform != store.platform { store.switchPlatform(to: artist.platform) }
                    store.openCard(artist.card)
                } label: {
                    libraryRow(artist.card.title, subtitle: artist.platform == .SPOTIFY ? "Spotify" : "YouTube Music") {
                        AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 28).frame(width: 56, height: 56)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(role: .destructive) {
                        do { try library.removeArtist(artist) }
                        catch { self.error = error.localizedDescription }
                    } label: {
                        Label("Bỏ khỏi thư viện", systemImage: "person.badge.minus")
                    }
                }
            }
            if term.isEmpty {
                Button { panel = .artists } label: {
                    libraryRow("Thêm nghệ sĩ", subtitle: nil) {
                        Image(systemName: "person.badge.plus")
                            .frame(width: 56, height: 56)
                            .background(.white.opacity(0.08), in: Circle())
                    }
                }
                .buttonStyle(.plain)
            }
        }

        if !term.isEmpty
            && (!showPlaylists || (playlists.isEmpty && providerPlaylists.isEmpty))
            && (!showArtists || artists.isEmpty) && tracks.isEmpty {
            empty("Không tìm thấy nội dung phù hợp.")
        } else if term.isEmpty && filter == .downloads && tracks.isEmpty {
            empty("Nhạc bạn tải xuống sẽ xuất hiện ở đây.")
        } else if term.isEmpty && showPlaylists && playlists.isEmpty && providerPlaylists.isEmpty {
            Button { panel = .create } label: {
                Label("Tạo playlist đầu tiên", systemImage: "plus")
                    .padding(16)
            }
        }
    }

    private var matchingTracks: [TrackItem] {
        let candidates = filter == .downloads ? store.downloadedTracks :
            store.downloadedTracks + library.playlists.flatMap(\.tracks)
        var seen = Set<String>()
        return candidates.filter { matches($0.title, $0.artist, $0.album ?? "") && seen.insert($0.libraryKey).inserted }
    }

    private func matches(_ fields: String...) -> Bool {
        if term.isEmpty { return true }
        return fields.joined(separator: " ").range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func libraryRow<Art: View>(_ title: String, subtitle: String?, @ViewBuilder art: () -> Art) -> some View {
        HStack(spacing: 14) {
            art()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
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

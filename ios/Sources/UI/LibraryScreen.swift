import SwiftUI
import UniformTypeIdentifiers

struct LibraryScreen: View {
    private typealias Entry = LibraryEntry

    private enum Filter: String, CaseIterable {
        case playlists, artists, podcasts

        var title: String {
            switch self {
            case .playlists: return "Danh sách phát"
            case .artists: return "Nghệ sĩ"
            case .podcasts: return "Podcast"
            }
        }

        func includes(_ entry: Entry) -> Bool {
            switch self {
            case .playlists: return !entry.isArtist
            case .artists: return entry.isArtist
            case .podcasts: return false
            }
        }
    }

    private enum SearchDestination {
        case collection(CardItem, PlatformMode)
        case personalPlaylist(UUID)
        case trackInfo(TrackItem)
    }

    private enum Panel: Identifiable {
        case actions, sorting, entryActions(Entry), create(PlatformMode)

        enum ID: Hashable {
            case actions, sorting, entryActions(LibraryEntryID), create(PlatformMode)
        }

        var id: ID {
            switch self {
            case .actions: return .actions
            case .sorting: return .sorting
            case .entryActions(let entry): return .entryActions(entry.id)
            case .create(let platform): return .create(platform)
            }
        }
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var library: PersonalLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mainTabVisible) private var mainTabVisible
    @Environment(\.scenePhase) private var scenePhase
    private let onSearchSelection: ((SearchDestination) -> Void)?
    @AppStorage("library_sort_order") private var savedSortOrder = LibrarySortOrder.recent.rawValue
    @AppStorage("library_grid_layout") private var gridLayout = false
    @State private var filter: Filter?
    @State private var showingDownloads = false
    @State private var query = ""
    @State private var searching = false
    @State private var searchDestination: SearchDestination?
    @FocusState private var searchFocused: Bool
    @State private var panel: Panel?
    @State private var afterPanelDismiss: (() -> Void)?
    @State private var choosingArtists = false
    @State private var choosingPodcasts = false
    @State private var pickedPodcast: SpotifyPodcastShow?
    @State private var importing = false
    @State private var error: String?
    @State private var playlistToDelete: PersonalPlaylist?
    @State private var providerPlaylistToRemove: PlayerStore.PlaylistRemoval?

    private var sortOrder: LibrarySortOrder { LibrarySortOrder(rawValue: savedSortOrder) ?? .recent }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearchPage: Bool { onSearchSelection != nil }

    init(store: PlayerStore, library: PersonalLibrary) {
        self.init(store: store, library: library, downloadsOnly: false, onSearchSelection: nil)
    }

    private init(store: PlayerStore, library: PersonalLibrary, downloadsOnly: Bool,
                 onSearchSelection: ((SearchDestination) -> Void)?) {
        self.store = store
        self.library = library
        self.onSearchSelection = onSearchSelection
        _showingDownloads = State(initialValue: downloadsOnly)
    }

    var body: some View {
        let downloadsOnly = showingDownloads
        let showingPodcasts = !isSearchPage && !downloadsOnly && store.platform == .SPOTIFY && filter == .podcasts
        let shouldSyncArtists = !isSearchPage && mainTabVisible && scenePhase == .active && !downloadsOnly && !showingPodcasts
        return VStack(alignment: .leading, spacing: 12) {
            if isSearchPage {
                searchHeader
            } else {
                header
                if !downloadsOnly { libraryControls }
            }

            if showingPodcasts {
                SpotifyPodcastScreen(store: store, podcasts: store.spotifyPodcasts, inLibrary: true, libraryGrid: gridLayout)
            } else if isSearchPage && term.isEmpty {
                empty(showingDownloads ? "Tìm bài hát đã tải" : "Tìm playlist, nghệ sĩ hoặc bài hát đã lưu")
                    .multilineTextAlignment(.center)
                    .frame(maxHeight: .infinity)
            } else {
                libraryContent
                    .refreshable {
                        await store.refreshDownloads()
                        if !downloadsOnly {
                            let libraryRefresh = store.refreshAll()
                            if !isSearchPage && filter == nil && store.platform == .SPOTIFY {
                                await store.spotifyPodcasts.refreshFollowing()
                            }
                            await store.refreshLibraryArtists()
                            await libraryRefresh.value
                        }
                    }
            }
        }
        .padding(.top, 8)
        .background {
            if isSearchPage { AppColors.ytmSurface.ignoresSafeArea() }
        }
        .task {
            if isSearchPage {
                await Task.yield()
                if !Task.isCancelled { searchFocused = true }
            }
        }
        .task(id: shouldSyncArtists) {
            if shouldSyncArtists {
                do { try await Task.sleep(nanoseconds: 180_000_000) }
                catch { return }
                await store.refreshLibraryArtists(onlyIfStale: true)
            }
        }
        .sheet(item: $panel, onDismiss: handlePanelDismissal) { panel in
            switch panel {
            case .actions:
                addActions
            case .sorting:
                sortActions
            case .entryActions(let entry):
                entryActions(entry)
            case .create(let mode):
                let playlists = mode == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
                PlaylistCreationSheet(suggestedTitle: PlaylistCreationSheet.nextTitle(from: playlists.map(\.title))) { title in
                    let playlist = try await store.createPlaylist(title: title, on: mode)
                    afterPanelDismiss = {
                        showingDownloads = false
                        openCollection(playlist, on: mode)
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $choosingArtists) {
            LibraryCatalogPicker(store: store, library: library, mode: store.platform)
        }
        .fullScreenCover(isPresented: $choosingPodcasts, onDismiss: {
            if let show = pickedPodcast {
                pickedPodcast = nil
                store.openPodcastShow(show)
            }
        }) {
            SpotifyPodcastPicker(podcasts: store.spotifyPodcasts, onFollowed: {
                if filter != nil || showingDownloads {
                    showingDownloads = false
                    filter = .podcasts
                }
            }, onOpen: { pickedPodcast = $0 })
        }
        .fullScreenCover(isPresented: $searching, onDismiss: openSearchDestination) {
            LibraryScreen(store: store, library: library, downloadsOnly: downloadsOnly) { destination in
                searchDestination = destination
                searching = false
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.spotubePlaylist]) { result in
            do {
                let id = try library.importPlaylist(from: result.get())
                showingDownloads = false
                store.openPersonalPlaylist(id)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .appDialog("Xóa playlist?", message: playlistToDelete.map { "Xóa “\($0.title)” khỏi thư viện Spotube?" },
                   isPresented: Binding(get: { playlistToDelete != nil },
                                        set: { if !$0 { playlistToDelete = nil } }),
                   confirmTitle: "Xóa playlist", cancelTitle: "Hủy", role: .destructive) {
            guard let playlistToDelete else { return }
            updateLibrary { try library.removePlaylist(playlistToDelete.id) }
        }
        .appDialog("Bỏ playlist?", message: providerPlaylistToRemove?.confirmationMessage,
                   isPresented: Binding(get: { providerPlaylistToRemove != nil },
                                        set: { if !$0 { providerPlaylistToRemove = nil } }),
                   confirmTitle: providerPlaylistToRemove?.deletesOwnedPlaylist == true ? "Xóa vĩnh viễn" : "Bỏ khỏi thư viện",
                   cancelTitle: "Hủy", role: .destructive) {
            guard let removal = providerPlaylistToRemove else { return }
            Task {
                do { try await store.removeProviderPlaylist(removal) }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
            }
        }
        .libraryError($error)
    }

    @ViewBuilder
    private var libraryContent: some View {
        if gridLayout && !isSearchPage && !showingDownloads {
            libraryGrid
        } else {
            libraryList
        }
    }

    private var libraryList: some View {
        List {
            libraryLoadWarning
            if showingDownloads {
                downloadsContent
            } else {
                content
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var libraryGrid: some View {
        let entries = visibleEntries
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                libraryLoadWarning
                librarySections(entries, grid: true)
            }
        }
    }

    @ViewBuilder
    private var libraryLoadWarning: some View {
        if library.loadError != nil {
            Text("Không thể đọc thư viện trên thiết bị.")
                .foregroundStyle(.secondary)
                .padding(16)
                .libraryListRow()
        }
    }

    private var header: some View {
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
                searching = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(showingDownloads ? "Tìm trong nhạc đã tải" : "Tìm trong thư viện")
            Button {
                panel = .actions
            } label: {
                Image(systemName: "plus")
                    .font(.headline)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Thêm vào thư viện")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
    }

    private var searchHeader: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(showingDownloads ? "Tìm nhạc đã tải" : "Tìm trong thư viện", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit { searchFocused = false }
                    .tint(store.accentColor)
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Xóa từ khóa")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, query.isEmpty ? 14 : 0)
            .frame(minHeight: 44)
            .playerGlass(cornerRadius: 16)

            Button {
                searchFocused = false
                dismiss()
            } label: {
                Text("Hủy")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
    }

    private var libraryControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Filter.allCases.filter { $0 != .podcasts || store.platform == .SPOTIFY }, id: \.self) { option in
                        let selected = filter == option
                        Button {
                            filter = selected ? nil : option
                        } label: {
                            Text(option.title)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .playerGlass(cornerRadius: 22, tint: selected ? store.accentColor.opacity(0.24) : nil,
                                             interactive: true)
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }

            HStack {
                if filter != .podcasts {
                    Button {
                        panel = .sorting
                    } label: {
                        Label(sortOrder.title, systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .playerGlass(cornerRadius: 16, interactive: true)
                    }
                    .accessibilityLabel("Sắp xếp theo")
                    .accessibilityValue(sortOrder.title)
                }
                Spacer()
                Button {
                    gridLayout.toggle()
                } label: {
                    Image(systemName: gridLayout ? "list.bullet" : "square.grid.2x2")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .playerGlass(cornerRadius: 16, interactive: true)
                }
                .accessibilityLabel(gridLayout ? "Chuyển sang danh sách" : "Chuyển sang lưới")
            }
            .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
    }

    private var sortActions: some View {
        PlaylistActionSheet {
            Text("Sắp xếp theo")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)

            ForEach(LibrarySortOrder.allCases, id: \.self) { option in
                let selected = sortOrder == option
                Button {
                    savedSortOrder = option.rawValue
                    panel = nil
                } label: {
                    HStack {
                        Text(option.title)
                        Spacer(minLength: 10)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .foregroundStyle(selected ? store.accentColor : Color.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }

            Button {
                panel = nil
            } label: {
                Text("Hủy")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
    }

    private var addActions: some View {
        PlaylistActionSheet {
            Text("Thêm vào thư viện")
                .font(.system(.title2, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 5)
            PlaylistActionRow(title: "Tạo danh sách phát", icon: "music.note.list") {
                let mode = store.platform
                dismissActions { beginPlaylistCreation(on: mode) }
            }
            PlaylistActionRow(title: "Thêm nghệ sĩ", icon: "person.badge.plus") {
                let mode = store.platform
                dismissActions { beginArtistSelection(on: mode) }
            }
            if store.platform == .SPOTIFY {
                PlaylistActionRow(title: "Thêm podcast", icon: "microphone") {
                    dismissActions { beginPodcastSelection() }
                }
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

    private var visibleEntries: [Entry] {
        let platform = store.platform
        let providerCards = platform == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
        var providerIDs = Set<LibraryEntryID>()
        let providerPlaylists = providerCards.filter { card in
            let id = LibraryEntryID.providerPlaylist(card, on: platform)
            return card.isRegularPlaylist && !library.isHidden(id)
                && matches(card.title, card.subtitle) && providerIDs.insert(id).inserted
        }.map { Entry.providerPlaylist($0, platform) }
        let playlists = library.playlists.filter { matches($0.title, $0.description) }.map(Entry.playlist) + providerPlaylists
        let artists = library.visibleArtists(including: store.syncedArtists)
            .filter { matches($0.card.title, providerName($0.platform)) }
            .map(Entry.artist)
        let entries = (playlists + artists).filter { filter?.includes($0) ?? true }
        return library.orderedEntries(entries, by: sortOrder)
    }

    @ViewBuilder
    private var content: some View {
        let entries = visibleEntries
        let tracks = term.isEmpty ? [] : matchingTracks(in: providerDownloads + library.playlists.flatMap(\.tracks))

        librarySections(entries, grid: false)

        if !tracks.isEmpty {
            SectionHeaderView(title: "Bài hát").libraryListRow()
            LibraryTrackRows(store: store, tracks: tracks, onInfo: searchTrackInfo)
                .libraryListRow()
        }

        if isSearchPage && entries.isEmpty && tracks.isEmpty {
            empty("Không tìm thấy nội dung phù hợp.").libraryListRow()
        }
    }

    @ViewBuilder
    private func librarySections(_ entries: [Entry], grid: Bool) -> some View {
        let artists = entries.filter(\.isArtist)
        let playlists = entries.filter { !$0.isArtist }

        if filter != .playlists && (!isSearchPage || !artists.isEmpty) {
            librarySectionTitle(Filter.artists.title)
            if !isSearchPage { artistSyncStatus(isEmpty: artists.isEmpty) }
            if grid {
                LibraryCards(grid: true) {
                    ForEach(artists, content: entryTile)
                    if !isSearchPage { addArtistTile }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            } else {
                if !artists.isEmpty { ForEach(artists, content: entryRow) }
                if !isSearchPage { addArtistRow }
            }
        }

        if filter != .artists && (!isSearchPage || !playlists.isEmpty) {
            librarySectionTitle(Filter.playlists.title)
            if grid {
                LibraryCards(grid: true) {
                    if !isSearchPage { likedSongsTile }
                    ForEach(playlists, content: entryTile)
                    if !isSearchPage { addPlaylistTile(empty: playlists.isEmpty) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            } else {
                if !isSearchPage {
                    likedSongsRow
                }
                if !playlists.isEmpty {
                    ForEach(playlists, content: entryRow)
                }
                if !isSearchPage {
                    LibraryAddRow(title: playlists.isEmpty ? "Tạo playlist đầu tiên" : "Thêm danh sách phát") {
                        beginPlaylistCreation(on: store.platform)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .libraryListRow()
                }
            }
        }

        if !isSearchPage && filter == nil && store.platform == .SPOTIFY {
            librarySectionTitle(Filter.podcasts.title)
            LibraryFollowedPodcasts(podcasts: store.spotifyPodcasts, grid: gridLayout, open: store.openPodcastShow) {
                beginPodcastSelection()
            }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .libraryListRow()
        }
    }

    private func beginPlaylistCreation(on mode: PlatformMode) {
        if store.isLibrarySignedIn(on: mode) { panel = .create(mode) }
        else { store.openLogin(mode) }
    }

    private func beginArtistSelection(on mode: PlatformMode) {
        if store.isLibrarySignedIn(on: mode) { choosingArtists = true }
        else { store.openLogin(mode) }
    }

    private func beginPodcastSelection() {
        if store.isLibrarySignedIn(on: .SPOTIFY) { choosingPodcasts = true }
        else { store.openLogin(.SPOTIFY) }
    }

    private func librarySectionTitle(_ title: String) -> some View {
        SectionHeaderView(title: title)
            .accessibilityAddTraits(.isHeader)
            .libraryListRow()
    }

    @ViewBuilder
    private func artistSyncStatus(isEmpty: Bool) -> some View {
        if store.syncingArtists && isEmpty {
            ProgressView("Đang đồng bộ nghệ sĩ…")
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .libraryListRow()
        } else if store.artistSyncFailures.contains(store.platform) && isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Chưa đồng bộ được nghệ sĩ từ \(providerName(store.platform)).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Thử lại") { Task { await store.refreshLibraryArtists() } }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .libraryListRow()
        }
    }

    private var likedSongsRow: some View {
        let count = store.platform == .SPOTIFY ? store.spotifyLibrary.likedTracks.count : store.ytmLibrary.liked.count
        return Button {
            store.openLikedSongs()
        } label: {
            HStack(spacing: 14) {
                LikedSongsHeartIcon(size: 56, cornerRadius: 8, heartSize: 22, filled: true, platform: store.platform)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bài hát đã thích")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .rotationEffect(.degrees(42))
                            .foregroundStyle(AppColors.providerAccent(store.platform))
                        Text("Danh sách phát · \(count) bài hát")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .libraryListRow()
    }

    private var likedSongsTile: some View {
        let count = store.platform == .SPOTIFY ? store.spotifyLibrary.likedTracks.count : store.ytmLibrary.liked.count
        return Button {
            store.openLikedSongs()
        } label: {
            LibraryItemLabel(
                grid: true,
                title: "Bài hát đã thích",
                subtitle: "Danh sách phát · \(count) bài hát",
                pinColor: AppColors.providerAccent(store.platform)
            ) { width in
                LikedSongsHeartIcon(size: width, cornerRadius: 10, heartSize: width * 0.38, filled: true, platform: store.platform)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var addArtistTile: some View {
        Button { beginArtistSelection(on: store.platform) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.aspectRatio(1, contentMode: .fit).overlay {
                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            Image(systemName: "person.badge.plus")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                        )
                }
                Text("Thêm nghệ sĩ")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func addPlaylistTile(empty: Bool) -> some View {
        Button { beginPlaylistCreation(on: store.platform) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.aspectRatio(1, contentMode: .fit).overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            Image(systemName: "plus")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                        )
                }
                Text(empty ? "Tạo playlist đầu tiên" : "Thêm danh sách phát")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var addArtistRow: some View {
        Button { beginArtistSelection(on: store.platform) } label: {
            HStack(spacing: 14) {
                Image(systemName: "person.badge.plus")
                    .frame(width: 56, height: 56)
                    .background(.white.opacity(0.08), in: Circle())
                    .accessibilityHidden(true)
                Text("Thêm nghệ sĩ").font(.headline)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .libraryListRow()
    }

    private func entryRow(_ entry: Entry) -> some View {
        let pinned = library.isPinned(entry.id)
        let pinTitle = pinned ? "Bỏ ghim" : "Ghim"
        let pinIcon = pinned ? "pin.slash" : "pin"
        return interactiveEntry(entry) {
            entryLabel(entry, grid: false)
                .padding(.horizontal, 16)
        }
        .swipeActions(edge: .leading) {
            if filter != .playlists {
                Button { updateLibrary { try library.togglePin(entry.id) } } label: {
                    Label(pinTitle, systemImage: pinIcon)
                }
                .tint(store.accentColor)
            }
        }
        .swipeActions(edge: .trailing) {
            Button { requestRemoval(entry) } label: {
                Label(removalTitle(for: entry), systemImage: "trash")
            }
            .tint(.red)
        }
        .libraryListRow()
    }

    private func entryTile(_ entry: Entry) -> some View {
        interactiveEntry(entry) {
            entryLabel(entry, grid: true)
        }
    }

    private func entryLabel(_ entry: Entry, grid: Bool) -> some View {
        LibraryItemLabel(grid: grid, title: entry.title, subtitle: subtitle(for: entry),
                         pinColor: library.isPinned(entry.id) ? entryColor(entry) : nil) { size in
            entryArtwork(entry, size: size)
        }
    }

    private func interactiveEntry<Label: View>(_ entry: Entry, @ViewBuilder label: () -> Label) -> some View {
        label()
            .contentShape(Rectangle())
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
    }

    private func showEntryActions(_ entry: Entry) {
        searchFocused = false
        panel = .entryActions(entry)
    }

    private func entryActions(_ entry: Entry) -> some View {
        let pinned = library.isPinned(entry.id)
        return PlaylistActionSheet {
            HStack(spacing: 14) {
                entryArtwork(entry, size: 56)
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
            PlaylistActionRow(title: removalTitle(for: entry), icon: "trash") {
                dismissActions { requestRemoval(entry) }
            }
        }
    }

    @ViewBuilder
    private func entryArtwork(_ entry: Entry, size: CGFloat) -> some View {
        switch entry {
        case .playlist(let playlist):
            PlaylistCover(playlist: playlist, size: size, platform: store.platform)
        case .providerPlaylist(let card, _):
            AsyncArtworkView(urlString: card.thumb, cornerRadius: 10, fallbackTint: entryColor(entry))
                .frame(width: size, height: size)
        case .artist(let artist):
            AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 0, fallbackIcon: "person.fill")
                .frame(width: size, height: size)
                .clipShape(Circle())
        }
    }

    private func subtitle(for entry: Entry) -> String {
        switch entry {
        case .playlist: return "Danh sách phát · \(entry.creator)"
        case .providerPlaylist(_, let platform):
            return "Danh sách phát · \(entry.creator.isEmpty ? providerName(platform) : entry.creator)"
        case .artist(let artist): return "Nghệ sĩ · \(providerName(artist.platform))"
        }
    }

    private func entryColor(_ entry: Entry) -> Color {
        switch entry {
        case .playlist: return AppColors.providerAccent(store.platform)
        case .providerPlaylist(_, let platform): return AppColors.providerAccent(platform)
        case .artist(let artist): return AppColors.providerAccent(artist.platform)
        }
    }

    private func open(_ entry: Entry) {
        try? library.recordOpening(entry.id)
        switch entry {
        case .playlist(let playlist):
            searchFocused = false
            if let onSearchSelection {
                onSearchSelection(.personalPlaylist(playlist.id))
            } else {
                store.openPersonalPlaylist(playlist.id)
            }
        case .providerPlaylist(let card, let platform):
            openCollection(card, on: platform)
        case .artist(let artist):
            openCollection(artist.card, on: artist.platform)
        }
    }

    private func openCollection(_ card: CardItem, on platform: PlatformMode) {
        if let onSearchSelection {
            searchFocused = false
            onSearchSelection(.collection(card, platform))
        } else {
            if platform != store.platform { store.switchPlatform(to: platform) }
            store.openCard(card)
        }
    }

    private var searchTrackInfo: ((TrackItem) -> Void)? {
        guard let onSearchSelection else { return nil }
        return { track in
            searchFocused = false
            onSearchSelection(.trackInfo(track))
        }
    }

    private func openSearchDestination() {
        guard let destination = searchDestination else { return }
        searchDestination = nil
        switch destination {
        case .collection(let card, let platform):
            openCollection(card, on: platform)
        case .personalPlaylist(let id):
            store.openPersonalPlaylist(id)
        case .trackInfo(let track):
            store.detailTrack = track
        }
    }

    private func requestRemoval(_ entry: Entry) {
        switch entry {
        case .playlist(let playlist):
            playlistToDelete = playlist
        case .providerPlaylist(let card, let platform):
            Task {
                do { providerPlaylistToRemove = try await store.preparePlaylistRemoval(card, on: platform) }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
            }
        case .artist(let artist):
            Task {
                do { try await store.setLibraryArtist(artist, following: false) }
                catch is CancellationError { return }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    private func removalTitle(for entry: Entry) -> String {
        switch entry {
        case .playlist: return "Xóa playlist"
        case .providerPlaylist: return "Bỏ khỏi thư viện"
        case .artist(let artist): return store.isLibrarySignedIn(on: artist.platform) ? "Bỏ theo dõi nghệ sĩ" : "Bỏ nghệ sĩ"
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
        let tracks = matchingTracks(in: providerDownloads)
        let podcasts = store.platform == .SPOTIFY ? matchingDownloadedPodcasts : []
        if tracks.isEmpty && podcasts.isEmpty {
            empty(term.isEmpty ? "Nhạc và podcast bạn tải xuống sẽ xuất hiện ở đây." : "Không tìm thấy nội dung đã tải.")
                .libraryListRow()
        } else {
            if !podcasts.isEmpty {
                Text("Podcast đã tải (\(podcasts.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(AppColors.textSecondary)
                    .padding(.top, 4)
                    .libraryListRow()
                ForEach(podcasts) { item in
                    downloadedPodcastRow(item)
                        .libraryListRow()
                }
            }
            if !tracks.isEmpty {
                if !podcasts.isEmpty {
                    Text("Nhạc đã tải (\(tracks.count))")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(AppColors.textSecondary)
                        .padding(.top, 8)
                        .libraryListRow()
                }
                LibraryTrackRows(store: store, tracks: tracks, onInfo: searchTrackInfo)
                    .libraryListRow()
            }
        }
    }

    private var matchingDownloadedPodcasts: [DownloadedPodcastEpisode] {
        store.downloadedPodcasts.filter { item in
            matches(item.episode.title, item.episode.show?.title ?? "", item.episode.description)
        }
    }

    private func downloadedPodcastRow(_ item: DownloadedPodcastEpisode) -> some View {
        let ep = item.episode
        let minutes = max(1, ep.durationMs / 60_000)
        let durText = minutes >= 60 ? "\(minutes / 60) giờ \(minutes % 60) phút" : "\(minutes) phút"
        let sub = [ep.show?.title, ep.durationMs > 0 ? durText : nil].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            Button {
                store.playDownloadedPodcast(ep)
            } label: {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: ep.artwork ?? ep.show?.artwork, cornerRadius: 8, fallbackIcon: "mic")
                        .frame(width: 50, height: 50)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ep.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if !sub.isEmpty {
                            Text(sub)
                                .font(.caption)
                                .foregroundStyle(AppColors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            CircularDownloadButton(
                isDownloaded: true,
                progress: nil,
                accent: store.accentColor,
                size: 32
            ) {
                store.deletePodcastDownload(ep.id)
            }
            .accessibilityLabel("Xóa bản tải xuống")
        }
        .padding(.vertical, 6)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.deletePodcastDownload(ep.id)
            } label: {
                Label("Xóa", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                store.playDownloadedPodcast(ep)
            } label: {
                Label("Phát offline", systemImage: "play.fill")
            }
            Button(role: .destructive) {
                store.deletePodcastDownload(ep.id)
            } label: {
                Label("Xóa bản tải xuống", systemImage: "trash")
            }
        }
    }

    private var providerDownloads: [TrackItem] {
        store.downloadedTracks.filter { $0.libraryPlatform == store.platform }
    }

    private func matchingTracks(in candidates: [TrackItem]) -> [TrackItem] {
        var seen = Set<String>()
        return candidates.filter { matches($0.title, $0.artist, $0.album ?? "") && seen.insert($0.libraryKey).inserted }
    }

    private func matches(_ fields: String...) -> Bool {
        if term.isEmpty { return true }
        return fields.joined(separator: " ").range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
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
    var onPlay: (() -> Void)?
    var onRemoveFromPlaylist: ((TrackItem) -> Void)?
    var playSelection: (() -> Void)?

    var body: some View {
        let downloadedKeys = Set(store.downloadedTracks.map(\.libraryKey))
        ForEach(PlaylistRowIndex.rows(tracks, by: \.libraryKey)) { row in
            let index = row.index
            let track = tracks[index]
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
                    if let onInfo {
                        onInfo(track)
                    } else {
                        store.detailTrack = track
                    }
                }
            ) {
                onPlay?()
                if let playSelection { playSelection() }
                else { store.playQueue(tracks, startIndex: index) }
            }
            .playlistDeleteSwipe(enabled: onRemoveFromPlaylist != nil) { onRemoveFromPlaylist?(track) }
            .contextMenu {
                if let onRemoveFromPlaylist {
                    Button(role: .destructive) { onRemoveFromPlaylist(track) } label: {
                        Label("Bỏ bài hát khỏi playlist", systemImage: "trash")
                    }
                }
            }
        }
    }
}

struct LibraryCards<Content: View>: View {
    let grid: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if grid {
            let column = GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 168 : 98),
                                  spacing: 14, alignment: .topLeading)
            LazyVGrid(columns: [column], alignment: .leading, spacing: 16, content: content)
        } else {
            LazyVStack(spacing: 0, content: content)
        }
    }
}

struct LibraryItemLabel<Artwork: View>: View {
    let grid: Bool
    let title: String
    let subtitle: String
    var pinColor: Color?
    var showsChevron = true
    @ViewBuilder let artwork: (CGFloat) -> Artwork

    var body: some View {
        if grid {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.aspectRatio(1, contentMode: .fit).overlay {
                    GeometryReader { bounds in artwork(bounds.size.width) }
                }
                caption
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 14) {
                artwork(56)
                caption
                Spacer(minLength: 0)
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 5)
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline).lineLimit(grid ? 2 : 1)
            HStack(spacing: 6) {
                if let pinColor {
                    Image(systemName: "pin.fill")
                        .rotationEffect(.degrees(42))
                        .foregroundStyle(pinColor)
                        .accessibilityLabel("Đã ghim")
                }
                Text(subtitle).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.subheadline)
        }
    }
}

private struct LibraryFollowedPodcasts: View {
    @ObservedObject var podcasts: SpotifyPodcastStore
    let grid: Bool
    let open: (SpotifyPodcastShow) -> Void
    let add: () -> Void
    @Environment(\.mainTabVisible) private var visible

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if podcasts.signedIn {
                if let shows = podcasts.followed, !shows.isEmpty {
                    LibraryPodcastShows(shows: shows, grid: grid, open: open)
                } else if podcasts.followingFailed {
                    ErrorBannerView(message: "Chưa tải được podcast đang theo dõi.") {
                        Task { await podcasts.refreshFollowing() }
                    }
                } else if podcasts.loadingFollowing {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            LibraryAddRow(title: "Thêm podcast", action: add)
        }
        .task(id: visible && podcasts.signedIn ? podcasts.sessionID : nil) {
            guard visible, podcasts.signedIn else { return }
            await podcasts.refreshFollowing(force: false)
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
        appDialog("Thư viện", message: message.wrappedValue, isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        ))
    }
}

extension CardItem {
    var isRegularPlaylist: Bool {
        kind == "playlist" && !id.isEmpty && !["LM", "VLLM", "collection", "liked"].contains(id)
    }
}

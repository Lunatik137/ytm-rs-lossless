import SwiftUI

struct TopPlatformHeader: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var platformSelection
    @State private var showingAccount = false

    var body: some View {
        let isSp = store.platform == .SPOTIFY
        let signedIn = isSp ? store.spotifySignedIn : store.ytmSignedIn
        let anySignedIn = store.spotifySignedIn || store.ytmSignedIn
        let accent = isSp ? AppColors.spotifyGreen : AppColors.ytmAccent

        HStack(spacing: 8) {
            ZStack {
                PlatformLogoBadge(platform: store.platform, size: 28)
                    .id(store.platform)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: store.platform)

            HStack(spacing: 2) {
                platformTabButton("YT", target: .YOUTUBE, active: store.platform == .YOUTUBE, color: AppColors.ytmAccent)
                platformTabButton("Spotify", target: .SPOTIFY, active: store.platform == .SPOTIFY, color: AppColors.spotifyGreen)
            }
            .padding(.horizontal, 3)
            .playerGlass(cornerRadius: 22)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { swipe in
                let drag = swipe.translation
                guard abs(drag.width) > max(32, abs(drag.height) * 1.5) else { return }
                store.switchPlatform(to: drag.width < 0 ? .SPOTIFY : .YOUTUBE)
            })
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: store.platform)
            .layoutPriority(1)

            Spacer(minLength: 0)

            Button {
                if anySignedIn {
                    showingAccount = true
                } else {
                    store.openLogin(store.platform)
                }
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: signedIn ? "person.crop.circle.fill" : "person.crop.circle")
                        .font(.system(size: 21))
                        .foregroundColor(signedIn ? accent : AppColors.textSecondary)
                    if signedIn {
                        Circle()
                            .fill(accent)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tài khoản")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .fullScreenCover(isPresented: $showingAccount) {
            AccountHubView(store: store)
        }
    }

    private func platformTabButton(_ title: String, target: PlatformMode, active: Bool, color: Color) -> some View {
        Button {
            store.switchPlatform(to: target)
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .bold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(active ? (target == .SPOTIFY ? .black : .white) : AppColors.textSecondary)
                .padding(.horizontal, 9)
                .frame(minWidth: 44, minHeight: 44)
                .background {
                    if active {
                        Capsule()
                            .fill(color)
                            .padding(.vertical, 4)
                            .matchedGeometryEffect(id: "platformSelection", in: platformSelection)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(target == .YOUTUBE ? "YouTube Music" : "Spotify")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct HomeScreen: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var ytmMoodNamespace
    @State private var podcastScrollTrigger = 0
    @State private var moodSlideDirection: CGFloat = 1

    private static let ytmMoods = [
        "Tất cả", "Nạp năng lượng", "Thư giãn", "Tập thể dục",
        "Trên đường đi làm", "Tiệc tùng", "Vui tươi",
        "Lãng mạn", "Buồn", "Dễ ngủ", "Tập trung"
    ]

    var body: some View {
        VStack(spacing: 5) {
            if store.platform == .SPOTIFY {
                spotifyFilters
            } else {
                ytmMoodBar
            }
            ZStack {
                switch store.platform == .SPOTIFY ? store.selectedSpotifyFilter : "" {
                case "Podcast", "Đang theo dõi":
                    SpotifyPodcastScreen(store: store, podcasts: store.spotifyPodcasts)
                        .transition(reduceMotion ? .identity : .opacity)
                case "Tất cả":
                    SpotifyAllHome(store: store, podcasts: store.spotifyPodcasts)
                        .transition(reduceMotion ? .identity : .opacity)
                default:
                    GeometryReader { bounds in
                        homeContent(width: bounds.size.width)
                    }
                    .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: store.selectedSpotifyFilter)
        }
    }

    private var ytmMoodBar: some View {
        let accent = store.accentColor
        let current = store.selectedYtmMood
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.ytmMoods, id: \.self) { mood in
                        let sel = current == mood
                        Button {
                            guard current != mood else { return }
                            let oldIdx = Self.ytmMoods.firstIndex(of: current) ?? 0
                            let newIdx = Self.ytmMoods.firstIndex(of: mood) ?? 0
                            moodSlideDirection = newIdx >= oldIdx ? 1 : -1
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                                store.selectYtmMood(mood)
                            }
                        } label: {
                            Text(mood)
                                .font(.system(size: 13, weight: sel ? .bold : .medium))
                                .foregroundColor(sel ? .white : AppColors.textSecondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background {
                                    if sel {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(accent.opacity(0.35))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .stroke(accent.opacity(0.55), lineWidth: 0.8)
                                            )
                                            .matchedGeometryEffect(id: "ytmMoodSelection", in: ytmMoodNamespace)
                                            .allowsHitTesting(false)
                                    } else {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color.white.opacity(0.09))
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(mood)
                        .accessibilityAddTraits(sel ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            .onChange(of: current) { target in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }

    private var spotifyFilters: some View {
        let current = store.selectedSpotifyFilter
        let podcastSelected = current == "Podcast" || current == "Đang theo dõi"
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["Tất cả", "Nhạc", "Playlist"], id: \.self) { filter in
                        spotifyFilter(filter, selected: current == filter)
                            .playerGlass(cornerRadius: 16, interactive: true)
                            .id(filter)
                    }
                    HStack(spacing: 2) {
                        spotifyFilter("Podcast", selected: current == "Podcast")
                        if podcastSelected {
                            spotifyFilter("Đang theo dõi", selected: current == "Đang theo dõi")
                                .transition(.opacity)
                        }
                    }
                    .playerGlass(cornerRadius: 18)
                    .id("podcastFilters")
                    Color.clear
                        .frame(width: 8, height: 1)
                        .id("podcastFiltersEnd")
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .padding(.vertical, 4)
            }
            .task(id: "\(current)-\(podcastScrollTrigger)") {
                if podcastSelected {
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        proxy.scrollTo("podcastFiltersEnd", anchor: .trailing)
                    }
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        proxy.scrollTo("podcastFiltersEnd", anchor: .trailing)
                    }
                } else if current == "Tất cả" {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        proxy.scrollTo("Tất cả", anchor: .leading)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: podcastSelected)
    }

    private func spotifyFilter(_ filter: String, selected: Bool) -> some View {
        Button {
            store.selectSpotifyFilter(filter)
            if filter == "Podcast" || filter == "Đang theo dõi" {
                podcastScrollTrigger += 1
            }
        } label: {
            Text(filter)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(selected ? AppColors.spotifyGreen : .clear, in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func homeContent(width: CGFloat) -> some View {
        let accent = store.accentColor
        let ytmMoodTransition: AnyTransition = reduceMotion
            ? .identity
            : .asymmetric(
                insertion: .opacity.combined(with: .offset(x: moodSlideDirection * 22)),
                removal: .opacity.combined(with: .offset(x: -moodSlideDirection * 14))
            )

        return Group {
            if store.platform == .YOUTUBE {
                ZStack {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let err = store.error {
                                ErrorBannerView(message: err) { store.refreshAll() }
                                    .padding(.horizontal, 16)
                            }

                            if store.loadingHome && store.ytmHome.shelves.isEmpty && store.ytmHome.quickPicks.isEmpty {
                                loadingSpinner(accent: accent)
                                    .transition(.opacity)
                            }

                            if !store.ytmHome.quickPicks.isEmpty {
                                quickTracks("Phát nhanh", tracks: store.ytmHome.quickPicks, columns: 3)
                            }
                            ForEach(store.ytmHome.shelves, id: \.title) { shelf in
                                let showTracks = !shelf.tracks.isEmpty && shelf.title != "Phát nhanh"
                                if showTracks {
                                    trackShelf(shelf.title, tracks: shelf.tracks, width: width, accent: accent)
                                }
                                if !shelf.cards.isEmpty {
                                    if !showTracks { SectionHeaderView(title: shelf.title) }
                                    CardShelfRow(cards: shelf.cards, artworkSize: min(190, max(124, width * 0.43))) { store.openCard($0) }
                                }
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 12)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: store.ytmHome.shelves.isEmpty)
                    }
                    .id(store.selectedYtmMood)
                    .transition(ytmMoodTransition)
                    .refreshable {
                        await store.refreshHomePage()
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: store.selectedYtmMood)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let err = store.error, store.spotifyHome.shelves.isEmpty && store.spotifyHome.recommendedTracks.isEmpty {
                            ErrorBannerView(message: err) { store.refreshAll() }
                                .padding(.horizontal, 16)
                        }

                        let spHome = store.spotifyHome
                        if store.loadingHome && spHome.shelves.isEmpty && spHome.recommendedTracks.isEmpty {
                            loadingSpinner(accent: AppColors.spotifyGreen)
                        }

                        if !spHome.recommendedTracks.isEmpty {
                            switch store.selectedSpotifyFilter {
                            case "Nhạc":
                                let tracks = Array(spHome.recommendedTracks.prefix(10))
                                SectionHeaderView(title: "Gợi ý hôm nay")
                                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                                    trackRow(track, queue: tracks, idx: index, accent: AppColors.spotifyGreen)
                                }
                            default:
                                EmptyView()
                            }
                        }

                        ForEach(spHome.shelves) { shelf in
                            let cards = store.selectedSpotifyFilter == "Playlist"
                                ? shelf.cards.filter { $0.kind == "playlist" }
                                : shelf.cards
                            if !cards.isEmpty {
                                SectionHeaderView(title: shelf.title)
                                CardShelfRow(cards: cards, artworkSize: min(166, max(116, width * 0.37))) { store.openCard($0) }
                            }
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 12)
                }
                .refreshable {
                    await store.refreshHomePage()
                }
            }
        }
    }

    private func trackShelf(_ title: String, tracks: [TrackItem], width: CGFloat, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title.isEmpty ? "Tuyển tập bài hát" : title)
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button {
                    store.playQueue(tracks, startIndex: 0)
                } label: {
                    Label("Phát tất cả", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        .background(accent.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 0) {
                    ForEach(Array(stride(from: 0, to: min(tracks.count, 18), by: 3)), id: \.self) { start in
                        VStack(spacing: 2) {
                            ForEach(start..<min(start + 3, tracks.count), id: \.self) { index in
                                trackRow(tracks[index], queue: tracks, idx: index, accent: accent)
                            }
                        }
                        .frame(width: max(240, width - 30))
                    }
                }
            }
        }
    }

    private func quickTracks(_ title: String, tracks: [TrackItem], columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderView(title: title)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                ForEach(Array(tracks.prefix(6).enumerated()), id: \.offset) { index, track in
                    Button {
                        store.playQueue(tracks, startIndex: index)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 10, fallbackURLString: track.youtubeThumbnailURL)
                                .aspectRatio(columns == 2 ? 1.65 : 1, contentMode: .fit)
                            Text(track.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.bottom, 6)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func trackRow(_ t: TrackItem, queue: [TrackItem], idx: Int, accent: Color) -> some View {
        TrackRowView(
            track: t,
            highlight: store.currentTrack?.id == t.id,
            accent: accent,
            isDownloaded: store.downloadedTracks.contains { $0.id == t.id },
            downloadProgress: store.downloadProgress[t.id],
            onDownload: { store.downloadTrack(t) },
            onInfo: {
                store.detailTrack = t
            }
        ) {
            store.playQueue(queue, startIndex: idx)
        }
    }

    private func loadingSpinner(accent: Color) -> some View {
        HStack {
            Spacer()
            ProgressView().tint(accent).padding(24)
            Spacer()
        }
    }
}

private enum SpotifySearchScope: String, CaseIterable {
    case all = "Tất cả"
    case music = "Nhạc"
    case shows = "Podcast"
    case episodes = "Tập podcast"
    case tracks = "Bài hát"
    case artists = "Nghệ sĩ"
    case albums = "Album"
    case playlists = "Playlist"
}

struct SearchScreen: View {
    @State private var scope = SpotifySearchScope.all
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFieldFocused: Bool
    @State private var editingQuery = false
    @State private var showsAllHistory = false
    @State private var confirmsClearHistory = false

    private var isYouTube: Bool { store.platform == .YOUTUBE }

    private func dismissKeyboard() {
        editingQuery = false
        searchFieldFocused = false
    }

    private func editQuery() {
        store.beginSearch()
        store.resumeSuggestionsIfNeeded()
        editingQuery = true
        searchFieldFocused = true
    }

    private func submitQuery(_ query: String) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editingQuery = false
        store.submitSearch(query)
        searchFieldFocused = false
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.searchActive && !isYouTube {
                Text("Tìm kiếm")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
            searchBar
            if store.searchActive && store.searchSubmitted {
                if isYouTube && !store.ytmSearchChips.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.ytmSearchChips) { chip in
                                Button {
                                    dismissKeyboard()
                                    store.selectYtmSearchChip(chip)
                                } label: {
                                    Text(chip.label)
                                        .font(.subheadline.weight(chip.isSelected ? .semibold : .medium))
                                        .padding(.horizontal, 13)
                                        .frame(minHeight: 34)
                                        .foregroundColor(chip.isSelected ? .black : .white)
                                        .background(
                                            chip.isSelected ? Color.white : Color.white.opacity(0.08),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .stroke(chip.isSelected ? Color.clear : Color.white.opacity(0.14), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(chip.isSelected ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                } else if !isYouTube {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(SpotifySearchScope.allCases, id: \.self) { choice in
                                Button { scope = choice } label: {
                                    Text(choice.rawValue).font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 14).frame(minHeight: 34)
                                        .foregroundColor(scope == choice ? (store.platform == .SPOTIFY ? .black : .white) : .white)
                                        .background(scope == choice ? AppColors.providerAccent(store.platform) : Color.white.opacity(0.09),
                                                    in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(scope == choice ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 6)
                    }
                }
            }
            ZStack {
                if store.searchActive {
                    searchResults
                        .transition(.opacity)
                } else {
                    SearchDiscoveryView(store: store)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: store.searchActive) { active in
            if !active {
                dismissKeyboard()
                scope = .all
                showsAllHistory = false
            }
        }
        .appDialog("Xóa toàn bộ lịch sử tìm kiếm?", message: "Áp dụng cho cả YouTube Music và Spotify.",
                   isPresented: $confirmsClearHistory, confirmTitle: "Xóa lịch sử", cancelTitle: "Hủy",
                   role: .destructive) {
            store.clearSearchHistory()
            showsAllHistory = false
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(store.searchActive ? AppColors.textSecondary : store.accentColor)
                    .accessibilityHidden(true)
                TextField(
                    isYouTube ? "Nhập để tìm trên YouTube Music" : "Tìm nhạc, nghệ sĩ, podcast",
                    text: Binding(get: { store.searchQuery }, set: { query in
                        if editingQuery { store.onSearchQueryChanged(query) }
                    })
                )
                .focused($searchFieldFocused)
                .font(.body)
                .tint(store.accentColor)
                .submitLabel(.search)
                .onSubmit {
                    submitQuery(store.searchQuery)
                }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(editingQuery)
                .accessibilityHidden(!editingQuery)
                .overlay {
                    if !editingQuery {
                        Button(action: editQuery) {
                            Rectangle().fill(.clear).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(store.searchQuery.isEmpty ? "Tìm nhạc, nghệ sĩ, podcast" : store.searchQuery)
                    }
                }

                if store.searchActive && !store.searchQuery.isEmpty {
                    Button {
                        store.onSearchQueryChanged("")
                        editQuery()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AppColors.textSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Xóa từ khóa")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 3)
            .frame(minHeight: 50)
            .background(Color.white.opacity(store.searchActive ? 0.08 : 0.14), in: RoundedRectangle(cornerRadius: isYouTube ? 25 : 16))
            .overlay {
                if !store.searchActive {
                    Button(action: editQuery) {
                        Rectangle().fill(.clear).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tìm nhạc, nghệ sĩ, podcast")
                }
            }

            if store.searchActive {
                Button {
                    dismissKeyboard()
                    store.endSearch()
                } label: {
                    Text("Hủy")
                        .font(.callout.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var podcastResults: some View {
        SpotifyPodcastSearchResults(store: store, podcasts: store.spotifyPodcasts,
                                    scope: $scope, dismissKeyboard: dismissKeyboard)
    }

    private var searchResults: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Color.clear.frame(height: 0).id("searchTop")
                LazyVStack(alignment: .leading, spacing: 6) {
                    let allSpotify = !isYouTube && store.searchSubmitted && scope == .all && !store.searchQuery.isEmpty
                    let podcastsOnly = !isYouTube && store.searchSubmitted && (scope == .shows || scope == .episodes)
                    if podcastsOnly { podcastResults }
                    if !podcastsOnly {
                        if let error = store.searchError {
                            ErrorBannerView(message: error) {
                                dismissKeyboard()
                                store.retrySearch()
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                        }
                        let showSpinner = !store.usingLocalSearch && (
                            store.loadingSearch || (store.loadingSuggestions && !store.suggest.hasAnyContent)
                        )
                        if showSpinner {
                            ProgressView()
                                .tint(store.accentColor)
                                .frame(maxWidth: .infinity)
                                .padding(20)
                        }
                        if store.searchSubmitted {
                            if isYouTube {
                                if let page = store.ytmSearchPage {
                                    ytmSubmittedResults(page)
                                } else if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    searchHint("Nhập từ khóa để tìm kiếm")
                                }
                            } else if scope != .all {
                                if let results = store.searchResults {
                                    if scope == .music {
                                        submittedResults(results.musicOnly)
                                    } else {
                                        filteredMusic(results)
                                    }
                                } else if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    searchHint("Nhập từ khóa để tìm kiếm")
                                }
                            } else if let results = store.searchResults {
                                submittedResults(results)
                            }
                        } else {
                            liveResults
                        }
                    }
                    if allSpotify { podcastResults }
                }
                .padding(.bottom, 12)
            }
            .onChange(of: scope) { _ in proxy.scrollTo("searchTop", anchor: .top) }
            .onChange(of: store.selectedYtmSearchParams) { _ in proxy.scrollTo("searchTop", anchor: .top) }
            .onChange(of: store.searchSubmitted) { submitted in
                if submitted { proxy.scrollTo("searchTop", anchor: .top) }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    @ViewBuilder
    private func filteredMusic(_ results: SearchResponse) -> some View {
        if scope == .tracks && !results.tracks.isEmpty {
            resultTracks(scope.rawValue, tracks: results.tracks)
        } else {
            let cards = scope == .artists ? results.artists : scope == .albums ? results.albums :
                scope == .playlists ? results.playlists : []
            if cards.isEmpty {
                if store.usingLocalSearch { searchHint("Chưa có kết quả phù hợp trên thiết bị") }
                else if !store.loadingSearch && !store.loadingSuggestions { searchHint("Không tìm thấy kết quả phù hợp") }
            } else {
                SectionHeaderView(title: scope.rawValue)
                CardShelfRow(cards: cards) {
                    dismissKeyboard()
                    store.openCard($0)
                }
            }
        }
    }

    @ViewBuilder
    private func topResult(_ hit: SpotifySearchHit) -> some View {
        switch hit {
        case .music(let card):
            searchHitRow(card) { store.openSearchHit(card) }
        case .show(let show):
            searchHitRow(CardItem(title: show.title, subtitle: "Podcast · " + show.publisher,
                                  thumb: show.artwork, kind: "show", id: show.id)) {
                store.openPodcastShow(show)
            }
        case .episode(let episode):
            searchHitRow(CardItem(title: episode.title, subtitle: episode.show?.title ?? "Tập podcast",
                                  thumb: episode.artwork ?? episode.show?.artwork, kind: "episode", id: episode.id)) {
                if episode.hasVideo { store.playPodcast(episode) }
                else { store.openPodcastEpisode(episode) }
            }
        }
    }

    @ViewBuilder
    private func ytmSubmittedResults(_ page: YtmSearchPage) -> some View {
        if page.topCard == nil && page.rows.isEmpty {
            if !store.loadingSearch {
                searchHint("Không tìm thấy kết quả phù hợp")
            }
        }
        if let top = page.topCard {
            ytmTopCardView(top, allRows: page.rows)
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 6)
        }
        ForEach(page.rows) { row in
            ytmResultRowView(row, allRows: page.rows)
        }
        if page.continuation != nil {
            HStack {
                Spacer()
                if store.loadingYtmMore {
                    ProgressView()
                        .tint(store.accentColor)
                        .padding(.vertical, 14)
                } else {
                    Color.clear
                        .frame(height: 24)
                        .onAppear {
                            store.loadMoreYtmSearchResults()
                        }
                }
                Spacer()
            }
        }
    }

    private func ytmTopCardView(_ top: YtmSearchTopCard, allRows: [YtmSearchRow]) -> some View {
        let row = top.row
        let playing = row.track.map { store.currentTrack?.id == $0.id } ?? false
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Button {
                    dismissKeyboard()
                    store.openYtmSearchRow(row, from: [row] + allRows)
                } label: {
                    HStack(spacing: 12) {
                        ytmSearchThumb(row, isTopCard: true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.title)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(playing ? store.accentColor : .white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if !row.subtitle.isEmpty {
                                Text(row.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundColor(AppColors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let tr = row.track {
                    Button {
                        dismissKeyboard()
                        store.detailTrack = tr
                    } label: {
                        Image(systemName: "ellipsis")
                            .rotationEffect(.degrees(90))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .frame(width: 32, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    store.openYtmSearchRow(row, from: [row] + allRows)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(top.primaryLabel)
                            .font(.system(size: 14.5, weight: .semibold))
                    }
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    dismissKeyboard()
                    if let tr = row.track {
                        store.detailTrack = tr
                    } else if let card = row.card {
                        store.openSearchHit(card)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 14, weight: .semibold))
                        Text(top.secondaryLabel)
                            .font(.system(size: 14.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if !top.relatedRows.isEmpty {
                Divider()
                    .background(Color.white.opacity(0.1))
                if let header = top.relatedHeader, !header.isEmpty {
                    Text(header.uppercased())
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                        .tracking(0.4)
                }
                VStack(spacing: 10) {
                    ForEach(top.relatedRows) { sub in
                        ytmRelatedRowView(sub, siblings: top.relatedRows)
                    }
                }
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func ytmRelatedRowView(_ row: YtmSearchRow, siblings: [YtmSearchRow]) -> some View {
        let playing = row.track.map { store.currentTrack?.id == $0.id } ?? false
        return HStack(spacing: 10) {
            Button {
                dismissKeyboard()
                store.openYtmSearchRow(row, from: siblings)
            } label: {
                HStack(spacing: 10) {
                    AsyncArtworkView(urlString: row.track?.artworkURL ?? row.thumb, cornerRadius: 6, fallbackURLString: row.track?.youtubeThumbnailURL)
                        .frame(width: 64, height: 36)
                        .clipped()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(playing ? store.accentColor : .white)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            if let badge = row.badgeText, !badge.isEmpty {
                                Text(badge)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(.white.opacity(0.9))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            Text(row.subtitle)
                                .font(.system(size: 12))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let tr = row.track {
                Button {
                    dismissKeyboard()
                    store.detailTrack = tr
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 28, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func ytmResultRowView(_ row: YtmSearchRow, allRows: [YtmSearchRow]) -> some View {
        let playing = row.track.map { store.currentTrack?.id == $0.id } ?? false
        return HStack(spacing: 12) {
            Button {
                dismissKeyboard()
                store.openYtmSearchRow(row, from: allRows)
            } label: {
                HStack(spacing: 12) {
                    ytmSearchThumb(row, isTopCard: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(playing ? store.accentColor : .white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !row.subtitle.isEmpty {
                            Text(row.subtitle)
                                .font(.system(size: 12.5))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let tr = row.track {
                let isDownloaded = store.downloadedTracks.contains { $0.id == tr.id }
                let progress = store.downloadProgress[tr.id]
                Button {
                    dismissKeyboard()
                    store.downloadTrack(tr)
                } label: {
                    if let progress {
                        ProgressView(value: progress)
                            .progressViewStyle(.circular)
                            .tint(store.accentColor)
                            .scaleEffect(0.72)
                            .frame(width: 30, height: 34)
                    } else {
                        Image(systemName: isDownloaded ? "checkmark.circle.fill" : "arrow.down.circle")
                            .font(.system(size: 17))
                            .foregroundColor(isDownloaded ? store.accentColor : AppColors.textSecondary)
                            .frame(width: 30, height: 34)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)

                Button {
                    dismissKeyboard()
                    store.detailTrack = tr
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.78))
                        .frame(width: 28, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
    }

    @ViewBuilder
    private func ytmSearchThumb(_ row: YtmSearchRow, isTopCard: Bool) -> some View {
        let url = row.track?.artworkURL ?? row.thumb
        let fallback = row.track?.youtubeThumbnailURL
        if row.isWideThumb {
            AsyncArtworkView(urlString: url, cornerRadius: 6, fallbackURLString: fallback)
                .frame(width: isTopCard ? 76 : 72, height: isTopCard ? 44 : 42)
                .clipped()
        } else if row.isRoundThumb {
            AsyncArtworkView(urlString: url, cornerRadius: isTopCard ? 28 : 26, fallbackURLString: fallback)
                .frame(width: isTopCard ? 56 : 52, height: isTopCard ? 56 : 52)
        } else {
            AsyncArtworkView(urlString: url, cornerRadius: 6, fallbackURLString: fallback)
                .frame(width: isTopCard ? 56 : 52, height: isTopCard ? 56 : 52)
        }
    }

    @ViewBuilder
    private func submittedResults(_ res: SearchResponse) -> some View {
        let top = isYouTube ? [res.youtubeTop].compactMap { $0 } : (res.spotifyTop ?? [])
        if !top.isEmpty {
            SectionHeaderView(title: "Kết quả hàng đầu")
            ForEach(Array(top.enumerated()), id: \.offset) { _, hit in topResult(hit) }
        }
        if top.isEmpty && res.tracks.isEmpty && res.videos.isEmpty &&
            res.artists.isEmpty && res.albums.isEmpty && res.playlists.isEmpty &&
            res.community?.isEmpty != false && res.podcasts?.isEmpty != false {
            if !store.loadingSearch && !store.loadingSuggestions {
                searchHint(store.usingLocalSearch ? "Chưa có kết quả phù hợp trên thiết bị" : "Không tìm thấy kết quả")
            }
        }
        if !res.tracks.isEmpty {
            resultTracks("Bài hát", tracks: res.tracks, limit: 4)
        }
        if !res.artists.isEmpty {
            SectionHeaderView(title: "Nghệ sĩ")
            CardShelfRow(cards: res.artists) {
                dismissKeyboard()
                store.openCard($0)
            }
        }
        if !res.albums.isEmpty {
            SectionHeaderView(title: "Album")
            CardShelfRow(cards: res.albums) {
                dismissKeyboard()
                store.openCard($0)
            }
        }
        if !res.videos.isEmpty {
            resultTracks("Video nhạc", tracks: res.videos)
        }
        if res.tracks.count > 4 {
            resultTracks("Bài hát khác", tracks: res.tracks, offset: 4)
        }
        if !res.playlists.isEmpty {
            SectionHeaderView(title: "Playlist")
            CardShelfRow(cards: res.playlists) {
                dismissKeyboard()
                store.openCard($0)
            }
        }
        if let community = res.community, !community.isEmpty {
            SectionHeaderView(title: "Playlist cộng đồng")
            CardShelfRow(cards: community) { dismissKeyboard(); store.openCard($0) }
        }
    }

    @ViewBuilder
    private func resultTracks(_ title: String, tracks: [TrackItem], offset: Int = 0, limit: Int? = nil) -> some View {
        HStack {
            SectionHeaderView(title: title)
            if !isYouTube, let limit, tracks.count > limit {
                Spacer()
                Button("Xem tất cả") { scope = .tracks }
                    .font(.subheadline).foregroundStyle(AppColors.providerAccent(store.platform)).padding(.trailing, 16)
            }
        }
        ForEach(Array(tracks.enumerated().dropFirst(offset).prefix(limit ?? tracks.count)), id: \.offset) { idx, t in
            TrackRowView(
                track: t,
                highlight: store.currentTrack?.id == t.id,
                accent: store.accentColor,
                isDownloaded: store.downloadedTracks.contains { $0.id == t.id },
                downloadProgress: store.downloadProgress[t.id],
                onDownload: {
                    dismissKeyboard()
                    store.downloadTrack(t)
                },
                onInfo: {
                    dismissKeyboard()
                    store.detailTrack = t
                }
            ) {
                dismissKeyboard()
                store.playFromSearch(tracks, startIndex: idx)
            }
        }
    }

    @ViewBuilder
    private var liveResults: some View {
        let hasQuery = !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let artists = isYouTube ? store.recentlyPlayedYouTubeArtists : []
        if !hasQuery && store.recentSearchEntries.isEmpty && artists.isEmpty {
            searchHint(isYouTube ? "Nhập tên bài hát, nghệ sĩ, album hoặc danh sách phát." : "Nhập tên bài hát, nghệ sĩ, chương trình hoặc tập podcast.")
        } else if hasQuery && !store.loadingSearch && !store.loadingSuggestions
                    && store.searchError == nil && !store.usingLocalSearch && !store.suggest.hasAnyContent {
            searchHint("Chưa có gợi ý. Bấm Tìm trên bàn phím để xem kết quả.")
        }
        if !hasQuery && !store.recentSearchEntries.isEmpty {
            SectionHeaderView(title: "Tìm kiếm gần đây")
            ForEach(store.recentSearchEntries.prefix(showsAllHistory ? store.recentSearchEntries.count : 5)) { entry in
                if let track = entry.track {
                    recentSearchTrackRow(
                        track: track,
                        highlight: store.currentTrack?.id == track.id,
                        accent: store.accentColor,
                        onDelete: { store.removeRecentSearchEntry(entry) }
                    ) {
                        dismissKeyboard()
                        store.playFromSearch([track], startIndex: 0)
                    }
                } else if !entry.query.isEmpty {
                    suggestionRow(
                        text: entry.query,
                        isHistory: true,
                        onDelete: { store.removeRecentSearchEntry(entry) }
                    ) {
                        submitQuery(entry.query)
                    }
                }
            }
            if store.recentSearchEntries.count > 5 {
                Button(showsAllHistory ? "Thu gọn" : "Xem thêm") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                        showsAllHistory.toggle()
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.accentColor)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            Button("Xóa toàn bộ lịch sử tìm kiếm", role: .destructive) {
                confirmsClearHistory = true
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColors.textSecondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        if !hasQuery && !artists.isEmpty {
            SectionHeaderView(title: "Có thể bạn thích")
            ForEach(artists.prefix(8), id: \.self) { artist in
                suggestionRow(text: artist, isHistory: false, isCompletion: true) {
                    submitQuery(artist)
                }
            }
        }
        if isYouTube && !store.suggest.hits.isEmpty {
            let leadTerms = Array(store.suggest.suggestions.prefix(2))
            let tailTerms = Array(store.suggest.suggestions.dropFirst(2))
            ForEach(leadTerms) { term in
                suggestionRow(
                    text: term.text,
                    isHistory: term.forget != nil,
                    isCompletion: true,
                    onFill: {
                        editingQuery = true
                        searchFieldFocused = true
                        store.fillSearchQuery(term.text)
                    }
                ) {
                    submitQuery(term.text)
                }
            }
            ForEach(store.suggest.hits, id: \.uniqueKey) { hit in
                searchHitRow(hit) { store.openSearchHit(hit) }
            }
            ForEach(tailTerms) { term in
                suggestionRow(
                    text: term.text,
                    isHistory: term.forget != nil,
                    isCompletion: true,
                    onFill: {
                        editingQuery = true
                        searchFieldFocused = true
                        store.fillSearchQuery(term.text)
                    }
                ) {
                    submitQuery(term.text)
                }
            }
        } else {
            completionTerms
            if !store.suggest.spotifyHits.isEmpty {
                ForEach(Array(store.suggest.spotifyHits.enumerated()), id: \.offset) { _, hit in
                    topResult(hit)
                }
            }
            if !store.suggest.hits.isEmpty {
                SectionHeaderView(title: "Kết quả hàng đầu")
                ForEach(store.suggest.hits, id: \.uniqueKey) { hit in
                    searchHitRow(hit) { store.openSearchHit(hit) }
                }
            }
        }
    }

    private func searchHitRow(_ hit: CardItem, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button {
                dismissKeyboard()
                action()
            } label: {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: hit.track?.artworkURL ?? hit.thumb, cornerRadius: hit.round ? 24 : 6, fallbackURLString: hit.track?.youtubeThumbnailURL)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(isYouTube ? hit.subtitle : (hit.track.map { "Bài hát · \($0.artist)" } ?? hit.subtitle))
                            .font(.system(size: 12.5))
                            .foregroundColor(AppColors.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isYouTube, let tr = hit.track {
                Button {
                    dismissKeyboard()
                    store.detailTrack = tr
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                        .frame(width: 30, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, isYouTube ? 10 : 16)
    }

    private var completionTerms: some View {
        ForEach(store.suggest.suggestions) { term in
            suggestionRow(
                text: term.text,
                isHistory: term.forget != nil,
                isCompletion: true,
                onFill: {
                    editingQuery = true
                    searchFieldFocused = true
                    store.fillSearchQuery(term.text)
                }
            ) {
                submitQuery(term.text)
            }
        }
    }

    private func searchHint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(AppColors.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(24)
    }

    private func suggestionRow(
        text: String,
        isHistory: Bool,
        onDelete: (() -> Void)? = nil,
        isCompletion: Bool = false,
        onFill: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Button(action: action) {
                HStack(spacing: 12) {
                    Image(systemName: isHistory ? "clock.arrow.circlepath" : "magnifyingglass")
                        .font(.system(size: 15))
                        .foregroundColor(AppColors.textSecondary)
                        .frame(width: 22)
                    suggestionText(text, emphasizeCompletion: isCompletion)
                        .font(.body)
                        .lineLimit(1)
                    Spacer()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onFill {
                Button(action: onFill) {
                    Image(systemName: "arrow.up.left")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AppColors.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Điền từ khóa \(text)")
            } else if isCompletion {
                Image(systemName: "arrow.up.left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AppColors.textSecondary)
                    .frame(width: 32, height: 44)
                    .accessibilityHidden(true)
            }

            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Xóa tìm kiếm \(text)")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
    }

    private func suggestionText(_ text: String, emphasizeCompletion: Bool) -> Text {
        let query = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard emphasizeCompletion, !query.isEmpty,
              let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return Text(text).foregroundColor(.white)
        }
        var matched = AttributedString(String(text[match]))
        matched.foregroundColor = AppColors.textSecondary
        let label = AttributedString(String(text[..<match.lowerBound])) + matched
            + AttributedString(String(text[match.upperBound...]))
        return Text(label).foregroundColor(.white)
    }

    private func recentSearchTrackRow(
        track: TrackItem,
        highlight: Bool,
        accent: Color,
        onDelete: @escaping () -> Void,
        onTap: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Button(action: onTap) {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                        .frame(width: 46, height: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(highlight ? accent : .white)
                            .lineLimit(1)
                        Text("Bài hát · \(track.artist)")
                            .font(.system(size: 12.5))
                            .foregroundColor(AppColors.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
    }
}

struct CollectionDetailView: View {
    @ObservedObject var store: PlayerStore
    let detail: CollectionDetail
    @State private var sharing = false
    @State private var refresh = 0
    @State private var editingCover = false
    @State private var customCover: Data?
    @State private var editingPlaylist = false
    @State private var editExpanded = false
    @State private var itemDraft: CollectionDetail?
    @State private var writingPlaylist = false
    @State private var trackToRemove: TrackItem?
    @State private var episodeToRemove: SpotifyPodcastEpisode?
    @State private var playlistToRemove: PlayerStore.PlaylistRemoval?
    @State private var playlistError: String?
    @State private var showingPreview = false
    @State private var showingAddPicker = false
    @State private var confirmingDownload = false
    @State private var albumPalette: ArtworkPalette?

    var body: some View {
        Group {
            if detail.kind == "playlist" {
                playlistDetail
            } else if detail.kind == "artist" {
                ArtistDetailView(store: store, detail: detail)
            } else {
                standardDetail
            }
        }
        .sheet(isPresented: $sharing) {
            if let link = detail.playlistShareURL {
                PlaylistShareSheet(content: PlaylistShareContent(detail: detail, link: link))
            }
        }
        .sheet(item: $itemDraft) { draft in
            PlaylistItemsEditor(store: store, tracks: draft.tracks, episodes: draft.playlistEpisodes ?? [],
                                order: draft.playlistOrder) {
                try await store.savePlaylistItems($0, original: draft)
                refresh += 1
            }
        }
        .sheet(isPresented: $editingPlaylist) { playlistEditor(coverOnly: false) }
        .fullScreenCover(isPresented: $editingCover) { playlistEditor(coverOnly: true) }
        .fullScreenCover(isPresented: $showingPreview) {
            let previewItems = PlaylistDraftItem.items(
                tracks: detail.tracks,
                episodes: detail.playlistEpisodes ?? [],
                order: detail.playlistOrder
            )
            PlaylistTrackPreviewFeedView(store: store, title: detail.title, items: previewItems)
        }
        .sheet(isPresented: $showingAddPicker) {
            NavigationStack {
                ScrollView {
                    PlaylistAddSection(
                        store: store,
                        mode: detail.platform,
                        tracks: detail.tracks,
                        episodes: detail.playlistEpisodes ?? [],
                        refresh: refresh,
                        addTrack: { track in
                            try await store.addToPlaylist(detail.playlistCard, track: track)
                            refresh += 1
                        },
                        addEpisode: { episode in
                            try await store.addToPlaylist(detail.playlistCard, episode: episode)
                            refresh += 1
                        }
                    )
                    .padding(.top, 12)
                }
                .background(playlistDetailSurface.ignoresSafeArea())
                .navigationTitle("Thêm vào danh sách phát")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Xong") { showingAddPicker = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
        .onChange(of: detail.id) { _ in
            customCover = nil
            albumPalette = nil
        }
        .task(id: store.spotifyPodcasts.sessionID) {
            guard detail.kind == "playlist", detail.platform == .SPOTIFY else { return }
            await store.resolveSpotifyUser()
        }
        .onChange(of: canManagePlaylist) { allowed in
            if !allowed {
                itemDraft = nil
                editExpanded = false
                editingPlaylist = false
                editingCover = false
                trackToRemove = nil
                episodeToRemove = nil
            }
        }
        .appDialog("Bỏ bài hát?", message: trackToRemove.map { "Bỏ “\($0.title)” khỏi danh sách phát này?" },
                   isPresented: Binding(get: { trackToRemove != nil }, set: { if !$0 { trackToRemove = nil } }),
                   confirmTitle: "Bỏ bài hát", cancelTitle: "Hủy", role: .destructive) {
            guard let track = trackToRemove else { return }
            writePlaylist {
                guard detail.tracks.filter({ $0.libraryKey == track.libraryKey }).count == 1 else {
                    throw PlaylistEditError.ambiguous
                }
                try await store.removePlaylistTrack(track, from: detail)
            }
        }
        .appDialog("Xóa tập khỏi danh sách phát?", message: episodeToRemove?.title,
                   isPresented: Binding(get: { episodeToRemove != nil }, set: { if !$0 { episodeToRemove = nil } }),
                   confirmTitle: "Xóa", cancelTitle: "Hủy", role: .destructive) {
            guard let episode = episodeToRemove, canManagePlaylist else { return }
            writePlaylist {
                let rows = PlaylistDraftItem.items(tracks: detail.tracks, episodes: detail.playlistEpisodes ?? [],
                                                   order: detail.playlistOrder)
                guard rows.filter({ $0.episode?.id == episode.id }).count == 1 else { throw PlaylistEditError.ambiguous }
                try await store.savePlaylistItems(rows.filter { $0.episode?.id != episode.id }, original: detail)
                refresh += 1
            }
        }
        .appDialog("Bỏ playlist?", message: playlistToRemove?.confirmationMessage,
                   isPresented: Binding(get: { playlistToRemove != nil }, set: { if !$0 { playlistToRemove = nil } }),
                   confirmTitle: playlistToRemove?.deletesOwnedPlaylist == true ? "Xóa vĩnh viễn" : "Bỏ khỏi thư viện",
                   cancelTitle: "Hủy", role: .destructive) {
            guard let removal = playlistToRemove else { return }
            writePlaylist {
                try await store.removeProviderPlaylist(removal)
                if store.collectionDetail?.id == detail.id, store.platform == detail.platform { store.closeCollection() }
            }
        }
        .libraryError($playlistError)
        .appDialog(
            "Tải xuống danh sách?",
            message: "Tải \(detail.tracks.count) bài hát trong “\(detail.title)” về máy để nghe ngoại tuyến?",
            isPresented: $confirmingDownload,
            confirmTitle: "Tải xuống",
            cancelTitle: "Hủy"
        ) {
            for t in detail.tracks { store.downloadTrack(t) }
        }
    }

    private var canManagePlaylist: Bool {
        canUsePlaylist && (detail.platform != .SPOTIFY || store.ownsSpotifyPlaylist(detail.playlistCard))
    }

    private var canUsePlaylist: Bool {
        store.isLibrarySignedIn(on: detail.platform) && detail.playlistShareURL != nil
            && !store.loadingCollection && store.error == nil
    }

    private var playlistDetail: some View {
        let episodes = detail.playlistEpisodes ?? []
        let mixed = !detail.tracks.isEmpty && !episodes.isEmpty
        let rows = mixed ? PlaylistDraftItem.items(tracks: detail.tracks, episodes: episodes, order: detail.playlistOrder) : []
        let service = detail.platform == .SPOTIFY ? "Spotify" : "YouTube Music"
        let subtitle = detail.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstArt = detail.tracks.first?.artworkURL ?? episodes.first?.artwork
        let firstFallback = detail.tracks.first?.youtubeThumbnailURL ?? episodes.first?.show?.artwork
        let collageArts = detail.tracks.compactMap { $0.artworkURL ?? $0.youtubeThumbnailURL }
            + episodes.compactMap { $0.artwork ?? $0.show?.artwork }
        return PlaylistDetailPage(title: detail.title, subtitle: subtitle.isEmpty ? service : subtitle,
                                  description: detail.playlistDescription ?? "", tracks: detail.tracks, loading: store.loadingCollection,
                                  tracksUnavailable: store.error != nil,
                                  episodesCount: detail.playlistEpisodes?.count ?? 0,
                                  source: PlaylistArtworkSource(cover: customCover, url: detail.thumb ?? firstArt, fallbackURL: firstFallback),
                                  onBack: store.closeCollection, onRefresh: {
                guard !store.loadingCollection, !writingPlaylist else { return }
                do { try await store.refreshPlaylist(detail) }
                catch is CancellationError { return }
                catch { playlistError = error.localizedDescription }
                refresh += 1
            }, onEdit: canManagePlaylist ? { editingPlaylist = true } : nil,
               onCover: canManagePlaylist && detail.platform == .SPOTIFY ? { editingCover = true } : nil) { size in
            if let customCover, let image = UIImage(data: customCover) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: size, height: size).clipped()
            } else if let remoteThumb = detail.thumb, !remoteThumb.isEmpty {
                AsyncArtworkView(urlString: remoteThumb, cornerRadius: 0, fallbackTint: AppColors.providerAccent(detail.platform))
                    .frame(width: size, height: size)
            } else {
                PlaylistCollageCover(
                    urls: collageArts,
                    fallbackURL: firstFallback,
                    size: size,
                    cornerRadius: 0,
                    tint: AppColors.providerAccent(detail.platform)
                )
            }
        } controls: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    if !detail.tracks.isEmpty || !(detail.playlistEpisodes ?? []).isEmpty {
                        PlaylistPreviewButton(
                            artworkURL: detail.thumb ?? detail.tracks.first?.artworkURL ?? detail.playlistEpisodes?.first?.artwork,
                            fallbackURL: detail.tracks.first?.youtubeThumbnailURL ?? detail.playlistEpisodes?.first?.show?.artwork
                        ) {
                            showingPreview = true
                        }
                    }
                    Button {
                        confirmingDownload = true
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 22))
                            .foregroundStyle(Color.white.opacity(detail.tracks.isEmpty ? 0.35 : 0.80))
                            .frame(width: 34, height: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(detail.tracks.isEmpty)
                    .accessibilityLabel("Tải xuống danh sách")

                    if let link = detail.playlistShareURL, detail.platform == .SPOTIFY {
                        SpotifyShareButton(url: link) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 20))
                                .foregroundStyle(Color.white.opacity(0.80))
                                .frame(width: 34, height: 44)
                        }
                        .disabled(store.loadingCollection)
                    } else if detail.playlistShareURL != nil {
                        Button { sharing = true } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 20))
                                .foregroundStyle(Color.white.opacity(0.80))
                                .frame(width: 34, height: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.loadingCollection)
                        .accessibilityLabel("Chia sẻ playlist")
                    }
                    if canUsePlaylist {
                        Menu {
                            if canManagePlaylist {
                                Button {
                                    editingPlaylist = true
                                } label: {
                                    Label("Tên và thông tin chi tiết", systemImage: "pencil")
                                }
                                Button {
                                    itemDraft = detail
                                } label: {
                                    Label("Chỉnh sửa danh sách phát", systemImage: "line.3.horizontal")
                                }
                            }
                            if detail.platform == .SPOTIFY && !canManagePlaylist {
                                Button {
                                    writePlaylist {
                                        if isInLibrary {
                                            playlistToRemove = try await store.preparePlaylistRemoval(detail.playlistCard, on: .SPOTIFY)
                                        } else {
                                            try await store.saveSpotifyPlaylist(detail.playlistCard)
                                        }
                                    }
                                } label: {
                                    Label(isInLibrary ? "Bỏ khỏi thư viện" : "Lưu vào thư viện",
                                          systemImage: isInLibrary ? "checkmark.circle.fill" : "plus.circle")
                                }
                            }
                            if detail.platform == .SPOTIFY, let link = detail.playlistShareURL {
                                Button {
                                    UIPasteboard.general.string = link.absoluteString
                                } label: {
                                    Label("Sao chép liên kết", systemImage: "link")
                                }
                            }
                            if isInLibrary {
                                Button(role: .destructive) {
                                    writePlaylist {
                                        playlistToRemove = try await store.preparePlaylistRemoval(detail.playlistCard, on: detail.platform)
                                    }
                                } label: {
                                    Label("Bỏ khỏi thư viện", systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 20))
                                .foregroundStyle(Color.white.opacity(0.80))
                                .frame(width: 34, height: 44)
                        }
                        .accessibilityLabel("Tùy chọn playlist")
                        .disabled(writingPlaylist)
                    }
                    Spacer(minLength: 4)
                    if !detail.tracks.isEmpty {
                        PlaylistPrimaryPlaybackControls(store: store, tracks: detail.tracks) {
                            if mixed {
                                store.playMixedPlaylist(rows)
                            } else {
                                let list = store.shuffleEnabled ? detail.tracks.shuffled() : detail.tracks
                                store.playQueue(list, startIndex: 0)
                            }
                        }
                    } else if let episodes = detail.playlistEpisodes, let first = episodes.first {
                        Button {
                            store.playPodcast(first, playlist: episodes)
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: 21, weight: .bold))
                                .foregroundStyle(.black)
                                .offset(x: 1.5)
                                .frame(width: 52, height: 52)
                                .background(AppColors.spotifyGreen, in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if canManagePlaylist {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            PlaylistPillActionButton(icon: "plus", title: "Thêm") {
                                showingAddPicker = true
                            }
                            PlaylistPillActionButton(icon: "line.3.horizontal", title: "Chỉnh sửa") {
                                itemDraft = detail
                            }
                            PlaylistPillActionButton(icon: "pencil", title: "Tên và thông tin chi tiết") {
                                editingPlaylist = true
                            }
                        }
                    }
                    .disabled(writingPlaylist)
                }
            }
        } content: {
            if store.loadingCollection && detail.tracks.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else if detail.tracks.isEmpty {
                if let error = store.error {
                    ErrorBannerView(message: error) {
                        store.openCard(CardItem(title: detail.title, subtitle: detail.subtitle,
                                                thumb: detail.thumb, kind: detail.kind, id: detail.id))
                    }
                    .padding(.horizontal, 18)
                } else if !canManagePlaylist && (detail.playlistEpisodes ?? []).isEmpty {
                    Text("Danh sách phát chưa có bài hát.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 18)
                }
            } else if mixed {
                MixedPlaylistRows(store: store, rows: rows, remove: canManagePlaylist && !writingPlaylist ? { item in
                    if let track = item.track { trackToRemove = track }
                    else { episodeToRemove = item.episode }
                } : nil)
                .task(id: detail.id) { await store.spotifyPodcasts.refreshSavedEpisodes(episodes) }
            } else {
                LazyVStack(spacing: 4) {
                    LibraryTrackRows(store: store, tracks: detail.tracks,
                                     onRemoveFromPlaylist: canManagePlaylist && !writingPlaylist ? { trackToRemove = $0 } : nil)
                }
            }
            if !mixed && !episodes.isEmpty {
                LazyVStack(spacing: 4) {
                    ForEach(PlaylistRowIndex.rows(episodes, by: \.id)) { row in
                        let episode = episodes[row.index]
                        PlaylistEpisodeRow(store: store, episode: episode, playlist: episodes)
                            .playlistDeleteSwipe(enabled: canManagePlaylist && !writingPlaylist) {
                                episodeToRemove = episode
                            }
                    }
                }
                .task(id: detail.id) { await store.spotifyPodcasts.refreshSavedEpisodes(episodes) }
                .onDisappear { store.spotifyPodcasts.stopPreview() }
            }
            if canManagePlaylist {
                PlaylistAddSection(store: store, mode: detail.platform, tracks: detail.tracks,
                                   episodes: detail.playlistEpisodes ?? [], refresh: refresh, addTrack: { track in
                    try await store.addToPlaylist(detail.playlistCard, track: track)
                }, addEpisode: { episode in
                    try await store.addToPlaylist(detail.playlistCard, episode: episode)
                }).id(detail.id)
            }
        }
    }

    private var isInLibrary: Bool {
        let playlists = detail.platform == .SPOTIFY ? store.spotifyLibrary.playlists : store.ytmLibrary.playlists
        let id = LibraryEntryID.providerPlaylist(detail.playlistCard, on: detail.platform)
        return playlists.contains { LibraryEntryID.providerPlaylist($0, on: detail.platform) == id }
    }

    private func playlistEditor(coverOnly: Bool) -> some View {
        let draft = PersonalPlaylist(title: detail.title, description: detail.playlistDescription ?? "",
                                     cover: customCover, tracks: detail.tracks)
        return PlaylistForm(draft: draft, platform: detail.platform, coverOnly: coverOnly,
                            remote: true, artworkURL: detail.thumb, isPublic: detail.playlistPublic,
                            onDelete: isInLibrary && detail.platform == .SPOTIFY ? {
            let removal = try await store.preparePlaylistRemoval(detail.playlistCard, on: detail.platform)
            try await store.removeProviderPlaylist(removal)
            store.closeCollection()
        } : nil, onSave: { updated, visibility in
            if updated.cover != customCover, let data = updated.cover {
                try await store.uploadCover(data, for: detail)
                customCover = data
            }
            if !coverOnly && (updated.title != detail.title || updated.description != draft.description || visibility != nil) {
                let description = updated.description == draft.description ? nil : updated.description
                try await store.updatePlaylist(detail, title: updated.title, description: description, isPublic: visibility)
            }
        })
    }

    private func writePlaylist(_ action: @escaping () async throws -> Void) {
        guard !writingPlaylist else { return }
        writingPlaylist = true
        Task {
            defer { writingPlaylist = false }
            do { try await action() }
            catch is CancellationError { return }
            catch { playlistError = error.localizedDescription }
        }
    }

    private var standardDetail: some View {
        let accent = store.accentColor
        return VStack(spacing: 0) {
            HStack {
                Button { store.closeCollection() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(8)
                }
                Text(detail.title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    AsyncArtworkView(urlString: detail.thumb, cornerRadius: 16)
                        .frame(width: 190, height: 190)
                        .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
                        .padding(.top, 8)

                    VStack(spacing: 4) {
                        Text(detail.title)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                        Text(detail.subtitle)
                            .font(.system(size: 13.5))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .padding(.horizontal, 20)

                    if !detail.tracks.isEmpty {
                        Button {
                            store.playQueue(detail.tracks, startIndex: 0)
                        } label: {
                            Label("Phát tất cả", systemImage: "play.fill")
                                .font(.system(size: 14.5, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 10)
                                .background(Capsule().fill(Color.white))
                        }
                    }

                    if store.loadingCollection && detail.tracks.isEmpty {
                        ProgressView().tint(accent).padding(24)
                    }

                    LazyVStack(spacing: 2) {
                        ForEach(Array(detail.tracks.enumerated()), id: \.offset) { idx, t in
                            TrackRowView(
                                track: t,
                                highlight: store.currentTrack?.id == t.id,
                                accent: accent,
                                isDownloaded: store.downloadedTracks.contains { $0.id == t.id },
                                downloadProgress: store.downloadProgress[t.id],
                                onDownload: { store.downloadTrack(t) },
                                onInfo: {
                                    store.detailTrack = t
                                }
                            ) {
                                store.playQueue(detail.tracks, startIndex: idx)
                            }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .background {
            GeometryReader { bounds in
                ZStack(alignment: .top) {
                    Color(hex: 0x090A0F)
                    LinearGradient(
                        stops: [
                            .init(color: (albumPalette?.primary ?? Color(hex: 0x1E222B)).opacity(0.90), location: 0.0),
                            .init(color: (albumPalette?.secondary ?? Color(hex: 0x13161E)).opacity(0.68), location: 0.34),
                            .init(color: Color(hex: 0x090A0F), location: 0.68),
                            .init(color: Color(hex: 0x090A0F), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: max(540, bounds.size.height * 0.72))
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .task(id: detail.thumb ?? detail.tracks.first?.artworkURL ?? detail.id) {
            let primary = detail.thumb ?? detail.tracks.first?.artworkURL
            let fallback = detail.tracks.first?.youtubeThumbnailURL
            let urls = ArtworkURL.candidates(primary: primary, fallback: fallback)
            guard !urls.isEmpty else { return }
            guard let image = await ArtworkLoader.shared.image(from: urls, maximumPixels: 160),
                  !Task.isCancelled else { return }
            let extracted = await Task.detached(priority: .utility) {
                ArtworkPalette.extract(from: image)
            }.value
            guard !Task.isCancelled, let extracted else { return }
            withAnimation(.easeInOut(duration: 0.28)) {
                albumPalette = extracted
            }
        }
    }
}

struct SectionHeaderView: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 18, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }
}

struct ErrorBannerView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(message)
                .font(.system(size: 13))
                .foregroundColor(.white)
                .lineLimit(3)
            Spacer()
            Button("Thử lại", action: onRetry)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.18)))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.red.opacity(0.26)))
    }
}

struct QueueRowReorder {
    let update: (_ translation: CGFloat, _ globalY: CGFloat?) -> Void
    let finish: (CGFloat) -> Void
    let cancel: () -> Void

    func gesture(active: GestureState<Bool>, holdDuration: Double = 0.35) -> some Gesture {
        LongPressGesture(minimumDuration: holdDuration, maximumDistance: 10)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .updating(active) { value, active, _ in
                switch value {
                case .first(true), .second(true, _): active = true
                default: break
                }
            }
            .onChanged { value in
                switch value {
                case .first(true):
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    update(0, nil)
                case .second(true, let drag):
                    update(drag?.translation.height ?? 0, drag?.location.y)
                default: break
                }
            }
            .onEnded { value in
                if case .second(true, let drag) = value {
                    finish(drag?.translation.height ?? 0)
                } else {
                    cancel()
                }
            }
    }
}

/// Native UILongPressGestureRecognizer overlay for queue cards:
/// allows vertical scrolling and horizontal page swiping to work without any SwiftUI DragGesture conflict,
/// while holding still for 0.45s anywhere on the card smoothly drags to reorder.
struct QueueCardLongPress: UIViewRepresentable {
    let reorder: QueueRowReorder
    let onTap: () -> Void
    var holdDuration: Double = 0.45

    func makeCoordinator() -> Coordinator {
        Coordinator(reorder: reorder, onTap: onTap)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = holdDuration
        longPress.allowableMovement = 8
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator
        view.addGestureRecognizer(longPress)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.require(toFail: longPress)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.reorder = reorder
        context.coordinator.onTap = onTap
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var reorder: QueueRowReorder
        var onTap: () -> Void
        private var startY: CGFloat = 0

        init(reorder: QueueRowReorder, onTap: @escaping () -> Void) {
            self.reorder = reorder
            self.onTap = onTap
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            if gr.state == .ended {
                onTap()
            }
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            let y = gr.location(in: nil).y
            switch gr.state {
            case .began:
                startY = y
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                reorder.update(0, y)
            case .changed:
                reorder.update(y - startY, y)
            case .ended:
                reorder.finish(y - startY)
            case .cancelled, .failed:
                reorder.cancel()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Once long-press reorder has begun, prevent scroll/page pan from stealing the drag.
            if gestureRecognizer.state == .began || gestureRecognizer.state == .changed {
                return false
            }
            return true
        }
    }
}

struct TrackRowView: View {
    let track: TrackItem
    let highlight: Bool
    let accent: Color
    let isDownloaded: Bool
    let downloadProgress: Float?
    let onDownload: () -> Void
    var onDeleteDownload: (() -> Void)? = nil
    var queueReorder: QueueRowReorder? = nil
    let onInfo: () -> Void
    let onTap: () -> Void

    @GestureState private var reorderActive = false

    var body: some View {
        HStack(spacing: 12) {
            playbackArea

            HStack(spacing: 4) {
                CircularDownloadButton(
                    isDownloaded: isDownloaded,
                    progress: downloadProgress,
                    accent: accent,
                    size: 34,
                    action: onDownload
                )
                if let queueReorder {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppColors.textSecondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                        .accessibilityLabel("Kéo để đổi vị trí")
                        .gesture(queueReorder.gesture(active: $reorderActive, holdDuration: 0.15))
                }
                Button(action: onInfo) {
                    VerticalMoreIcon()
                        .font(.system(size: 17))
                        .foregroundColor(AppColors.textSecondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tùy chọn bài hát")
                if let onDel = onDeleteDownload {
                    Button(action: onDel) {
                        Image(systemName: "trash")
                            .font(.system(size: 15))
                            .foregroundColor(.red.opacity(0.85))
                            .frame(width: 30, height: 34)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .onChange(of: reorderActive) { active in
            if !active { queueReorder?.cancel() }
        }
    }

    private var playbackArea: some View {
        playbackGestures(trackLabel)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
            .accessibilityAction(named: Text("Tùy chọn bài hát")) { onInfo() }
    }

    private var trackLabel: some View {
        HStack(spacing: 12) {
            AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                .frame(width: 50, height: 50)

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.system(size: 14.5, weight: highlight ? .bold : .semibold))
                    .foregroundColor(highlight ? accent : .white)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if track.explicit {
                        Text("E")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(AppColors.textSecondary))
                    }
                    Text(track.artist)
                        .font(.system(size: 12.5))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func playbackGestures<Content: View>(_ content: Content) -> some View {
        if let queueReorder {
            content.overlay {
                QueueCardLongPress(reorder: queueReorder, onTap: onTap)
            }
        } else {
            content.gesture(
                LongPressGesture(minimumDuration: 0.5, maximumDistance: 10)
                    .exclusively(before: TapGesture())
                    .onEnded { gesture in
                        switch gesture {
                        case .first: onInfo()
                        case .second: onTap()
                        }
                    }
            )
        }
    }
}

struct CardShelfRow: View {
    let cards: [CardItem]
    var artworkSize: CGFloat = 136
    let onTap: (CardItem) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(cards, id: \.uniqueKey) { c in
                    Button { onTap(c) } label: {
                        VStack(alignment: c.round ? .center : .leading, spacing: 6) {
                            AsyncArtworkView(urlString: c.track?.artworkURL ?? c.thumb, cornerRadius: c.round ? artworkSize / 2 : 12, fallbackURLString: c.track?.youtubeThumbnailURL)
                                .frame(width: artworkSize, height: artworkSize)
                            Text(c.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            let displaySubtitle = SpotifyEngine.localizeCardSubtitle(c.subtitle, kind: c.kind)
                            if !displaySubtitle.isEmpty {
                                Text(displaySubtitle)
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: artworkSize)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

private struct SpotifyPodcastSearchResults: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    @Binding var scope: SpotifySearchScope
    let dismissKeyboard: () -> Void
    @Environment(\.mainTabVisible) private var visible
    @State private var fallback = SpotifyPodcastMatches()
    @State private var completed: Request?
    @State private var localOnly = false
    @State private var failed = false
    @State private var loading = false
    @State private var retry = 0

    private struct Request: Equatable {
        let query: String
        let scope: SpotifySearchScope
        let session: UUID
        let retry: Int
    }

    var body: some View {
        let query = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = (store.searchResults ?? store.suggest.catalog)?.podcasts ?? SpotifyPodcastMatches()
        let waiting = !store.usingLocalSearch && (store.loadingSearch || store.loadingSuggestions)
        let missing = scope == .shows ? primary.shows.isEmpty : primary.episodes.isEmpty
        let ready = store.searchSubmitted || !query.isEmpty
        let needsLookup = visible && !waiting && ready && !query.isEmpty && scope != .all && missing && !store.usingLocalSearch
        let request = needsLookup ? Request(query: query, scope: scope, session: podcasts.sessionID, retry: retry) : nil
        let matches = needsLookup && completed == request ? fallback : primary
        let empty = scope == .shows ? matches.shows.isEmpty : matches.episodes.isEmpty
        return VStack(alignment: .leading, spacing: 4) {
            if scope != .episodes && !matches.shows.isEmpty {
                heading("Chương trình podcast", target: .shows)
                ForEach(matches.shows.prefix(30)) { show in
                    result(title: show.title, subtitle: show.publisher.isEmpty ? "Podcast" : show.publisher,
                           artwork: show.artwork, icon: "chevron.right") {
                        store.openPodcastShow(show)
                    }
                }
            }
            if scope != .shows && !matches.episodes.isEmpty {
                heading("Tập podcast", target: .episodes)
                ForEach(matches.episodes.prefix(40)) { episode in
                    let kind = episode.hasVideo ? "Video" : "Âm thanh"
                    let detail = [kind, episode.show?.title ?? "", episode.releaseDate]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                    result(title: episode.title, subtitle: detail, artwork: episode.artwork ?? episode.show?.artwork,
                           icon: episode.hasVideo ? "play.circle.fill" : "chevron.right") {
                        if episode.hasVideo { store.playPodcast(episode) }
                        else { store.openPodcastEpisode(episode) }
                    }
                }
            }
            if scope != .all {
                if waiting || loading {
                    ProgressView().tint(AppColors.providerAccent(store.platform)).frame(maxWidth: .infinity).padding()
                } else if failed && !empty {
                    Button("Tải thêm") { retry += 1 }
                } else if failed {
                    ErrorBannerView(message: "Không thể tải thêm kết quả podcast.") { retry += 1 }
                } else if empty && (localOnly || store.usingLocalSearch) {
                    Text("Chưa có podcast phù hợp trên thiết bị")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding()
                } else if empty {
                    Text(!ready ? "Nhập thêm ký tự hoặc bấm Tìm để tìm podcast" : "Không tìm thấy podcast phù hợp")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding()
                }
            }
        }
        .padding(.horizontal, 16)
        .task(id: request) {
            completed = nil
            fallback = SpotifyPodcastMatches()
            localOnly = false
            failed = false
            loading = request != nil
            guard let request else { return }
            do {
                let result: SpotifyPodcastMatches
                if request.scope == .shows {
                    let page = try await podcasts.search(request.query, offset: 0)
                    result = SpotifyPodcastMatches(shows: page.items)
                } else {
                    result = SpotifyPodcastMatches(episodes: try await podcasts.searchEpisodes(request.query))
                }
                guard !Task.isCancelled else { return }
                fallback = result
                completed = request
            } catch {
                guard !Task.isCancelled else { return }
                if SpotifyRequestCooldown.deadline(for: error) != nil {
                    fallback = store.localSpotifyResults(request.query).podcasts ?? SpotifyPodcastMatches()
                    completed = request
                    localOnly = true
                } else {
                    failed = true
                }
            }
            loading = false
        }
    }

    private func heading(_ title: String, target: SpotifySearchScope) -> some View {
        HStack {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            if scope == .all {
                Button("Xem tất cả") { scope = target }.font(.subheadline).foregroundStyle(AppColors.providerAccent(store.platform))
            }
        }.padding(.vertical, 8)
    }

    private func result(title: String, subtitle: String, artwork: String?, icon: String,
                        action: @escaping () -> Void) -> some View {
        Button {
            dismissKeyboard()
            action()
        } label: {
            HStack(spacing: 12) {
                AsyncArtworkView(urlString: artwork, cornerRadius: 7, fallbackIcon: "mic").frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: icon).foregroundStyle(.secondary)
            }.padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

import SwiftUI

struct SpotifyPodcastShowScreen: View {
    @ObservedObject var store: PlayerStore
    let show: SpotifyPodcastShow
    @ObservedObject var podcasts: SpotifyPodcastStore

    var body: some View {
        SpotifyPodcastShowContent(store: store, show: show, podcasts: podcasts)
            .id(show.id + ":" + podcasts.sessionID.uuidString)
    }
}

private struct SpotifyPodcastShowContent: View {
    private enum Section: String, CaseIterable, Identifiable {
        case episodes = "Tập", about = "Giới thiệu", similar = "Tương tự"
        var id: Self { self }
    }

    @ObservedObject var store: PlayerStore
    let show: SpotifyPodcastShow
    @ObservedObject var podcasts: SpotifyPodcastStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var searching: Bool
    @State private var details: SpotifyPodcastShow?
    @State private var palette: ArtworkPalette?
    @State private var section: Section = .episodes
    @State private var query = ""
    @State private var episodes: [SpotifyPodcastEpisode] = []
    @State private var focusedEpisodeID: String?
    @State private var nextOffset: Int? = 0
    @State private var loadingEpisodes = false
    @State private var pageRequest = 0
    @State private var retriedOffset: Int?
    @State private var episodeLoadFailed = false
    @State private var ascending = false
    @State private var related: [SpotifyPodcastShow]?
    @State private var relatedFailed = false
    @State private var relatedRetry = 0
    @State private var error: String?

    private var currentShow: SpotifyPodcastShow { details ?? show }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PlaylistIconButton(icon: "chevron.left", title: "Quay lại", action: store.closeCollection)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        showHeader
                        showMetadata
                        showActions
                        sectionBar
                        switch section {
                        case .episodes: episodeList
                        case .about: aboutContent
                        case .similar: relatedContent
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "showFeed")
                .onPreferenceChange(ShowEpisodeFrames.self) { frames in
                    updateFocusedEpisode(frames: frames, viewportHeight: viewport.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(alignment: .top) {
            let base = Color(hex: 0x12171E)
            ZStack(alignment: .top) {
                base
                LinearGradient(colors: [palette?.primary ?? Color(hex: 0x353849), base],
                               startPoint: .top, endPoint: .bottom)
                    .overlay {
                        LinearGradient(colors: [.black.opacity(0.36), .clear], startPoint: .top, endPoint: .bottom)
                    }
                    .frame(height: 380)
            }
            .ignoresSafeArea()
        }
        .tint(AppColors.spotifyGreen)
        .libraryError($error)
        .task(id: currentShow.artwork) {
            let source = PlaylistArtworkSource(url: currentShow.artwork)
            let result = await source.palette()
            if !Task.isCancelled {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.23)) { palette = result }
            }
        }
        .task(id: show.id) {
            if episodes.isEmpty {
                let saved = await podcasts.initialEpisodes(for: show)
                guard !Task.isCancelled else { return }
                episodes = saved
            }
            let metadata = try? await podcasts.showDetails(show)
            guard !Task.isCancelled else { return }
            if let metadata { details = metadata }
            if nextOffset == 0 { await loadEpisodes() }
        }
        .task(id: pageRequest) {
            if pageRequest > 0 { await loadEpisodes() }
        }
        .task(id: episodeLoadFailed) {
            guard episodeLoadFailed, let offset = nextOffset, retriedOffset != offset,
                  await SpotifyRequestCooldown.shared.waitForEpisodeRetry(), nextOffset == offset else { return }
            retriedOffset = offset
            pageRequest += 1
        }
        .onReceive(podcasts.transcriptReconnected) { _ in
            if episodeLoadFailed { pageRequest += 1 }
        }
        .task(id: podcasts.sessionID) {
            if podcasts.followed == nil { await podcasts.refreshFollowing(force: false) }
        }
        .task(id: autoPreviewKey) {
            guard section == .episodes,
                  scenePhase == .active,
                  !store.nowPlayingOpen,
                  !store.hasPodcastPlayer,
                  let targetID = focusedEpisodeID,
                  let episode = filteredEpisodes.first(where: { $0.id == targetID }) else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled,
                  section == .episodes,
                  scenePhase == .active,
                  !store.nowPlayingOpen,
                  !store.hasPodcastPlayer,
                  focusedEpisodeID == targetID else { return }
            if podcasts.previewID == episode.id { return }
            if podcasts.previewID != nil {
                podcasts.stopPreview()
            }
            podcasts.startSilentPreview(episode, allowVideo: true)
        }
        .onChange(of: section) { next in
            if next != .episodes { podcasts.stopPreview() }
        }
        .onDisappear {
            podcasts.stopPreview()
        }
    }

    private var autoPreviewKey: String {
        "\(section.rawValue)|\(focusedEpisodeID ?? "")|\(scenePhase == .active)|\(store.nowPlayingOpen)|\(store.hasPodcastPlayer)"
    }

    private func updateFocusedEpisode(frames: [String: CGRect], viewportHeight: CGFloat) {
        guard section == .episodes, viewportHeight > 0 else { return }
        let targetY = viewportHeight * 0.36
        var bestID: String?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for (id, rect) in frames {
            guard rect.maxY > 40 && rect.minY < viewportHeight - 40 else { continue }
            let dist = abs(rect.midY - targetY)
            if dist < bestScore {
                bestScore = dist
                bestID = id
            }
        }
        if bestID != focusedEpisodeID {
            focusedEpisodeID = bestID
        }
    }

    private var searchBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("Tìm tập trong chương trình", text: $query)
                .focused($searching)
                .submitLabel(.search)
                .onSubmit { searching = false }
                .onChange(of: query) { _ in section = .episodes }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Xóa từ khóa")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 46)
        .playerGlass(cornerRadius: 15)
    }

    private var showHeader: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 15))
        return layout {
            AsyncArtworkView(urlString: currentShow.artwork, cornerRadius: 14, fallbackIcon: "mic")
                .frame(width: 118, height: 118)
            VStack(alignment: .leading, spacing: 5) {
                Text(currentShow.title)
                    .font(.system(.title, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                if !currentShow.publisher.isEmpty {
                    Text(currentShow.publisher).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var showMetadata: some View {
        if currentShow.rating != nil || currentShow.category != nil {
            HStack(spacing: 10) {
                if let rating = currentShow.rating {
                    let value = rating.formatted(.number.precision(.fractionLength(1)))
                    Label(currentShow.ratingCount.map { "\(value) (\($0))" } ?? value, systemImage: "star")
                }
                if let category = currentShow.category { Text(category) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    private var showActions: some View {
        HStack(spacing: 10) {
            let followed = podcasts.isFollowing(show)
            Button {
                if podcasts.signedIn {
                    Task {
                        do { try await podcasts.setFollowing([currentShow], following: !followed) }
                        catch is CancellationError { return }
                        catch { self.error = SpotifyPodcastFollowRequest.errorMessage(for: error) }
                    }
                } else {
                    store.openLogin(.SPOTIFY)
                }
            } label: {
                Label(followed ? "Đang theo dõi" : "Theo dõi", systemImage: followed ? "checkmark" : "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 13)
                    .frame(minHeight: 44)
                    .foregroundStyle(followed ? AppColors.spotifyGreen : .black)
                    .background(followed ? AppColors.spotifyGreen.opacity(0.14) : AppColors.spotifyGreen, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(podcasts.saving)

            Spacer(minLength: 0)
            AppOptionsButton {
                VerticalMoreIcon()
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .playerGlass(cornerRadius: 15, interactive: true)
            } content: { close in
                Text(currentShow.title).font(.headline).accessibilityAddTraits(.isHeader)
                SpotifyShareButton(url: currentShow.url, title: currentShow.title) {
                    PlaylistActionLabel(title: "Chia sẻ chương trình", icon: "square.and.arrow.up", animated: true)
                }
                .buttonStyle(.plain)
                PlaylistActionRow(title: "Xem tất cả các tập", icon: "list.bullet") {
                    section = .episodes
                    query = ""
                    close()
                }
                if let latest = episodes.first {
                    PlaylistActionRow(title: "Xem tập mới nhất", icon: "play.rectangle") {
                        close()
                        store.openPodcastEpisode(latest)
                    }
                }
            }
            .accessibilityLabel("Tùy chọn chương trình")
        }
    }

    private var sectionBar: some View {
        HStack(spacing: 18) {
            ForEach(Section.allCases) { item in
                Button { section = item } label: {
                    VStack(spacing: 8) {
                        Text(item.rawValue)
                            .font(.subheadline.weight(section == item ? .bold : .medium))
                            .foregroundStyle(section == item ? Color.primary : Color.secondary)
                            .frame(minHeight: 38)
                        Capsule()
                            .fill(section == item ? AppColors.spotifyGreen : .clear)
                            .frame(height: 3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private var filteredEpisodes: [SpotifyPodcastEpisode] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = episodes.filter {
            term.isEmpty || $0.title.localizedStandardContains(term) || $0.description.localizedStandardContains(term)
        }
        return ascending ? Array(matches.reversed()) : matches
    }

    @ViewBuilder
    private var episodeList: some View {
        searchBar
        AppOptionsButton {
            Label(ascending ? "Cũ nhất · Tất cả các tập" : "Mới nhất · Tất cả các tập", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
        } content: { close in
            Text("Sắp xếp tập").font(.headline).accessibilityAddTraits(.isHeader)
            PlaylistActionRow(title: "Mới nhất", icon: ascending ? "arrow.down" : "checkmark") {
                ascending = false
                close()
            }
            PlaylistActionRow(title: nextOffset == nil ? "Cũ nhất" : "Cũ nhất trong các tập đã tải",
                              icon: ascending ? "checkmark" : "arrow.up") {
                ascending = true
                close()
            }
        }
        if !loadingEpisodes && !episodeLoadFailed && filteredEpisodes.isEmpty && nextOffset == nil {
            Text(episodes.isEmpty ? "Chương trình chưa có tập nào." : "Không tìm thấy trong các tập đã tải.")
                .foregroundStyle(.secondary)
        }
        LazyVStack(spacing: 12) {
            ForEach(filteredEpisodes) { episode in
                episodeCard(episode, inList: true)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(
                            key: ShowEpisodeFrames.self,
                            value: [episode.id: proxy.frame(in: .named("showFeed"))]
                        )
                    })
                    .task {
                        guard !ascending, query.isEmpty, !episodeLoadFailed,
                              nextOffset != nil, !loadingEpisodes, episodes.count >= 5,
                              episode.id == episodes.dropLast(3).last?.id else { return }
                        pageRequest += 1
                    }
            }
        }
        if loadingEpisodes {
            ProgressView().frame(maxWidth: .infinity).padding(10)
        } else if episodeLoadFailed && episodes.isEmpty {
            ErrorBannerView(message: "Không thể tải tập podcast từ Spotify.") { pageRequest += 1 }
        } else if nextOffset != nil {
            Button("Tải thêm tập") { pageRequest += 1 }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
        }
    }

    private func episodeCard(_ episode: SpotifyPodcastEpisode, inList: Bool = false) -> some View {
        SpotifyPodcastEpisodeCard(store: store, podcasts: podcasts, episode: episode, onPreview: {
            store.playPodcast(episode)
        }, onDetails: { store.openPodcastEpisode(episode) }, inShow: inList)
    }

    private var aboutContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !currentShow.description.isEmpty {
                Text(currentShow.description).textSelection(.enabled)
            } else {
                Text("Spotify chưa cung cấp mô tả cho chương trình này.").foregroundStyle(.secondary)
            }
            showMetadata
            if let latest = episodes.first {
                Text("Bắt đầu nghe")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Tập mới nhất").font(.subheadline).foregroundStyle(.secondary)
                episodeCard(latest)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var relatedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if relatedFailed {
                ErrorBannerView(message: "Không thể tìm thêm chương trình.") { relatedRetry += 1 }
            } else if let related {
                if related.isEmpty {
                    Text("Chưa tìm thấy chương trình tương tự.").foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 15) {
                        ForEach(related) { item in
                            Button { store.openPodcastShow(item) } label: {
                                SpotifyPodcastShowTile(show: item, checked: podcasts.isFollowing(item))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task(id: relatedRetry) {
            guard related == nil else { return }
            relatedFailed = false
            do {
                let query = currentShow.publisher.isEmpty ? currentShow.title : currentShow.publisher
                let page = try await podcasts.search(query, offset: 0)
                guard !Task.isCancelled else { return }
                var ids = Set([show.id])
                related = page.items.filter { ids.insert($0.id).inserted }
            } catch {
                if !Task.isCancelled { relatedFailed = true }
            }
        }
    }

    private func loadEpisodes() async {
        guard let offset = nextOffset, !loadingEpisodes else { return }
        loadingEpisodes = true
        episodeLoadFailed = false
        defer { loadingEpisodes = false }
        do {
            let page = try await podcasts.episodes(for: currentShow, offset: offset)
            guard !Task.isCancelled else { return }
            episodeLoadFailed = page.nextOffset == offset
            if offset == 0, !episodeLoadFailed, !page.items.isEmpty { episodes = [] }
            var seen = Set(episodes.map(\.id))
            episodes.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            nextOffset = page.nextOffset
            if !episodeLoadFailed { await podcasts.refreshSavedEpisodes(page.items) }
        } catch {
            if !Task.isCancelled { episodeLoadFailed = true }
        }
    }
}

private struct ShowEpisodeFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

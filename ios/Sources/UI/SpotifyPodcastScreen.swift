import SwiftUI

struct SpotifyPodcastScreen: View {
    private struct RefreshRequest: Equatable {
        let active: Bool
        let session: UUID
        let following: Bool
    }

    private struct PreviewFocus: Equatable {
        let id: String
        let position: Int
    }

    private struct ScrollRestoreRequest: Equatable {
        let source: SpotifyPodcastStore.ScrollLocation
        let session: UUID
        let active: Bool
        let ready: Bool
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    var inLibrary = false
    var libraryGrid = false
    @Environment(\.mainTabVisible) private var mainTabVisible
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingShows = false
    @State private var pickedShow: SpotifyPodcastShow?
    @State private var previewFocus: PreviewFocus?
    @State private var restoredScroll: ScrollRestoreRequest?
    @State private var browsing = false
    @State private var snapshot = PodcastFeedSnapshot()

    private var displayedFeed: SpotifyPodcastFeed? {
        snapshot.displayed(podcasts.feed, session: podcasts.sessionID)
    }

    private var following: Bool { inLibrary || store.selectedSpotifyFilter == "Đang theo dõi" }
    private var feedVisible: Bool {
        mainTabVisible && store.platform == .SPOTIFY && scenePhase == .active &&
            !store.nowPlayingOpen && !pickingShows &&
            PodcastFeedFocus.allowsPreview(hasPlayer: store.hasPodcastPlayer, minimized: store.podcastMinimized) &&
            store.podcastShorts == nil && store.podcastShow == nil && store.podcastEpisode == nil
    }
    private var automaticFocus: PreviewFocus? { feedVisible && !inLibrary ? previewFocus : nil }

    var body: some View {
        let request = RefreshRequest(active: mainTabVisible && scenePhase == .active,
                                     session: podcasts.sessionID, following: following)
        let source: SpotifyPodcastStore.ScrollLocation = inLibrary ? .library : (following ? .following : .discovery)
        let restore = ScrollRestoreRequest(source: source, session: request.session, active: request.active,
                                           ready: following ? !podcasts.latest.isEmpty : displayedFeed?.episodes.isEmpty == false)
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if following { followingContent } else { discoveryContent }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(alignment: .top) {
                        GeometryReader { content in
                            Color.clear.preference(key: PodcastCardFrames.self,
                                                   value: [PodcastCardFrames.top: content.frame(in: .named("podcastFeed"))])
                        }
                        .frame(height: 0)
                    }
                    .frame(maxWidth: 700)
                    .frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "podcastFeed")
                .onPreferenceChange(PodcastCardFrames.self) { frames in
                    updateViewport(frames, height: viewport.size.height, restore: restore)
                }
                .simultaneousGesture(DragGesture(minimumDistance: 8).onChanged { _ in
                    if !browsing { browsing = true }
                })
                .refreshable { await refresh() }
                .task(id: restore) {
                    restoredScroll = nil
                    guard restore.active, restore.ready else { return }
                    if !following, !snapshot.isPinned(to: restore.session) {
                        snapshot.capture(podcasts.feed, session: restore.session)
                    }
                    if let anchor = podcasts.scrollEpisodes[source] {
                        let episodes = following ? podcasts.latest : displayedFeed?.episodes ?? []
                        if episodes.contains(where: { $0.id == anchor }) {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            proxy.scrollTo(anchor, anchor: .top)
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                    if !Task.isCancelled { restoredScroll = restore }
                }
            }
            .id(source)
        }
        .onChange(of: feedVisible) { visible in
            if !visible { podcasts.stopPreview() }
        }
        .task(id: automaticFocus) {
            podcasts.prepareFocusedSpeech(nil)
            let episodes = following ? podcasts.latest : displayedFeed?.episodes ?? []
            guard let focus = automaticFocus,
                  let episode = episodes.first(where: { $0.id == focus.id }),
                  podcasts.previewID != episode.id else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard automaticFocus == focus, podcasts.previewID == nil else { return }
            let playbackDeadline = ContinuousClock.now.advanced(by: .milliseconds(650))
            guard await podcasts.resolveFeedPreview(episode), !Task.isCancelled,
                  automaticFocus == focus, podcasts.previewID == nil else { return }
            podcasts.prepareFocusedSpeech(episode)
            defer { if podcasts.previewID == nil && automaticFocus == focus { podcasts.prepareFocusedSpeech(nil) } }
            do { try await Task.sleep(until: playbackDeadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, automaticFocus == focus, podcasts.previewID == nil else { return }
            // Use video-only silent preview (no audio track) so active music/podcast playback is never interrupted.
            if store.hasPodcastPlayer || store.isPlaying {
                podcasts.startSilentPreview(episode, allowVideo: true)
                return
            }
            podcasts.startPreview(episode, muted: episode.needsEmbeddedPreview,
                                  videoCard: episode.hasVideo)
        }
        .onDisappear { podcasts.stopPreview() }
        .onChange(of: following) { _ in
            snapshot = PodcastFeedSnapshot()
            podcasts.stopPreview()
        }
        .onChange(of: mainTabVisible) { visible in
            if !visible { snapshot = PodcastFeedSnapshot() }
        }
        .onChange(of: podcasts.feed) { _ in receiveRecommendations() }
        .onChange(of: podcasts.previewID) { id in
            if id == nil { receiveRecommendations() }
        }
        .onChange(of: browsing) { active in
            if !active { receiveRecommendations() }
        }
        .task(id: request) {
            guard request.active else { return }
            browsing = podcasts.scrollEpisodes[source] != nil
            if request.following {
                await podcasts.refreshFollowing()
            } else {
                await podcasts.refreshFeed()
                guard !Task.isCancelled, request.session == podcasts.sessionID else { return }
                receiveRecommendations()
            }
        }
        .fullScreenCover(isPresented: $pickingShows, onDismiss: {
            if let show = pickedShow {
                pickedShow = nil
                store.openPodcastShow(show)
            }
        }) {
            SpotifyPodcastPicker(podcasts: podcasts, onOpen: { pickedShow = $0 })
        }
        .onChange(of: podcasts.sessionID) { _ in
            pickedShow = nil
            pickingShows = false
        }
        .tint(AppColors.spotifyGreen)
    }

    private func receiveRecommendations() {
        guard mainTabVisible, scenePhase == .active, !following, !pickingShows else { return }
        snapshot.receive(podcasts.feed, session: podcasts.sessionID,
                         browsing: browsing || podcasts.scrollEpisodes[.discovery] != nil,
                         previewing: podcasts.previewID != nil || podcasts.manualPreviewID != nil)
    }

    private func updateViewport(_ frames: [String: CGRect], height: CGFloat, restore: ScrollRestoreRequest) {
        let episodeFrames = frames.filter { $0.key != PodcastCardFrames.top }
        let candidate = PodcastFeedFocus.episode(in: episodeFrames, viewportHeight: height,
                                                 manualID: podcasts.manualPreviewID)
        if feedVisible, let active = podcasts.previewID, active != candidate {
            podcasts.stopPreview()
        }
        if let id = candidate, let frame = episodeFrames[id] {
            let focus = PreviewFocus(id: id, position: Int((frame.midY / 4).rounded()))
            if previewFocus != focus { previewFocus = focus }
        } else {
            previewFocus = nil
        }
        guard restoredScroll == restore, let contentTop = frames[PodcastCardFrames.top]?.minY else { return }
        if contentTop >= -8 {
            if browsing { browsing = false }
            podcasts.scrollEpisodes[restore.source] = nil
        } else if let anchor = PodcastFeedFocus.scrollAnchor(in: episodeFrames, viewportHeight: height) {
            podcasts.scrollEpisodes[restore.source] = anchor
        }
    }

    @ViewBuilder
    private var discoveryContent: some View {
        if let feed = displayedFeed {
            VStack(alignment: .leading, spacing: 4) {
                Text("Podcast").font(.system(.largeTitle, design: .rounded, weight: .heavy))
                    .accessibilityAddTraits(.isHeader)
                addPodcastRow
            }
            if !feed.recentEpisodes.isEmpty {
                sectionTitle("Tập mới")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(feed.recentEpisodes) { episode in
                            Button {
                                if episode.hasVideo { store.playPodcast(episode) }
                                else { store.openPodcastEpisode(episode) }
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    AsyncArtworkView(urlString: episode.artwork, cornerRadius: 13, fallbackIcon: "mic")
                                        .frame(width: 132, height: 132)
                                    Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                }
                                .frame(width: 132, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            ForEach(feed.discoveryRows) { row in
                switch row {
                case .header(let section):
                    sectionTitle(SpotifyEngine.localizeHomeTitle(section.title))
                case .episode(let episode):
                    feedCard(episode)
                case .shorts:
                    PodcastShortShelf(store: store, videos: feed.recommendedShorts)
                }
            }
            if !feed.shows.isEmpty {
                sectionTitle("Khám phá chương trình")
                PodcastShowShelf(shows: feed.shows, followedIDs: Set((podcasts.followed ?? []).map(\.id)),
                                 open: store.openPodcastShow)
            }
        } else if podcasts.feedFailed {
            failure("Không thể tải nội dung podcast từ Spotify.")
            addPodcastRow
        } else {
            ProgressView("Đang tải podcast…").frame(maxWidth: .infinity).padding(24)
        }
    }

    @ViewBuilder
    private var followingContent: some View {
        if inLibrary { sectionTitle("Podcast") }
        if !podcasts.signedIn || podcasts.followed?.isEmpty == true {
            sectionTitle("Các tập mới nhất")
            emptyFollowingCard
        } else if inLibrary {
            addPodcastRow
        }
        if podcasts.signedIn {
            if podcasts.followingFailed, podcasts.followed?.isEmpty != false, podcasts.latest.isEmpty { failure("Chưa tải được đầy đủ podcast đang theo dõi.") }
            if podcasts.loadingFollowing && podcasts.followed == nil {
                ProgressView().frame(maxWidth: .infinity).padding(22)
            }
            if let followed = podcasts.followed, !followed.isEmpty {
                sectionTitle("Podcast của bạn")
                if inLibrary {
                    LibraryPodcastShows(shows: followed, grid: libraryGrid, open: store.openPodcastShow)
                } else {
                    PodcastShowShelf(shows: followed, followedIDs: Set(followed.map(\.id)), open: store.openPodcastShow)
                }
                if !podcasts.latest.isEmpty {
                    sectionTitle("Các tập mới nhất")
                    if inLibrary {
                        LibraryCards(grid: libraryGrid) {
                            ForEach(podcasts.latest) { episode in feedCard(episode) }
                        }
                    } else {
                        ForEach(podcasts.latest) { episode in feedCard(episode) }
                    }
                }
            }
        }
    }

    private var emptyFollowingCard: some View {
        let covers = Array((podcasts.feed?.shows ?? []).lazy
            .filter { ArtworkURL.remote($0.artwork) != nil }.prefix(3))
        return VStack(spacing: 12) {
            if covers.isEmpty {
                Image(systemName: "waveform.circle")
                    .font(.system(size: 46, weight: .light))
                    .foregroundStyle(AppColors.spotifyGreen)
                    .frame(height: 82)
                    .accessibilityHidden(true)
            } else {
                VStack(spacing: 7) {
                    HStack(alignment: .bottom, spacing: 10) {
                        ForEach(Array(covers.enumerated()), id: \.offset) { index, show in
                            let size: CGFloat = index == covers.count / 2 ? 82 : 68
                            Button { store.openPodcastShow(show) } label: {
                                AsyncArtworkView(urlString: show.artwork, cornerRadius: 12, fallbackIcon: "mic")
                                    .frame(width: size, height: size)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Xem \(show.title)")
                        }
                    }
                }
            }

            Text("Bạn chưa theo dõi podcast nào")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Theo dõi chương trình bạn yêu thích để xem các tập mới tại đây.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button { pickingShows = true } label: {
                Label("Duyệt xem podcast", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 15)
                    .frame(minHeight: 44)
                    .foregroundStyle(.black)
                    .background(AppColors.spotifyGreen, in: RoundedRectangle(cornerRadius: 13))
            }
            .buttonStyle(.plain)
        }
        .multilineTextAlignment(.center)
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(Color(hex: 0x20252C), in: RoundedRectangle(cornerRadius: 22))
        .task(id: podcasts.sessionID) { await podcasts.refreshFeed(force: false) }
    }

    private func feedCard(_ episode: SpotifyPodcastEpisode) -> some View {
        Group {
            if inLibrary {
                HStack(spacing: 0) {
                    LibraryPodcastCard(grid: libraryGrid, title: episode.title,
                                       subtitle: episode.show?.title ?? "Podcast",
                                       artwork: episode.artwork ?? episode.show?.artwork, showsChevron: false) {
                        if episode.hasVideo { store.playPodcast(episode) }
                        else { store.openPodcastEpisode(episode) }
                    }
                    if !libraryGrid { episodeOptions(episode) }
                }
                .overlay(alignment: .topTrailing) {
                    if libraryGrid {
                        episodeOptions(episode)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                }
            } else if episode.hasVideo {
                SpotifyPodcastVideoCard(store: store, podcasts: podcasts, episode: episode)
            } else {
                SpotifyPodcastEpisodeCard(store: store, podcasts: podcasts, episode: episode,
                                          onPreview: { store.playPodcast(episode) },
                                          onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                                          onDetails: { store.openPodcastEpisode(episode) })
            }
        }
        .id(episode.id)
        .background {
            GeometryReader { card in
                Color.clear.preference(key: PodcastCardFrames.self,
                                       value: [episode.id: card.frame(in: .named("podcastFeed"))])
            }
        }
    }

    private func episodeOptions(_ episode: SpotifyPodcastEpisode) -> some View {
        SpotifyEpisodeOptions(store: store, episode: episode,
                              onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                              onDetails: { store.openPodcastEpisode(episode) })
    }

    private func sectionTitle(_ value: String) -> some View {
        Text(value)
            .font(.system(.title2, design: .rounded, weight: .bold))
            .accessibilityAddTraits(.isHeader)
    }

    private func failure(_ message: String) -> some View {
        ErrorBannerView(message: message) { Task { await refresh() } }
    }

    private var addPodcastRow: some View {
        LibraryAddRow(title: "Thêm podcast") {
            if store.isLibrarySignedIn(on: .SPOTIFY) {
                pickingShows = true
            } else {
                store.openLogin(.SPOTIFY)
            }
        }
    }

    private func refresh(force: Bool = true) async {
        if force { podcasts.resetPreviewAvailability() }
        if following {
            await podcasts.refreshFollowing(force: force)
        } else {
            let session = podcasts.sessionID
            await podcasts.refreshFeed(force: force)
            if force, session == podcasts.sessionID, !following {
                snapshot.capture(podcasts.feed, session: session)
            }
        }
    }
}
private struct PodcastCardFrames: PreferenceKey {
    static let top = "podcast-feed-top"
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct LibraryAddRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "plus")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 56, height: 56)
                    .playerGlass(cornerRadius: 8, interactive: true)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

}

struct LibraryPodcastShows: View {
    let shows: [SpotifyPodcastShow]
    let grid: Bool
    let open: (SpotifyPodcastShow) -> Void

    var body: some View {
        LibraryCards(grid: grid) {
            ForEach(shows) { show in
                LibraryPodcastCard(grid: grid, title: show.title, subtitle: show.librarySubtitle,
                                   artwork: show.artwork) { open(show) }
            }
        }
    }
}

private struct LibraryPodcastCard: View {
    let grid: Bool
    let title: String
    let subtitle: String
    let artwork: String?
    var showsChevron = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LibraryItemLabel(grid: grid, title: title, subtitle: subtitle, showsChevron: showsChevron) { size in
                AsyncArtworkView(urlString: artwork, cornerRadius: 10, fallbackIcon: "mic")
                    .frame(width: size, height: size)
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PodcastShowShelf: View {
    let shows: [SpotifyPodcastShow]
    let followedIDs: Set<String>
    let open: (SpotifyPodcastShow) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(shows) { show in
                    Button { open(show) } label: {
                        SpotifyPodcastShowTile(show: show, checked: followedIDs.contains(show.id))
                            .frame(width: 128, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct SpotifyPodcastShowTile: View {
    let show: SpotifyPodcastShow
    let checked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    AsyncArtworkView(urlString: show.artwork, cornerRadius: 13, fallbackIcon: "mic")
                }
                .overlay(alignment: .topTrailing) {
                    if checked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(AppColors.spotifyGreen)
                            .padding(6)
                            .background(.black.opacity(0.75), in: Circle())
                            .padding(5)
                            .accessibilityHidden(true)
                    }
                }
            Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            if !show.publisher.isEmpty {
                Text(show.publisher).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct SpotifyPodcastEpisodeCard: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    let onPreview: () -> Void
    var onShow: (() -> Void)?
    var onDetails: (() -> Void)?
    var inShow = false
    @State private var palette: ArtworkPalette?
    private var saved: Bool { podcasts.isSaved(episode, in: store.spotifyPersonalLibrary) }

    private func openCard() {
        if episode.hasVideo { store.playPodcast(episode) }
        else { (onDetails ?? onPreview)() }
    }

    private var metadata: String {
        let totalMinutes = episode.durationMs / 60_000
        let duration = totalMinutes >= 60 ? "\(totalMinutes / 60) giờ \(totalMinutes % 60) phút"
            : "\(max(1, totalMinutes)) phút"
        return [episode.show?.title, episode.releaseDate.isEmpty ? nil : episode.releaseDate,
                episode.durationMs > 0 ? duration : nil].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                Button(action: openCard) { episodeLabel }
                    .buttonStyle(.plain)
                if !inShow {
                    SpotifyEpisodeOptions(store: store, episode: episode, onShow: onShow, onDetails: onDetails)
                }
            }
            if podcasts.previewID == episode.id && (podcasts.previewPlaying || !podcasts.previewSpeechCues.isEmpty) {
                Button(action: openCard) {
                    PodcastSpokenPreview(podcasts: podcasts, fallbackDescription: episode.description)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if !episode.description.isEmpty {
                Button(action: openCard) {
                    Text(episode.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 5) {
                PodcastPreviewControl(podcasts: podcasts, episode: episode) {
                    store.pauseForPodcastPreview()
                }
                Spacer(minLength: 0)
                if inShow {
                    SpotifyEpisodeOptions(store: store, episode: episode, onShow: onShow, onDetails: onDetails)
                }
                CircularDownloadButton(
                    isDownloaded: store.isPodcastDownloaded(episode.id),
                    progress: store.podcastDownloadProgress[episode.id],
                    accent: AppColors.spotifyGreen,
                    size: 36
                ) {
                    store.downloadPodcast(episode)
                }
                .accessibilityLabel(store.isPodcastDownloaded(episode.id) ? "Đã tải xuống" : "Tải tập podcast")
                Button { store.playlistEditorTarget = .episode(episode) } label: {
                    Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(saved ? AppColors.spotifyGreen : Color.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Lưu tập vào danh sách phát")
                Button(action: onPreview) {
                    Image(systemName: "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(AppColors.spotifyGreen, in: RoundedRectangle(cornerRadius: 15))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Phát tập")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Color.clear.playerGlass(cornerRadius: 19, tint: palette?.primary.opacity(0.55),
                                    solid: palette?.secondary ?? Color(hex: 0x202832))
        }
        .task(id: episode.artwork) {
            let candidates = ArtworkURL.candidates(primary: episode.artwork, fallback: nil)
            let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 128)
            guard !Task.isCancelled, let image else { return }
            let extracted = await Task.detached(priority: .utility) {
                ArtworkPalette.extract(from: image)
            }.value
            guard !Task.isCancelled else { return }
            palette = extracted
        }
    }

    private var episodeLabel: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncArtworkView(urlString: episode.artwork, cornerRadius: 13, fallbackIcon: "mic")
                .frame(width: 78, height: 78)
            VStack(alignment: .leading, spacing: 5) {
                Text(episode.explicit ? "E · \(episode.title)" : episode.title)
                    .font(.headline).lineLimit(3)
                if !metadata.isEmpty {
                    Text(metadata).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

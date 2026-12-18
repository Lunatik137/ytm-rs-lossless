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

    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    var inLibrary = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingShows = false
    @State private var pickedShow: SpotifyPodcastShow?
    @State private var previewFocus: PreviewFocus?

    private var following: Bool { inLibrary || store.selectedSpotifyFilter == "Đang theo dõi" }
    private var feedVisible: Bool {
        store.tab == (inLibrary ? .LIBRARY : .HOME) && store.platform == .SPOTIFY && scenePhase == .active &&
            !store.nowPlayingOpen && !pickingShows && store.podcastPlaybackEpisode == nil &&
            store.podcastVideo == nil && store.podcastShorts == nil && store.podcastShow == nil && store.podcastEpisode == nil
    }
    private var automaticFocus: PreviewFocus? { feedVisible ? previewFocus : nil }

    var body: some View {
        let request = RefreshRequest(active: store.tab == (inLibrary ? .LIBRARY : .HOME) && scenePhase == .active,
                                     session: podcasts.sessionID, following: following)
        return GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if following { followingContent } else { discoveryContent }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .coordinateSpace(name: "podcastFeed")
            .onPreferenceChange(PodcastCardFrames.self) { frames in
                if let id = PodcastFeedFocus.episode(in: frames, viewportHeight: viewport.size.height),
                   let frame = frames[id] {
                    let focus = PreviewFocus(id: id, position: Int((frame.midY / 4).rounded()))
                    if previewFocus != focus { previewFocus = focus }
                } else {
                    previewFocus = nil
                }
            }
            .refreshable { await refresh() }
        }
        .onChange(of: automaticFocus?.id) { candidate in
            if podcasts.previewID != candidate { podcasts.stopPreview() }
        }
        .task(id: automaticFocus) {
            let episodes = following ? podcasts.latest : podcasts.feed?.episodes ?? []
            guard let focus = automaticFocus,
                  let episode = episodes.first(where: { $0.id == focus.id && $0.previewURL != nil }),
                  podcasts.previewID != episode.id, podcasts.previewFailedID != episode.id else { return }
            try? await Task.sleep(nanoseconds: 1_250_000_000)
            guard !Task.isCancelled, automaticFocus == focus, podcasts.previewID == nil else { return }
            podcasts.startPreview(episode)
        }
        .onDisappear { podcasts.stopPreview() }
        .onChange(of: following) { _ in podcasts.stopPreview() }
        .task(id: request) {
            if request.active {
                if request.following ? podcasts.followed == nil : podcasts.feed == nil { await refresh() }
            }
        }
        .fullScreenCover(isPresented: $pickingShows, onDismiss: {
            if let show = pickedShow {
                pickedShow = nil
                store.openPodcastShow(show)
            }
        }) {
            SpotifyPodcastPicker(podcasts: podcasts) { pickedShow = $0 }
        }
        .onChange(of: podcasts.sessionID) { _ in
            pickedShow = nil
            pickingShows = false
        }
        .tint(AppColors.spotifyGreen)
    }

    @ViewBuilder
    private var discoveryContent: some View {
        if let feed = podcasts.feed {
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
                            Button { store.openPodcastEpisode(episode) } label: {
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
                    sectionTitle(section.title)
                case .episode(let episode):
                    feedCard(episode)
                case .shorts:
                    shortsShelf(feed.videos)
                }
            }
            if !feed.shows.isEmpty {
                sectionTitle("Khám phá chương trình")
                showShelf(feed.shows)
            }
        } else if podcasts.feedFailed {
            failure("Không thể tải nội dung podcast từ Spotify.")
            addPodcastRow
        } else {
            ProgressView("Đang tải podcast…").frame(maxWidth: .infinity).padding(24)
        }
    }

    private func shortsShelf(_ videos: [SpotifyPodcastEpisode]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Shorts")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(videos) { episode in
                        Button { store.openPodcastShorts(videos, startingAt: episode.id) } label: {
                            PodcastShortTile(episode: episode)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var followingContent: some View {
        if inLibrary { sectionTitle("Podcast") }
        addPodcastRow
        if podcasts.signedIn {
            if podcasts.followingFailed { failure("Chưa tải được đầy đủ podcast đang theo dõi.") }
            if podcasts.loadingFollowing && podcasts.followed == nil {
                ProgressView().frame(maxWidth: .infinity).padding(22)
            }
            if let followed = podcasts.followed, !followed.isEmpty {
                sectionTitle("Podcast của bạn")
                showShelf(followed)
                if !podcasts.latest.isEmpty {
                    sectionTitle("Các tập mới nhất")
                    ForEach(podcasts.latest) { episode in feedCard(episode) }
                }
            } else if podcasts.followed?.isEmpty == true {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "mic.circle")
                        .font(.largeTitle.weight(.light))
                        .foregroundStyle(AppColors.spotifyGreen)
                        .accessibilityHidden(true)
                    sectionTitle("Bạn chưa theo dõi podcast nào")
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .playerGlass(cornerRadius: 20)
            }
        }
    }

    private func feedCard(_ episode: SpotifyPodcastEpisode) -> some View {
        Group {
            if episode.hasVideo {
                SpotifyPodcastVideoCard(store: store, podcasts: podcasts, episode: episode,
                                        onPlay: { store.playPodcast(episode) })
            } else {
                SpotifyPodcastEpisodeCard(store: store, podcasts: podcasts, episode: episode,
                                          onPreview: { store.playPodcast(episode) },
                                          onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                                          onDetails: { store.openPodcastEpisode(episode) })
            }
        }
        .background {
            GeometryReader { card in
                Color.clear.preference(key: PodcastCardFrames.self,
                                       value: [episode.id: card.frame(in: .named("podcastFeed"))])
            }
        }
    }

    private func showShelf(_ shows: [SpotifyPodcastShow]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(shows) { show in
                    Button { store.openPodcastShow(show) } label: {
                        SpotifyPodcastShowTile(show: show, checked: podcasts.isFollowing(show))
                            .frame(width: 128, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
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
        AddPodcastRow { pickingShows = true }
    }

    private func refresh() async {
        if following {
            await podcasts.refreshFollowing()
            await podcasts.refreshSavedEpisodes(podcasts.latest)
        } else {
            await podcasts.refreshFeed()
            await podcasts.refreshSavedEpisodes(podcasts.feed?.episodes ?? [])
        }
    }
}
private struct PodcastCardFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct AddPodcastRow: View {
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
                Text("Thêm podcast")
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
    let store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    let onPreview: () -> Void
    var onShow: (() -> Void)?
    var onDetails: (() -> Void)?
    var inShow = false
    @State private var palette: ArtworkPalette?
    private var saved: Bool { podcasts.savedEpisodeIDs.contains(episode.id) || store.spotifyPersonalLibrary.playlists.contains { $0.contains(episode) } }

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
                Button(action: onDetails ?? onPreview) { episodeLabel }
                    .buttonStyle(.plain)
                if !inShow {
                    SpotifyEpisodeOptions(store: store, episode: episode, onShow: onShow, onDetails: onDetails)
                }
            }
            if podcasts.previewID == episode.id && podcasts.previewPlaying && !podcasts.previewMuted {
                MiniPlayerTitle(title: podcasts.previewCaption.isEmpty ? episode.title : podcasts.previewCaption,
                                manualDrag: nil, active: true)
                    .frame(height: 36)
                    .padding(.horizontal, 8)
                    .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 8))
            } else if !episode.description.isEmpty {
                Text(episode.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    .frame(minHeight: 36, alignment: .topLeading)
            }
            HStack(spacing: 5) {
                PodcastPreviewControl(podcasts: podcasts, episode: episode) {
                    if store.isPlaying { store.togglePlayPause() }
                }
                Spacer(minLength: 0)
                if inShow {
                    SpotifyEpisodeOptions(store: store, episode: episode, onShow: onShow, onDetails: onDetails)
                }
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
        .padding(inShow ? 8 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if !inShow {
                Color.clear.playerGlass(cornerRadius: 19, tint: palette?.primary.opacity(0.55),
                                        solid: palette?.secondary ?? Color(hex: 0x202832))
            }
        }
        .task(id: episode.artwork) {
            guard !inShow else { return }
            let candidates = ArtworkURL.candidates(primary: episode.artwork, fallback: nil)
            let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 128)
            guard !Task.isCancelled else { return }
            palette = image.flatMap { ArtworkPalette.extract(from: $0) }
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

import SwiftUI
import AVKit
import WebKit

struct SpotifyPodcastScreen: View {
    private struct RefreshRequest: Equatable {
        let active: Bool
        let session: UUID
        let following: Bool
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    var inLibrary = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingShows = false
    @State private var episodeToPlay: SpotifyPodcastEpisode?
    @State private var previewEpisode: SpotifyPodcastEpisode?
    @State private var pickedShow: SpotifyPodcastShow?
    @State private var error: String?

    private var following: Bool { inLibrary || store.selectedSpotifyFilter == "Đang theo dõi" }

    var body: some View {
        let request = RefreshRequest(active: store.tab == (inLibrary ? .LIBRARY : .HOME) && scenePhase == .active,
                                     session: podcasts.sessionID, following: following)
        return VStack(spacing: 8) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if following { followingContent } else { discoveryContent }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await refresh() }
        }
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
        .sheet(item: $episodeToPlay) { SpotifyPodcastPlayer(episode: $0) }
        .sheet(item: $previewEpisode) { SpotifyPodcastPreview(episode: $0) }
        .libraryError($error)
        .onChange(of: podcasts.sessionID) { _ in
            pickedShow = nil
            pickingShows = false
            episodeToPlay = nil
            previewEpisode = nil
        }
        .tint(AppColors.spotifyGreen)
    }

    @ViewBuilder
    private var discoveryContent: some View {
        if let feed = podcasts.feed {
            let videos = feed.episodes.filter { $0.videoArtwork != nil }
            VStack(alignment: .leading, spacing: 4) {
                Text("Podcast").font(.system(.largeTitle, design: .rounded, weight: .heavy))
                    .accessibilityAddTraits(.isHeader)
                addPodcastRow
            }
            if !videos.isEmpty {
                sectionTitle("Video nổi bật")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(videos) { episode in
                            Button { openEpisode(episode, preview: episode.videoPreview) } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    AsyncArtworkView(urlString: episode.videoArtwork, cornerRadius: 15, fallbackIcon: "video")
                                        .frame(width: 270, height: 152)
                                        .overlay(alignment: .bottomLeading) {
                                            Image(systemName: "play.fill")
                                                .padding(12)
                                                .background(.black.opacity(0.7), in: Circle())
                                                .padding(8)
                                        }
                                    Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                }
                                .frame(width: 270, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if !feed.episodes.isEmpty {
                sectionTitle("Tập nghe thử")
                ForEach(feed.episodes) { episode in episodeCard(episode) }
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

    @ViewBuilder
    private var followingContent: some View {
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
                    ForEach(podcasts.latest) { episode in episodeCard(episode) }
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

    private func episodeCard(_ episode: SpotifyPodcastEpisode) -> some View {
        SpotifyPodcastEpisodeCard(episode: episode, onPreview: { openEpisode(episode) },
                                  onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                                  onSave: podcasts.signedIn ? { saveEpisode(episode) } : nil,
                                  saved: podcasts.savedEpisodeIDs.contains(episode.id),
                                  saving: podcasts.writingEpisodeIDs.contains(episode.id),
                                  onClip: episode.previewURL == nil ? nil : { openEpisode(episode, preview: true) })
    }

    private func openEpisode(_ episode: SpotifyPodcastEpisode, preview: Bool = false) {
        if store.isPlaying { store.togglePlayPause() }
        if preview { previewEpisode = episode } else { episodeToPlay = episode }
    }

    private func saveEpisode(_ episode: SpotifyPodcastEpisode) {
        Task {
            do { try await podcasts.toggleSavedEpisode(episode) }
            catch { self.error = "Không thể cập nhật tập đã lưu trên Spotify." }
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
        Button { pickingShows = true } label: {
            HStack(spacing: 14) {
                Image(systemName: "plus")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 56, height: 56)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityHidden(true)
                Text("Thêm podcast")
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
    let episode: SpotifyPodcastEpisode
    let onPreview: () -> Void
    var onShow: (() -> Void)?
    var onSave: (() -> Void)?
    var saved = false
    var saving = false
    var onClip: (() -> Void)?
    @State private var palette: ArtworkPalette?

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
                options
            }
            if !episode.description.isEmpty {
                Text(episode.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 6) {
                if let onClip {
                    Button(action: onClip) {
                        Label("Nghe thử", systemImage: episode.videoPreview ? "video" : "waveform")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                            .playerGlass(cornerRadius: 13, interactive: true)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
                if let onSave {
                    Button(action: onSave) {
                        Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                            .font(.title3)
                            .foregroundStyle(saved ? AppColors.spotifyGreen : Color.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(saving)
                    .accessibilityLabel(saved ? "Bỏ lưu tập" : "Lưu tập")
                }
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
            RoundedRectangle(cornerRadius: 19)
                .fill(LinearGradient(colors: [palette?.primary ?? Color(hex: 0x283343), Color(hex: 0x161B24)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .task(id: episode.artwork) {
            let candidates = ArtworkURL.candidates(primary: episode.artwork, fallback: nil)
            let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 128)
            guard !Task.isCancelled else { return }
            palette = image.flatMap { ArtworkPalette.extract(from: $0) }
        }
    }

    private var options: some View {
        AppOptionsButton {
            VerticalMoreIcon().frame(width: 44, height: 44).contentShape(Rectangle())
        } content: { close in
            Text(episode.title).font(.headline).accessibilityAddTraits(.isHeader)
            if let onShow {
                PlaylistActionRow(title: "Xem chương trình", icon: "mic") {
                    close()
                    onShow()
                }
            }
            Link(destination: episode.url) {
                Label("Mở trên Spotify", systemImage: "arrow.up.right").frame(minHeight: 48)
            }
            ShareLink(item: episode.url) {
                Label("Chia sẻ tập", systemImage: "square.and.arrow.up").frame(minHeight: 48)
            }
        }
        .accessibilityLabel("Tùy chọn tập")
    }
}

private struct SpotifyPodcastPreview: View {
    let episode: SpotifyPodcastEpisode
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(episode.title).font(.headline)
                if !episode.videoPreview {
                    AsyncArtworkView(urlString: episode.artwork, cornerRadius: 15, fallbackIcon: "waveform")
                        .frame(height: 120)
                }
                if let player {
                    VideoPlayer(player: player)
                        .frame(height: episode.videoPreview ? 200 : 65)
                }
                Link("Mở tập trên Spotify", destination: episode.url)
                    .frame(minHeight: 44)
            }
            .padding(16)
            .navigationTitle("Bản xem trước")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            guard let url = episode.previewURL else { return }
            let player = AVPlayer(url: url)
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

struct SpotifyPodcastPlayer: View {
    let episode: SpotifyPodcastEpisode
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(episode.title).font(.headline)
                SpotifyEpisodeEmbed(url: episode.embedURL)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Link(destination: episode.url) {
                    Label("Mở trên Spotify", systemImage: "arrow.up.right")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
            .navigationTitle("Trình phát Spotify")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SpotifyEpisodeEmbed: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: ()) {
        view.stopLoading()
    }
}

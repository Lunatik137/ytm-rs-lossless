import SwiftUI
import WebKit

struct SpotifyPodcastScreen: View {
    private struct RefreshRequest: Equatable {
        let active: Bool
        let followingOnly: Bool
        let session: UUID
    }

    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let followingOnly: Bool
    var inLibrary = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingShows = false
    @State private var episodeToPlay: SpotifyPodcastEpisode?
    @State private var pickedShow: SpotifyPodcastShow?

    var body: some View {
        let request = RefreshRequest(active: store.tab == (inLibrary ? .LIBRARY : .HOME) && scenePhase == .active,
                                     followingOnly: followingOnly, session: podcasts.sessionID)
        return VStack(spacing: 8) {
            if !inLibrary {
                Picker("Nội dung podcast", selection: Binding(get: { followingOnly }, set: { following in
                    store.selectSpotifyFilter(following ? "Đang theo dõi" : "Podcast")
                })) {
                    Text("Khám phá").tag(false)
                    Text("Đang theo dõi").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if followingOnly { followingContent } else { discoveryContent }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await refresh() }
        }
        .task(id: request) {
            if request.active { await refresh() }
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
        .onChange(of: podcasts.sessionID) { _ in
            pickedShow = nil
            pickingShows = false
            episodeToPlay = nil
        }
        .tint(AppColors.spotifyGreen)
    }

    @ViewBuilder
    private var discoveryContent: some View {
        if podcasts.feedFailed { failure("Không thể tải podcast từ Spotify.") }
        if podcasts.loadingFeed && podcasts.feed == nil {
            ProgressView().frame(maxWidth: .infinity).padding(22)
        }
        if let feed = podcasts.feed {
            if !feed.episodes.isEmpty {
                sectionTitle(feed.fromHome ? "Tập gợi ý từ Spotify" : "Khám phá tập podcast")
                ForEach(feed.episodes) { episode in
                    episodeCard(episode)
                }
            }
            if !feed.shows.isEmpty {
                sectionTitle("Chương trình podcast")
                showShelf(feed.shows)
            }
            if feed.shows.isEmpty && feed.episodes.isEmpty {
                Text("Spotify chưa trả về chương trình nào.").foregroundStyle(.secondary)
            }
        }
        browseButton("Tìm podcast", icon: "magnifyingglass")
    }

    @ViewBuilder
    private var followingContent: some View {
        if inLibrary { browseButton("Thêm podcast", icon: "plus") }
        if !podcasts.signedIn {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Theo dõi podcast")
                Text("Đăng nhập để xem và cập nhật các chương trình bạn theo dõi trên Spotify.")
                    .foregroundStyle(.secondary)
                Button("Đăng nhập Spotify") { store.openLogin(.SPOTIFY) }
                    .buttonStyle(.borderedProminent)
                if !inLibrary { Button("Tìm podcast") { browseShows() }.buttonStyle(.bordered) }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .playerGlass(cornerRadius: 20)
        } else {
            if podcasts.followingFailed { failure("Chưa tải được đầy đủ podcast đang theo dõi.") }
            if podcasts.loadingFollowing && podcasts.followed == nil {
                ProgressView().frame(maxWidth: .infinity).padding(22)
            }
            if let followed = podcasts.followed, !followed.isEmpty {
                HStack {
                    sectionTitle("Podcast của bạn")
                    Spacer()
                    if !inLibrary {
                        PlaylistIconButton(icon: "plus", title: "Chọn podcast để theo dõi") { browseShows() }
                    }
                }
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
                    if !inLibrary { Button("Chọn podcast") { browseShows() }.buttonStyle(.borderedProminent) }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .playerGlass(cornerRadius: 20)
            }
        }
    }

    private func episodeCard(_ episode: SpotifyPodcastEpisode) -> some View {
        SpotifyPodcastEpisodeCard(episode: episode, onPreview: { episodeToPlay = episode },
                                  onShow: episode.show.map { show in { store.openPodcastShow(show) } })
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

    private func browseShows() {
        pickingShows = true
    }

    private func browseButton(_ title: String, icon: String) -> some View {
        Button { browseShows() } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .playerGlass(cornerRadius: 16, interactive: true)
        }
        .buttonStyle(.plain)
    }

    private func refresh() async {
        if followingOnly { await podcasts.refreshFollowing() }
        else { await podcasts.refreshFeed() }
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

    private var metadata: String {
        let totalMinutes = episode.durationMs / 60_000
        let duration = totalMinutes >= 60 ? "\(totalMinutes / 60) giờ \(totalMinutes % 60) phút"
            : "\(max(1, totalMinutes)) phút"
        return [episode.show?.title, episode.releaseDate.isEmpty ? nil : episode.releaseDate,
                episode.durationMs > 0 ? duration : nil].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                AsyncArtworkView(urlString: episode.artwork, cornerRadius: 10, fallbackIcon: "mic")
                    .frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 5) {
                    Text(episode.explicit ? "E · \(episode.title)" : episode.title)
                        .font(.headline).lineLimit(3)
                    if !metadata.isEmpty {
                        Text(metadata).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !episode.description.isEmpty {
                Text(episode.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 10) {
                Button(action: onPreview) {
                    Label("Nghe trên trình phát", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .playerGlass(cornerRadius: 15, interactive: true)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 2)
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
                Menu {
                    if let onShow {
                        Button(action: onShow) { Label("Xem chương trình", systemImage: "mic") }
                    }
                    Link(destination: episode.url) { Label("Mở trên Spotify", systemImage: "arrow.up.right") }
                    ShareLink(item: episode.url)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Tùy chọn tập")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: 0x202832), in: RoundedRectangle(cornerRadius: 18))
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

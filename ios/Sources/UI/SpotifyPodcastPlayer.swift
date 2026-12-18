import SwiftUI

struct SpotifyPodcastPlayer: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var audioOnly = false
    @State private var selectingPlaylist = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    PlaylistIconButton(icon: "chevron.down", title: "Đóng trình phát") { dismiss() }
                    Text(episode.show?.title ?? "Podcast").font(.headline).lineLimit(1)
                        .frame(maxWidth: .infinity)
                    SpotifyEpisodeOptions(store: store, episode: episode, onSave: { selectingPlaylist = true })
                }
                SpotifyPodcastEmbed(episode: episode, preferVideo: episode.hasVideo && !audioOnly,
                                    playingAllowed: scenePhase == .active)
                    .frame(height: episode.hasVideo && !audioOnly ? 285 : 180)
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                if episode.hasVideo {
                    Button { audioOnly.toggle() } label: {
                        Label(audioOnly ? "Chuyển sang video" : "Chỉ nghe âm thanh",
                              systemImage: audioOnly ? "play.rectangle" : "headphones")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).frame(minHeight: 44)
                            .playerGlass(cornerRadius: 14, interactive: true)
                    }
                }
                HStack(alignment: .center, spacing: 12) {
                    AsyncArtworkView(urlString: episode.artwork, cornerRadius: 11, fallbackIcon: "mic")
                        .frame(width: 54, height: 54)
                    Text(episode.title).font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading)
                    PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: store.spotifyPodcasts, episode: episode) {
                        selectingPlaylist = true
                    }
                }
                PodcastVideoDetails(store: store, episode: episode) { dismiss() }
            }
            .padding(18)
            .frame(maxWidth: 700)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .background(Color(hex: 0x111820).ignoresSafeArea())
        .overlay {
            if selectingPlaylist {
                let close = { selectingPlaylist = false }
                PlaylistTray(close: close) {
                    PlaylistEditorSheet(store: store, library: store.spotifyPersonalLibrary, episode: episode, onClose: close)
                }
            }
        }
    }
}

struct PodcastVideoDetails: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    let closePlayer: () -> Void
    @State private var showDetails: SpotifyPodcastShow?
    @State private var related: [SpotifyPodcastEpisode] = []
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            panel("Bình luận") {
                PodcastCommentsLink(episode: episode)
            }
            if let show = showDetails ?? episode.show {
                panel("Giới thiệu podcast") {
                    Button {
                        closePlayer()
                        store.openPodcastShow(show)
                    } label: {
                        HStack(spacing: 12) {
                            AsyncArtworkView(urlString: show.artwork, cornerRadius: 10, fallbackIcon: "mic")
                                .frame(width: 48, height: 48)
                            Text(show.title).font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    if !show.description.isEmpty {
                        Text(show.description).foregroundStyle(.secondary)
                    }
                }
            }
            if !episode.description.isEmpty {
                panel("Giới thiệu tập") {
                    if !episode.releaseDate.isEmpty {
                        Text(episode.releaseDate).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(episode.description).foregroundStyle(.secondary).lineLimit(expanded ? nil : 4)
                    Button(expanded ? "Thu gọn" : "Xem thêm về tập") { expanded.toggle() }
                        .font(.subheadline.weight(.semibold))
                }
            }
            if !related.isEmpty {
                panel("Các tập khác của chương trình") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 10) {
                            ForEach(related) { relatedEpisode in
                                Button {
                                    closePlayer()
                                    store.openPodcastEpisode(relatedEpisode)
                                } label: {
                                    PodcastShortTile(episode: relatedEpisode, showVideoIcon: relatedEpisode.hasVideo)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .task(id: episode.id) {
            guard let show = episode.show else { return }
            async let metadata = try? store.spotifyPodcasts.showDetails(show)
            async let page = try? store.spotifyPodcasts.episodes(for: show, offset: 0)
            let result = await (metadata, page)
            guard !Task.isCancelled else { return }
            showDetails = result.0
            related = result.1?.items.filter { $0.id != episode.id } ?? []
        }
    }

    private func panel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .playerGlass(cornerRadius: 18)
    }
}

struct PodcastCommentsLink: View {
    let episode: SpotifyPodcastEpisode

    var body: some View {
        Link(destination: episode.url) {
            Label("Xem bình luận trên Spotify", systemImage: "text.bubble")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44, alignment: .leading)
        }
    }
}

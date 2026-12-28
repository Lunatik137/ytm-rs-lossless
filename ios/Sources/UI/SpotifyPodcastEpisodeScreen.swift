import SwiftUI

struct SpotifyPodcastEpisodeScreen: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode

    @State private var palette: ArtworkPalette?

    private var show: SpotifyPodcastShow? { episode.show ?? store.podcastShow }
    private var artwork: String? { episode.artwork ?? show?.artwork }
    private var saved: Bool { podcasts.isSaved(episode, in: store.spotifyPersonalLibrary) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PlaylistIconButton(icon: "chevron.left", title: "Quay lại", action: store.closePodcastEpisode)
                episodeHeader
                actions

                PodcastPreviewControl(podcasts: podcasts, episode: episode) {
                    if store.isPlaying { store.togglePlayPause() }
                }
                if podcasts.previewID == episode.id && podcasts.previewPlaying && !podcasts.previewMuted {
                    PodcastSpokenPreview(podcasts: podcasts)
                }

                if !episode.description.isEmpty {
                    Text(episode.description)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if let show {
                    Button { openShow(show) } label: {
                        HStack(spacing: 10) {
                            Label("Xem tất cả các tập", systemImage: "list.bullet")
                                .font(.body.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.subheadline)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 50)
                        .playerGlass(cornerRadius: 15, interactive: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(alignment: .top) {
            let base = Color(hex: 0x10141C)
            base.overlay(alignment: .top) {
                LinearGradient(stops: [
                    .init(color: palette?.primary ?? Color(hex: 0x354352), location: 0),
                    .init(color: base, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 380)
            }
            .ignoresSafeArea()
        }
        .tint(AppColors.spotifyGreen)
        .task(id: artwork) {
            let result = await PlaylistArtworkSource(url: artwork).palette()
            if !Task.isCancelled { palette = result }
        }
        .task(id: podcasts.sessionID) { await podcasts.refreshSavedEpisodes([episode]) }
    }

    private var episodeHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(episode.title)
                .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                .accessibilityAddTraits(.isHeader)
            if let show {
                Button { openShow(show) } label: {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: show.artwork ?? artwork, cornerRadius: 8, fallbackIcon: "mic")
                            .frame(width: 38, height: 38)
                        Text(show.title).font(.subheadline.weight(.semibold))
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            let minutes = episode.durationMs / 60_000
            let seconds = episode.durationMs / 1_000
            let duration = minutes > 0 ? "\(minutes) phút" : "\(seconds) giây"
            let metadata = [episode.releaseDate.isEmpty ? nil : episode.releaseDate, seconds > 0 ? duration : nil]
                .compactMap { $0 }
                .joined(separator: " · ")
            if !metadata.isEmpty {
                Text(metadata).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            PlaylistIconButton(icon: saved ? "checkmark.circle.fill" : "plus.circle", title: "Lưu tập vào danh sách phát") {
                store.playlistEditorTarget = .episode(episode)
            }
            CircularDownloadButton(
                isDownloaded: store.isPodcastDownloaded(episode.id),
                progress: store.podcastDownloadProgress[episode.id],
                accent: AppColors.spotifyGreen,
                size: 40
            ) {
                store.downloadPodcast(episode)
            }
            .accessibilityLabel(store.isPodcastDownloaded(episode.id) ? "Đã tải xuống" : "Tải tập podcast")
            SpotifyShareButton(url: episode.url, title: episode.title) {
                AnimatedShareOutSquareIcon(size: 20, lineWidth: 1.9)
                    .frame(width: 44, height: 44)
                    .playerGlass(cornerRadius: 14, interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Chia sẻ tập")
            SpotifyEpisodeOptions(store: store, episode: episode, onShow: show.map { show in { openShow(show) } })
            Spacer(minLength: 0)
            Button {
                if let playlistID = store.personalPlaylistID {
                    try? store.spotifyPersonalLibrary.recordPlaylistPlayback(playlistID)
                }
                store.playEpisodeFromDetails(episode)
            } label: {
                Image(systemName: "play.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.black)
                    .frame(width: 54, height: 54)
                    .background(AppColors.spotifyGreen, in: RoundedRectangle(cornerRadius: 17))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(episode.hasVideo ? "Xem video" : "Phát tập")
        }
    }

    private func openShow(_ show: SpotifyPodcastShow) {
        if store.podcastShow?.id == show.id {
            store.closePodcastEpisode()
        } else {
            store.openPodcastShow(show)
        }
    }

}

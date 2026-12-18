import SwiftUI

struct PodcastShortsSelection: Identifiable {
    let id = UUID()
    let episodes: [SpotifyPodcastEpisode]
    let startingIndex: Int
}

struct PodcastShortTile: View {
    let episode: SpotifyPodcastEpisode
    var showVideoIcon = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork, cornerRadius: 12, fallbackIcon: "video")
                .frame(width: 142, height: 108)
                .overlay(alignment: .bottomTrailing) {
                    if showVideoIcon {
                        Image(systemName: "play.fill").font(.caption.bold())
                            .padding(7).background(.black.opacity(0.72), in: Circle())
                            .padding(6).accessibilityHidden(true)
                    }
                }
            Text(episode.title).font(.subheadline.weight(.semibold)).lineLimit(2)
        }
        .frame(width: 142, alignment: .leading)
        .padding(7)
        .playerGlass(cornerRadius: 16)
    }
}

struct SpotifyPodcastShorts: View {
    let store: PlayerStore
    let selection: PodcastShortsSelection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("podcastShortsAutoAdvance") private var autoAdvance = false
    @AppStorage("podcastShortsSwipeHintSeen") private var hintSeen = false
    @State private var index: Int
    @State private var progress: PodcastPlaybackProgress?
    @State private var choosingPlaylist = false

    init(store: PlayerStore, selection: PodcastShortsSelection) {
        self.store = store
        self.selection = selection
        _index = State(initialValue: selection.startingIndex)
    }

    var body: some View {
        let episode = selection.episodes[index]
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    PlaylistIconButton(icon: "chevron.down", title: "Đóng Shorts") { dismiss() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Podcast Shorts").font(.headline)
                        Text("\(index + 1) / \(selection.episodes.count)").font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { autoAdvance.toggle() } label: {
                        Label("Tự lướt", systemImage: autoAdvance ? "arrow.down.circle.fill" : "arrow.down.circle")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                            .foregroundStyle(autoAdvance ? AppColors.spotifyGreen : Color.primary)
                    }
                    .accessibilityLabel("Tự chuyển khi hết video")
                    .accessibilityValue(autoAdvance ? "Đang bật" : "Đang tắt")
                }
                Spacer(minLength: 0)
                SpotifyPodcastEmbed(episode: episode, preferVideo: true,
                                    playingAllowed: scenePhase == .active && !choosingPlaylist) { update in
                    guard selection.episodes[index].id == episode.id else { return }
                    let didFinish = update.finishedEpisode(expectedDurationMs: episode.durationMs, previous: progress)
                    progress = update
                    if autoAdvance && didFinish && !choosingPlaylist && scenePhase == .active { move(by: 1) }
                }
                .id(episode.id)
                .frame(height: min(geometry.size.height * 0.49, max(200, geometry.size.width * 0.68)))
                .clipShape(RoundedRectangle(cornerRadius: 19))
                Spacer(minLength: 0)
                episodeActions(episode)
                navigationBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .overlay(alignment: .center) {
                if !hintSeen && index + 1 < selection.episodes.count {
                    swipeHint
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 35).onEnded { value in
                let distance = value.translation
                guard !choosingPlaylist, abs(distance.height) > abs(distance.width), abs(distance.height) > 55 else { return }
                move(by: distance.height < 0 ? 1 : -1)
            })
            .overlay {
                if choosingPlaylist {
                    let close = { choosingPlaylist = false }
                    PlaylistTray(close: close) {
                        PlaylistEditorSheet(store: store, library: store.spotifyPersonalLibrary, episode: episode, onClose: close)
                    }
                    .id(episode.id)
                }
            }
        }
        .buttonStyle(.plain)
        .background(Color(hex: 0x101820).ignoresSafeArea())
        .accessibilityAction(named: Text("Video tiếp theo")) { move(by: 1) }
        .accessibilityAction(named: Text("Video trước")) { move(by: -1) }
    }

    private func episodeActions(_ episode: SpotifyPodcastEpisode) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 10) {
                AsyncArtworkView(urlString: episode.show?.artwork ?? episode.artwork, cornerRadius: 10, fallbackIcon: "mic")
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.title).font(.headline).lineLimit(2)
                    if let show = episode.show { Text(show.title).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 2)
                PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: store.spotifyPodcasts, episode: episode) {
                    choosingPlaylist = true
                }
                SpotifyEpisodeOptions(store: store, episode: episode,
                                      onShow: episode.show.map { show in
                                          {
                                              dismiss()
                                              store.openPodcastShow(show)
                                          }
                                      },
                                      onDetails: {
                                          dismiss()
                                          store.openPodcastEpisode(episode)
                                      },
                                      onSave: { choosingPlaylist = true })
            }
            HStack {
                PodcastCommentsLink(episode: episode)
                Spacer(minLength: 2)
                SpotifyShareMenu(url: episode.url) {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Chia sẻ tập")
            }
        }
        .padding(10)
        .playerGlass(cornerRadius: 18)
    }

    private var navigationBar: some View {
        HStack(spacing: 12) {
            PlaylistIconButton(icon: "chevron.up", title: "Video trước") { move(by: -1) }
                .disabled(index == 0)
            ProgressView(value: progressValue)
                .tint(AppColors.spotifyGreen)
                .accessibilityLabel("Tiến độ video")
            PlaylistIconButton(icon: "chevron.down", title: "Video tiếp theo") { move(by: 1) }
                .disabled(index + 1 >= selection.episodes.count)
        }
    }

    private var progressValue: Double {
        guard let progress, progress.durationMs > 0 else { return 0 }
        return min(Double(progress.positionMs) / Double(progress.durationMs), 1)
    }

    private var swipeHint: some View {
        Button { hintSeen = true } label: {
            VStack(spacing: 10) {
                TimelineView(.animation(minimumInterval: 0.06, paused: reduceMotion)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    Image(systemName: "chevron.up")
                        .font(.system(size: 27, weight: .bold))
                        .foregroundStyle(AppColors.spotifyGreen)
                        .offset(y: reduceMotion ? 0 : 7 - 14 * phase)
                        .frame(width: 44, height: 32)
                        .accessibilityHidden(true)
                }
                Text("Vuốt lên để xem thêm").font(.headline)
            }
            .padding(18)
            .background(Color(hex: 0x17232F).opacity(0.94), in: RoundedRectangle(cornerRadius: 20))
        }
        .accessibilityHint("Chạm để đóng hướng dẫn")
    }

    private func move(by step: Int) {
        let next = index + step
        guard selection.episodes.indices.contains(next) else { return }
        hintSeen = true
        progress = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            index = next
        }
    }
}

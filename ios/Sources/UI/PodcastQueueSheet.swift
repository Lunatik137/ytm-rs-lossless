import SwiftUI

struct PodcastQueueSheet: View {
    let store: PlayerStore
    let podcasts: SpotifyPodcastStore
    let current: SpotifyPodcastEpisode
    let onSelect: (SpotifyPodcastEpisode) -> Void

    var body: some View {
        PodcastQueueContent(store: store, podcasts: podcasts, current: current, onSelect: onSelect)
            .background(Color(hex: 0x191919).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .tint(.white)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
    }
}

struct PodcastQueueContent: View {
    let store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let current: SpotifyPodcastEpisode
    let onSelect: (SpotifyPodcastEpisode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lift: QueueLift?
    @State private var savingEpisode: SpotifyPodcastEpisode?
    private let stride: CGFloat = 68

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hàng chờ")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)
                .padding(.top, 24)

            HStack(spacing: 4) {
                episodeLabel(current, current: true)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue("Tập hiện tại")
                SpotifyEpisodeOptions(store: store, episode: current, onSave: { savingEpisode = current }, horizontalIcon: true)
            }
            .padding(.leading, 20)
            .padding(.trailing, 10)

            Divider().padding(.horizontal, 20)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(podcasts.playbackQueue.upcoming.enumerated()), id: \.element.id) { index, episode in
                        row(episode, index: index)
                    }
                    if podcasts.loadingPlaybackQueue {
                        ProgressView().padding(12)
                    } else if podcasts.playbackQueueOffset != nil {
                        Button(podcasts.playbackQueueFailed ? "Thử tải lại" : "Xem thêm tập") {
                            Task { await podcasts.loadPlaybackQueue() }
                        }
                        .font(.subheadline.bold())
                        .frame(minHeight: 44)
                    } else if podcasts.playbackQueue.upcoming.isEmpty {
                        Text("Chưa có tập tiếp theo")
                            .font(.subheadline).foregroundStyle(.secondary).padding(12)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .scrollDisabled(lift != nil)
        }
        .buttonStyle(.plain)
        .overlay {
            if let episode = savingEpisode {
                let close = { savingEpisode = nil }
                PlaylistTray(close: close) {
                    PlaylistEditorSheet(store: store, library: store.spotifyPersonalLibrary, episode: episode, onClose: close)
                }
            }
        }
    }

    private func row(_ episode: SpotifyPodcastEpisode, index: Int) -> some View {
        let lifted = lift?.source == index
        return PodcastQueueRow(
            onPlay: { if lift == nil { onSelect(episode) } },
            reorder: QueueRowReorder(
                update: { updateLift(index: index, distance: $0) },
                finish: { finishLift(index: index, distance: $0) },
                cancel: { if lift?.source == index { lift = nil } }
            ),
            options: {
                SpotifyEpisodeOptions(store: store, episode: episode, onSave: { savingEpisode = episode }, horizontalIcon: true)
            }
        ) {
            episodeLabel(episode, current: false)
        }
        .padding(.horizontal, 6)
        .frame(height: stride)
        .background {
            if lifted {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(hex: 0x343434))
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
            }
        }
        .offset(y: lift?.shift(for: index, stride: stride) ?? 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.17), value: lift?.destination)
        .offset(y: lifted ? (lift?.translation ?? 0) : 0)
        .zIndex(lifted ? 1 : 0)
        .accessibilityAction(named: Text("Đưa lên một vị trí")) {
            podcasts.movePlaybackEpisode(from: index, to: index - 1)
        }
        .accessibilityAction(named: Text("Đưa xuống một vị trí")) {
            podcasts.movePlaybackEpisode(from: index, to: index + 1)
        }
    }

    private func episodeLabel(_ episode: SpotifyPodcastEpisode, current: Bool) -> some View {
        HStack(spacing: 12) {
            AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 8, fallbackIcon: "video")
                .frame(width: 46, height: 46)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title).font(.subheadline.weight(current ? .bold : .medium)).lineLimit(1)
                Text(episode.show?.title ?? "Podcast").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if current {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .accessibilityHidden(true)
            }
        }
    }

    private func updateLift(index: Int, distance: CGFloat) {
        let count = podcasts.playbackQueue.upcoming.count
        guard index < count, lift == nil || lift?.source == index else { return }
        lift = QueueLift(source: index, revision: 0, translation: distance, stride: stride, count: count)
    }

    private func finishLift(index: Int, distance: CGFloat) {
        guard lift?.source == index else { return }
        updateLift(index: index, distance: distance)
        guard let destination = lift?.destination else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            lift = nil
            podcasts.movePlaybackEpisode(from: index, to: destination)
        }
    }
}

private struct PodcastQueueRow<Label: View, Options: View>: View {
    let onPlay: () -> Void
    let reorder: QueueRowReorder
    @ViewBuilder let options: () -> Options
    @ViewBuilder let label: () -> Label
    @GestureState private var dragging = false

    var body: some View {
        HStack(spacing: 0) {
            label().contentShape(Rectangle())
                .gesture(reorder.gesture(active: $dragging).exclusively(before: TapGesture()).onEnded { value in
                    if case .second = value { onPlay() }
                })
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onPlay() }
            options()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
                .gesture(reorder.gesture(active: $dragging))
                .accessibilityHidden(true)
        }
        .onChange(of: dragging) { if !$0 { reorder.cancel() } }
    }
}

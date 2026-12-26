import SwiftUI

struct PodcastQueueSheet: View {
    let store: PlayerStore
    let podcasts: SpotifyPodcastStore
    let current: SpotifyPodcastEpisode
    let palette: ArtworkPalette
    let onSelect: (SpotifyPodcastEpisode) -> Void

    var body: some View {
        PodcastQueueContent(store: store, podcasts: podcasts, current: current, palette: palette, onSelect: onSelect)
            .background(KawarpMeshBackground(palette: palette, animate: false).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .tint(.white)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
    }
}

struct PodcastQueueContent: View {
    @ObservedObject var store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let current: SpotifyPodcastEpisode
    let palette: ArtworkPalette
    var isVisible: Bool = true
    let onSelect: (SpotifyPodcastEpisode) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pageRequest = 0
    @State private var retryAttempts = 0
    @State private var lift: QueueLift?
    @State private var savingEpisode: SpotifyPodcastEpisode?
    private let stride: CGFloat = 68

    var body: some View {
        if store.mixedPlaylist != nil {
            MixedQueueView(store: store, accent: palette.accent)
        } else {
            episodeQueue
        }
    }

    private var episodeQueue: some View {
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
                            .task {
                                guard !podcasts.playbackQueueFailed, lift == nil,
                                      index == podcasts.playbackQueue.upcoming.count - 4 else { return }
                                pageRequest += 1
                            }
                    }
                    if podcasts.loadingPlaybackQueue {
                        ProgressView().padding(12)
                    } else if podcasts.playbackQueueOffset != nil {
                        Button(podcasts.playbackQueueFailed ? "Thử tải lại" : "Xem thêm tập") {
                            pageRequest += 1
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
            .task(id: current.id) {
                retryAttempts = 0
                guard isVisible, !podcasts.loadingPlaybackQueue,
                      podcasts.playbackQueue.upcoming.isEmpty,
                      podcasts.playbackQueueOffset != nil else { return }
                await podcasts.loadPlaybackQueue()
            }
            .task(id: isVisible) {
                guard isVisible, !podcasts.loadingPlaybackQueue,
                      podcasts.playbackQueueOffset != nil,
                      podcasts.playbackQueue.upcoming.isEmpty || podcasts.playbackQueueFailed else { return }
                retryAttempts = 0
                await podcasts.loadPlaybackQueue()
            }
            .task(id: pageRequest) {
                if pageRequest > 0 { await podcasts.loadPlaybackQueue() }
            }
            .task(id: podcasts.playbackQueueFailed) {
                guard isVisible, podcasts.playbackQueueFailed,
                      let offset = podcasts.playbackQueueOffset,
                      retryAttempts < 3 else { return }
                if !(await SpotifyRequestCooldown.shared.waitForEpisodeRetry()) {
                    try? await Task.sleep(for: .seconds(retryAttempts == 0 ? 1.5 : 3.0))
                }
                guard !Task.isCancelled, isVisible, podcasts.playbackQueueFailed,
                      podcasts.playbackQueueOffset == offset else { return }
                retryAttempts += 1
                pageRequest += 1
            }
            .onReceive(podcasts.transcriptReconnected) { _ in
                if podcasts.playbackQueueFailed {
                    retryAttempts = 0
                    pageRequest += 1
                }
            }
        }
        .buttonStyle(.plain)
        .sheet(item: $savingEpisode) { episode in
            PodcastSaveSheet(store: store, episode: episode)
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
                    .fill(palette.secondary)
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
                    .foregroundStyle(.white)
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
            label()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if !dragging { onPlay() }
                }
                .simultaneousGesture(reorder.gesture(active: $dragging, holdDuration: 0.35))
            options()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
                .gesture(reorder.gesture(active: $dragging, holdDuration: 0.15))
                .accessibilityHidden(true)
        }
        .onChange(of: dragging) { if !$0 { reorder.cancel() } }
    }
}

struct MixedQueueView: View {
    @ObservedObject var store: PlayerStore
    let accent: Color

    var body: some View {
        if let session = store.mixedPlaylist {
            VStack(spacing: 0) {
                HStack {
                    Text("Hàng chờ").font(.headline)
                    Spacer()
                    Button { store.toggleShuffle() } label: {
                        Image(systemName: "shuffle")
                            .foregroundStyle(store.shuffleEnabled ? accent : Color.white)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(store.shuffleEnabled ? "Tắt phát ngẫu nhiên" : "Phát ngẫu nhiên")
                }
                .padding(.horizontal, 16)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(session.rows.enumerated()), id: \.element.id) { index, item in
                                Button { store.playMixedItem(at: index) } label: {
                                    row(item, selected: index == session.index)
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .onAppear { proxy.scrollTo(session.current.id, anchor: .top) }
                    .onChange(of: session.index) { _ in proxy.scrollTo(session.current.id, anchor: .top) }
                }
            }
        }
    }

    private func row(_ item: PlaylistDraftItem, selected: Bool) -> some View {
        HStack(spacing: 12) {
            AsyncArtworkView(urlString: item.track?.artworkURL ?? item.episode?.artwork ?? item.episode?.show?.artwork,
                             cornerRadius: 6, fallbackIcon: item.track == nil ? "mic" : "music.note")
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.track?.title ?? item.episode?.title ?? "")
                    .lineLimit(1).foregroundStyle(selected ? accent : Color.white)
                Label(item.track?.artist ?? item.episode?.show?.title ?? "Podcast",
                      systemImage: item.track == nil ? "mic" : "music.note")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if selected { Image(systemName: "waveform").foregroundStyle(accent).accessibilityLabel("Mục hiện tại") }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

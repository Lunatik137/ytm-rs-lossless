import AVFoundation
import Combine
import SwiftUI

struct PodcastShortsSelection: Identifiable {
    let id = UUID()
    let episodes: [SpotifyPodcastEpisode]
    let startingIndex: Int
}

struct PodcastShortShelf: View {
    let store: PlayerStore
    let videos: [SpotifyPodcastEpisode]
    var horizontalInset: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Khám phá các tập dành cho bạn")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, horizontalInset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(videos) { episode in
                        Button { store.openPodcastShorts(videos, startingAt: episode.id) } label: {
                            PodcastShortTile(episode: episode)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalInset)
            }
        }
    }
}

struct PodcastShortTile: View {
    let episode: SpotifyPodcastEpisode
    var showVideoIcon = true

    var body: some View {
        AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork, cornerRadius: 0,
                         fallbackIcon: showVideoIcon ? "video" : "mic")
            .frame(width: 128, height: 208)
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: .black.opacity(0.94), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .topTrailing) {
                if showVideoIcon {
                    Image(systemName: "play.fill").font(.caption2.weight(.semibold))
                        .frame(width: 30, height: 26)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
                        .padding(8)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(episode.title).font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading).lineLimit(3)
                    .padding(.horizontal, 10).padding(.bottom, 12)
            }
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityLabel(episode.title)
    }
}

struct SpotifyPodcastShorts: View {
    let store: PlayerStore
    let selection: PodcastShortsSelection
    @ObservedObject private var podcasts: SpotifyPodcastStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("podcastShortsAutoAdvance") private var autoAdvance = false
    @State private var index: Int
    @State private var choosingPlaylist = false
    @State private var followError: String?
    @State private var muted = false
    @State private var activePlayer: AVPlayer?

    init(store: PlayerStore, selection: PodcastShortsSelection) {
        self.store = store
        self.selection = selection
        _podcasts = ObservedObject(wrappedValue: store.spotifyPodcasts)
        _index = State(initialValue: selection.startingIndex)
    }

    var body: some View {
        GeometryReader { geometry in
            if selection.episodes.indices.contains(index) {
                let episode = selection.episodes[index]
                let scrolls = geometry.size.height < 600 || dynamicTypeSize.isAccessibilitySize
                let chromeWidth = min(max(0, geometry.size.width - 32), 820)
                let stageHeight = scrolls ? min(305, geometry.size.width * 0.72)
                    : geometry.size.height * 0.49
                let centerOffset = (geometry.safeAreaInsets.bottom - geometry.safeAreaInsets.top) / 2
                Group {
                    if scrolls {
                        ScrollView { content(episode, chromeWidth: chromeWidth, stageHeight: stageHeight,
                                             scrolls: true, centerOffset: centerOffset) }
                    } else {
                        content(episode, chromeWidth: chromeWidth, stageHeight: stageHeight,
                                scrolls: false, centerOffset: centerOffset)
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(verticalSwipe, including: scrolls ? .none : .all)
                .overlay {
                    if choosingPlaylist {
                        let close = { choosingPlaylist = false }
                        PlaylistTray(close: close) {
                            PlaylistEditorSheet(store: store, library: store.spotifyPersonalLibrary, episode: episode, onClose: close)
                        }
                        .id(episode.id)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    Text("Chưa có video để xem")
                    Button("Đóng") { dismiss() }.frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .buttonStyle(.plain)
        .tint(.white)
        .preferredColorScheme(.dark)
        .background(Color.black.ignoresSafeArea())
        .libraryError($followError)
        .accessibilityAction(named: Text("Video tiếp theo")) { move(by: 1) }
        .accessibilityAction(named: Text("Video trước")) { move(by: -1) }
    }

    private var verticalSwipe: some Gesture {
        DragGesture(minimumDistance: 32).onEnded { value in
            let distance = value.translation
            guard abs(distance.height) > max(55, abs(distance.width)) else { return }
            move(by: distance.height < 0 ? 1 : -1)
        }
    }

    private func content(_ episode: SpotifyPodcastEpisode, chromeWidth: CGFloat, stageHeight: CGFloat,
                         scrolls: Bool, centerOffset: CGFloat) -> some View {
        let layout = scrolls ? AnyLayout(VStackLayout(spacing: 14))
            : AnyLayout(PodcastShortCenteredLayout(videoHeight: stageHeight, centerOffset: centerOffset))
        return layout {
            header(episode.show?.title ?? episode.title).frame(width: chromeWidth)
            PodcastShortVideo(podcasts: podcasts, episode: episode, muted: $muted, activePlayer: $activePlayer,
                              playingAllowed: scenePhase == .active && !choosingPlaylist && followError == nil) { progress in
                guard selection.episodes[index].id == episode.id,
                      autoAdvance, scenePhase == .active,
                      progress.finishedEpisode(expectedDurationMs: episode.durationMs, previous: nil) else { return }
                move(by: 1)
            }
            .id(episode.id)
            .frame(maxWidth: .infinity)
            .frame(height: scrolls ? stageHeight : nil)
            .ignoresSafeArea(.container, edges: .horizontal)
            .simultaneousGesture(verticalSwipe, including: scrolls ? .all : .none)
            VStack(spacing: 10) {
                channelActions(episode)
                VStack(spacing: 6) {
                    episodeCard(episode)
                    PodcastShortProgress(player: activePlayer)
                        .padding(.horizontal, 12)
                        .id(episode.id)
                }
            }
            .frame(width: chromeWidth)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: scrolls ? nil : .infinity)
    }

    private func channelActions(_ episode: SpotifyPodcastEpisode) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            if let show = episode.show {
                channelRow(show, fallbackArtwork: episode.artwork)
            } else {
                Spacer(minLength: 0)
            }

            VStack(spacing: 2) {
                Link(destination: episode.url) {
                    Image(systemName: "bubble.left").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Xem bình luận")

                ShareLink(item: episode.url) {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Chia sẻ tập")

                Menu {
                    Toggle("Tự chuyển khi hết video", isOn: $autoAdvance)
                    Button { openEpisode(episode) } label: { Label("Chi tiết tập", systemImage: "text.alignleft") }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Tùy chọn tập")
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
        }
    }

    private func header(_ title: String) -> some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "arrow.left").font(.headline).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Đóng Shorts")

            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)

            Button { muted.toggle() } label: {
                Image(systemName: muted ? "speaker.slash" : "speaker.wave.2")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(muted ? "Bật tiếng" : "Tắt tiếng")
        }
    }

    private func channelRow(_ show: SpotifyPodcastShow, fallbackArtwork: String?) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button { openShow(show) } label: {
                HStack(spacing: 10) {
                    AsyncArtworkView(urlString: show.artwork ?? fallbackArtwork, cornerRadius: 18, fallbackIcon: "mic")
                        .frame(width: 36, height: 36)
                        .clipShape(Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        if let count = show.followerCount {
                            Text("\(count.formatted()) người theo dõi").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            let followed = podcasts.isFollowing(show)
            Button { follow(show) } label: {
                Text(followed ? "Đang theo dõi" : "Theo dõi")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .foregroundStyle(.white)
                    .background {
                        Capsule().strokeBorder(.white, lineWidth: 1)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(podcasts.saving)
        }
    }

    private func episodeCard(_ episode: SpotifyPodcastEpisode) -> some View {
        HStack(spacing: 12) {
            Link(destination: episode.url) {
                HStack(spacing: 10) {
                    AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork ?? episode.show?.artwork,
                                     cornerRadius: 8, fallbackIcon: "play.rectangle")
                        .frame(width: 62, height: 44)
                        .clipped()
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(episode.title).font(.subheadline.weight(.semibold))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        let metadata = episodeMetadata(episode)
                        if !metadata.isEmpty {
                            Text(metadata).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
            .accessibilityHint("Mở tập đầy đủ")
            PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: podcasts, episode: episode, savedTint: .white) {
                choosingPlaylist = true
            }
        }
        .padding(12)
        .background(Color(hex: 0x24272A), in: RoundedRectangle(cornerRadius: 12))
    }

    private func episodeMetadata(_ episode: SpotifyPodcastEpisode) -> String {
        let minutes = episode.durationMs / 60_000
        let duration = minutes > 0 ? "\(minutes) phút" : (episode.durationMs > 0 ? "Dưới 1 phút" : "")
        let parts = episode.releaseDate.split(separator: "-")
        let date: String
        if parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) {
            date = "\(day) thg \(month), \(parts[0])"
        } else {
            date = episode.releaseDate
        }
        return [date, duration].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func follow(_ show: SpotifyPodcastShow) {
        guard podcasts.signedIn else { openShow(show); return }
        let following = !podcasts.isFollowing(show)
        Task {
            do { try await podcasts.setFollowing([show], following: following) }
            catch is CancellationError { return }
            catch { followError = SpotifyPodcastFollowRequest.errorMessage(for: error) }
        }
    }

    private func openShow(_ show: SpotifyPodcastShow) {
        dismiss()
        store.openPodcastShow(show)
    }

    private func openEpisode(_ episode: SpotifyPodcastEpisode) {
        dismiss()
        store.openPodcastEpisode(episode)
    }

    private func move(by step: Int) {
        let next = index + step
        guard !choosingPlaylist, followError == nil, selection.episodes.indices.contains(next) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            index = next
        }
    }
}

private struct PodcastShortCenteredLayout: Layout {
    let videoHeight: CGFloat
    let centerOffset: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let chromeProposal = ProposedViewSize(width: bounds.width, height: nil)
        let headerHeight = subviews[0].sizeThatFits(chromeProposal).height
        let footerHeight = subviews[2].sizeThatFits(chromeProposal).height
        let videoTop = bounds.minY + headerHeight + 14
        let videoBottom = bounds.maxY - footerHeight - 14
        let screenCenter = bounds.midY + centerOffset
        let availableHeight = max(0, videoBottom - videoTop)
        let centeredHeight = 2 * min(screenCenter - videoTop, videoBottom - screenCenter)
        let height = min(videoHeight, availableHeight, max(centeredHeight, 160))
        let center = max(videoTop + height / 2, min(screenCenter, videoBottom - height / 2))

        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: chromeProposal)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: center), anchor: .center,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
        subviews[2].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom, proposal: chromeProposal)
    }
}

private struct PodcastShortProgress: View {
    let player: AVPlayer?
    @GestureState private var showingTime = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let duration = podcastSeconds(player?.currentItem?.duration)
            let position = min(podcastSeconds(player?.currentTime()), duration)
            let fraction = duration > 0 ? position / duration : 0
            let elapsed = podcastTime(position)
            let total = duration > 0 ? podcastTime(duration) : "–:–"

            GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.17))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white)
                            .frame(width: geometry.size.width * fraction)
                    }
            }
            .frame(height: 2)
            .frame(height: 38, alignment: .top)
            .overlay(alignment: .top) {
                if showingTime {
                    HStack {
                        Text(elapsed)
                        Spacer()
                        Text(total)
                    }
                    .font(.caption.monospacedDigit())
                    .padding(.top, 7)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Tiến độ video")
            .accessibilityValue("\(elapsed) trên \(total)")
        }
        .contentShape(Rectangle())
        .gesture(LongPressGesture(minimumDuration: 0.35, maximumDistance: 16)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($showingTime) { gesture, state, _ in
                if case .second(true, _) = gesture { state = true }
            })
    }
}

private struct PodcastShortVideo: View {
    let podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    @Binding var muted: Bool
    @Binding var activePlayer: AVPlayer?
    let playingAllowed: Bool
    let onEnd: (PodcastPlaybackProgress) -> Void

    @State private var player = AVPlayer()
    @State private var item: AVPlayerItem?
    @State private var captionReceiver: PodcastPreviewCaptionReceiver?
    @State private var caption = ""
    @State private var loadAttempt = 0
    @State private var failed = false
    @State private var paused = false
    @State private var finished = false
    @State private var playbackPermitted = false

    var body: some View {
        Color.black
        .overlay {
            if let item {
                PodcastVideoSurface(player: player, gravity: .resizeAspect)
                    .accessibilityHidden(true)
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed, self.item === item { playbackFailed() }
                    }
                Button { togglePlayback() } label: {
                    Color.clear.overlay {
                        if paused || finished {
                            Image(systemName: finished ? "arrow.counterclockwise" : "play.fill")
                                .font(.title2).frame(width: 52, height: 52)
                                .background(.black.opacity(0.7), in: Circle())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(finished ? "Phát lại video" : paused ? "Phát video" : "Tạm dừng video")
            } else if failed {
                VStack(spacing: 6) {
                    Text("Video chưa khả dụng").font(.subheadline.weight(.semibold))
                    Button("Thử lại") { loadAttempt += 1 }.frame(minHeight: 44).foregroundStyle(.white)
                }
            } else {
                ProgressView().accessibilityLabel("Đang tải video")
            }
        }
        .overlay(alignment: .bottom) {
            PodcastCaptionOverlay(text: caption).padding(.horizontal, 10).padding(.bottom, 10)
                .allowsHitTesting(false)
        }
        .task(id: loadAttempt) { await loadVideo() }
        .onAppear {
            playbackPermitted = playingAllowed
            updatePlayback()
        }
        .onChange(of: muted) { player.isMuted = $0 }
        .onChange(of: playingAllowed) { allowed in
            playbackPermitted = allowed
            updatePlayback()
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime).receive(on: DispatchQueue.main)) { notification in
            guard let current = item, notification.object as? AVPlayerItem === current else { return }
            finished = true
            let duration = Int(podcastSeconds(current.duration) * 1_000)
            onEnd(.init(positionMs: duration, durationMs: duration, paused: true, buffering: false))
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime).receive(on: DispatchQueue.main)) { notification in
            guard let current = item, notification.object as? AVPlayerItem === current else { return }
            playbackFailed()
        }
        .onDisappear {
            playbackPermitted = false
            player.pause()
            player.replaceCurrentItem(with: nil)
            if activePlayer === player { activePlayer = nil }
            item = nil
            captionReceiver = nil
            caption = ""
        }
    }

    private func loadVideo() async {
        failed = false
        do {
            let url = try await podcasts.shortVideoURL(for: episode, refresh: loadAttempt > 0)
            let asset = AVURLAsset(url: url)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard !videoTracks.isEmpty else { throw URLError(.cannotDecodeContentData) }
            let item = AVPlayerItem(asset: asset)
            let captionText = $caption
            let receiver = PodcastPreviewCaptionReceiver { [weak player, weak item] text in
                guard let item, player?.currentItem === item else { return }
                captionText.wrappedValue = text
            }
            _ = receiver.attach(to: item)
            captionReceiver = receiver
            self.item = item
            player.isMuted = muted
            player.replaceCurrentItem(with: item)
            activePlayer = player
            updatePlayback()
        } catch {
            if !Task.isCancelled { playbackFailed() }
        }
    }

    private func playbackFailed() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if activePlayer === player { activePlayer = nil }
        item = nil
        captionReceiver = nil
        caption = ""
        failed = true
    }

    private func togglePlayback() {
        if finished {
            finished = false
            paused = false
            player.seek(to: .zero)
        } else {
            paused.toggle()
        }
        updatePlayback()
    }

    private func updatePlayback() {
        if playbackPermitted && !paused && !finished && item != nil { player.play() }
        else { player.pause() }
    }
}

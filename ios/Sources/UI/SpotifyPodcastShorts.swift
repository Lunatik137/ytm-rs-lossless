import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

struct PodcastShortsSelection: Identifiable {
    let id = UUID()
    let episodes: [SpotifyPodcastEpisode]
    let startingIndex: Int

    static func present(_ update: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, update)
    }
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
    enum Destination {
        case fullVideo(SpotifyPodcastEpisode)
        case details(SpotifyPodcastEpisode)
        case show(SpotifyPodcastShow)
    }

    let store: PlayerStore
    let selection: PodcastShortsSelection
    let onNavigate: ((Destination) -> Void)?
    @ObservedObject private var podcasts: SpotifyPodcastStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("podcastShortsAutoAdvance") private var autoAdvance = false
    @State private var index: Int
    @State private var choosingPlaylist = false
    @State private var openPlaylistAfterActions = false
    @State private var showingEpisodeActions = false
    @State private var followError: String?
    @State private var muted = false
    @State private var activePlayer: AVPlayer?
    @State private var embedProgress: PodcastPlaybackProgress?
    @State private var dragOffset: CGFloat = 0
    @State private var pageID: Int?
    @StateObject private var preloader = PodcastShortPreloader()

    init(store: PlayerStore, selection: PodcastShortsSelection, onNavigate: ((Destination) -> Void)? = nil) {
        self.store = store
        self.selection = selection
        self.onNavigate = onNavigate
        _podcasts = ObservedObject(wrappedValue: store.spotifyPodcasts)
        _index = State(initialValue: selection.startingIndex)
        _pageID = State(initialValue: selection.startingIndex)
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
                let pageHeight = max(geometry.size.height, 1)
                Group {
                    if scrolls {
                        ScrollView { content(episode, chromeWidth: chromeWidth, stageHeight: stageHeight,
                                             scrolls: true, centerOffset: centerOffset) }
                    } else if #available(iOS 17.0, *) {
                        ScrollView(.vertical) {
                            LazyVStack(spacing: 0) {
                                ForEach(selection.episodes.indices, id: \.self) { page in
                                    shortPage(page, chromeWidth: chromeWidth, stageHeight: stageHeight,
                                              centerOffset: centerOffset)
                                        .frame(width: geometry.size.width, height: pageHeight)
                                        .clipped()
                                        .id(page)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollIndicators(.hidden)
                        .contentMargins(.vertical, 0, for: .scrollContent)
                        .scrollTargetBehavior(.paging)
                        .scrollPosition(id: $pageID, anchor: .center)
                        // ScrollView can draw neighboring pages behind the status bar and home indicator.
                        .frame(width: geometry.size.width, height: pageHeight)
                        .clipped()
                        .onChange(of: pageID) { _, page in
                            guard let page, page != index, selection.episodes.indices.contains(page) else { return }
                            activate(page)
                        }
                    } else {
                        ZStack {
                            ForEach(max(0, index - 1)..<min(selection.episodes.count, index + 2), id: \.self) { page in
                                shortPage(page, chromeWidth: chromeWidth, stageHeight: stageHeight,
                                          centerOffset: centerOffset)
                                    .frame(width: geometry.size.width, height: pageHeight)
                                    .clipped()
                                    .offset(y: CGFloat(page - index) * pageHeight + dragOffset)
                            }
                        }
                        .frame(width: geometry.size.width, height: pageHeight)
                        .clipped()
                        .contentShape(Rectangle())
                        .simultaneousGesture(verticalSwipe(pageHeight: pageHeight))
                    }
                }
                .sheet(isPresented: $showingEpisodeActions, onDismiss: {
                    if openPlaylistAfterActions {
                        openPlaylistAfterActions = false
                        choosingPlaylist = true
                    }
                }) {
                    episodeActionsSheet(episode)
                }
                .sheet(isPresented: $choosingPlaylist) {
                    PodcastSaveSheet(store: store, episode: episode)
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
        .task(id: index, priority: .utility) {
            let nextIdx = index + 1
            if selection.episodes.indices.contains(nextIdx) {
                await preloader.preloadNext(episode: selection.episodes[nextIdx], podcasts: podcasts)
            }
            let next2Idx = index + 2
            if !Task.isCancelled, selection.episodes.indices.contains(next2Idx) {
                _ = try? await podcasts.shortVideoURL(for: selection.episodes[next2Idx])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            preloader.clear()
        }
        .onDisappear {
            preloader.clear()
        }
    }

    @ViewBuilder
    private func shortPage(_ page: Int, chromeWidth: CGFloat, stageHeight: CGFloat, centerOffset: CGFloat) -> some View {
        let episode = selection.episodes[page]
        if page == index {
            content(episode, chromeWidth: chromeWidth, stageHeight: stageHeight,
                    scrolls: false, centerOffset: centerOffset)
        } else {
            neighborPreview(episode, chromeWidth: chromeWidth, stageHeight: stageHeight,
                            centerOffset: centerOffset)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var snapAnimation: Animation? {
        reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.25, 1, duration: 0.27)
    }

    private func verticalSwipe(pageHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                guard !choosingPlaylist, !showingEpisodeActions, followError == nil else { return }
                let dy = value.translation.height
                guard abs(dy) > abs(value.translation.width) else { return }
                let available = selection.episodes.indices.contains(index + (dy < 0 ? 1 : -1))
                dragOffset = available ? min(pageHeight, max(-pageHeight, dy)) : dy * 0.18
            }
            .onEnded { value in
                let step = PodcastShortSwipe.step(vertical: value.translation.height, horizontal: value.translation.width,
                                                 projected: value.predictedEndTranslation.height, height: pageHeight)
                move(by: step)
            }
    }

    private func neighborPreview(_ episode: SpotifyPodcastEpisode, chromeWidth: CGFloat,
                                 stageHeight: CGFloat, centerOffset: CGFloat) -> some View {
        PodcastShortCenteredLayout(videoHeight: stageHeight, centerOffset: centerOffset) {
            header(episode.show?.title ?? episode.title).frame(width: chromeWidth)
            Color.black
                .overlay {
                    AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork ?? episode.show?.artwork,
                                     cornerRadius: 0, fallbackIcon: "video")
                }
                .clipped()
                .frame(maxWidth: .infinity)
                .ignoresSafeArea(.container, edges: .horizontal)
            VStack(spacing: 10) {
                channelActions(episode)
                VStack(spacing: 6) {
                    episodeCard(episode)
                    Capsule().fill(.white.opacity(0.25))
                        .frame(height: 2)
                        .frame(height: 14)
                        .frame(height: PodcastShortProgress.barHeight, alignment: .top)
                        .padding(.horizontal, 12)
                }
            }
            .frame(width: chromeWidth)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(_ episode: SpotifyPodcastEpisode, chromeWidth: CGFloat, stageHeight: CGFloat,
                         scrolls: Bool, centerOffset: CGFloat) -> some View {
        let layout = scrolls ? AnyLayout(VStackLayout(spacing: 14))
            : AnyLayout(PodcastShortCenteredLayout(videoHeight: stageHeight, centerOffset: centerOffset))
        return layout {
            header(episode.show?.title ?? episode.title).frame(width: chromeWidth)
            PodcastShortVideo(podcasts: podcasts, episode: episode, muted: $muted,
                              activePlayer: $activePlayer, embedProgress: $embedProgress,
                              playingAllowed: !choosingPlaylist && !showingEpisodeActions && followError == nil,
                              showsCaptions: false,
                              preloader: preloader) { progress in
                guard selection.episodes[index].id == episode.id,
                      autoAdvance, scenePhase == .active,
                      progress.finishedEpisode(expectedDurationMs: episode.durationMs, previous: nil) else { return }
                move(by: 1)
            }
            .id(episode.id)
            .frame(maxWidth: .infinity)
            .frame(height: scrolls ? stageHeight : nil)
            .ignoresSafeArea(.container, edges: .horizontal)
            .simultaneousGesture(verticalSwipe(pageHeight: max(stageHeight * 2, 500)), including: scrolls ? .all : .none)
            VStack(spacing: 10) {
                channelActions(episode)
                VStack(spacing: 6) {
                    episodeCard(episode)
                    PodcastShortProgress(player: activePlayer, embedProgress: embedProgress)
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
                SpotifyShareButton(url: episode.url, title: episode.title) {
                    AnimatedShareOutSquareIcon(size: 21, lineWidth: 1.95)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Chia sẻ tập")

                Menu {
                    Toggle("Tự chuyển khi hết video", isOn: $autoAdvance)
                    Button {
                        store.spotifyPodcasts.enqueuePlaybackEpisode(episode)
                    } label: {
                        Label("Thêm vào danh sách chờ", systemImage: "text.badge.plus")
                    }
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
            Button { openFullVideo(episode) } label: {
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
                .contentShape(Rectangle())
            }
            .accessibilityHint("Phát video podcast đầy đủ")
            PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: podcasts, episode: episode, savedTint: .white) {
                showingEpisodeActions = true
            }
        }
        .padding(12)
        .background(Color(hex: 0x24272A), in: RoundedRectangle(cornerRadius: 12))
    }

    private func episodeActionsSheet(_ episode: SpotifyPodcastEpisode) -> some View {
        PlaylistActionSheet {
            HStack(spacing: 12) {
                AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 9, fallbackIcon: "mic")
                    .frame(width: 54, height: 54)
                VStack(alignment: .leading, spacing: 5) {
                    Text(episode.title).font(.headline).accessibilityAddTraits(.isHeader)
                    if let show = episode.show {
                        Text(show.title).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            SpotifyShareButton(url: episode.url, title: episode.title) {
                PlaylistActionLabel(title: "Chia sẻ liên kết", icon: "square.and.arrow.up", animated: true)
            }
            .buttonStyle(.plain)
            PlaylistActionRow(title: "Phát tập đầy đủ", icon: "play.rectangle") {
                showingEpisodeActions = false
                openFullVideo(episode)
            }
            let inQueue = store.spotifyPodcasts.playbackQueue.upcoming.contains { $0.id == episode.id }
            PlaylistActionRow(
                title: inQueue ? "Đã có trong danh sách chờ" : "Thêm vào danh sách chờ",
                icon: inQueue ? "checkmark.circle" : "text.badge.plus"
            ) {
                store.spotifyPodcasts.enqueuePlaybackEpisode(episode)
                showingEpisodeActions = false
            }
            PlaylistActionRow(title: "Thêm vào danh sách phát", icon: "plus.circle") {
                openPlaylistAfterActions = true
                showingEpisodeActions = false
            }
            ForEach(store.spotifyPersonalLibrary.frequentPlaylists()) { playlist in
                PlaylistActionRow(title: playlist.title, subtitle: playlist.contains(episode) ? "Đã thêm" : "Thêm nhanh",
                                  icon: playlist.contains(episode) ? "checkmark.circle" : "music.note.list") {
                    do {
                        if !playlist.contains(episode) {
                            try store.spotifyPersonalLibrary.toggleEpisode(episode, in: playlist.id)
                        }
                        showingEpisodeActions = false
                    } catch {
                        showingEpisodeActions = false
                        followError = "Không thể thêm tập vào danh sách phát."
                    }
                }
            }
            if let show = episode.show {
                PlaylistActionRow(title: "Xem chương trình", icon: "mic") {
                    showingEpisodeActions = false
                    openShow(show)
                }
            }
            PlaylistActionRow(title: "Chi tiết tập", icon: "text.alignleft") {
                showingEpisodeActions = false
                openEpisode(episode)
            }
        }
    }

    private func openFullVideo(_ episode: SpotifyPodcastEpisode) {
        if let onNavigate { onNavigate(.fullVideo(episode)); return }
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            store.playPodcast(episode)
        }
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
        if let onNavigate { onNavigate(.show(show)); return }
        dismiss()
        store.openPodcastShow(show)
    }

    private func openEpisode(_ episode: SpotifyPodcastEpisode) {
        if let onNavigate { onNavigate(.details(episode)); return }
        dismiss()
        store.openPodcastEpisode(episode)
    }

    private func activate(_ page: Int) {
        activePlayer?.pause()
        activePlayer = nil
        embedProgress = nil
        index = page
    }

    private func move(by step: Int) {
        let next = index + step
        guard step != 0, !choosingPlaylist, !showingEpisodeActions, followError == nil,
              selection.episodes.indices.contains(next) else {
            withAnimation(snapAnimation) { dragOffset = 0 }
            return
        }
        withAnimation(snapAnimation) {
            dragOffset = 0
            pageID = next
            activate(next)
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
    static let barHeight: CGFloat = 38
    let player: AVPlayer?
    let embedProgress: PodcastPlaybackProgress?
    @GestureState private var showingTime = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let playerDuration = podcastSeconds(player?.currentItem?.duration)
            let duration = playerDuration > 0 ? playerDuration : Double(embedProgress?.durationMs ?? 0) / 1_000
            let rawPos = playerDuration > 0 ? podcastSeconds(player?.currentTime()) : Double(embedProgress?.positionMs ?? 0) / 1_000
            let position = duration > 0 ? min(rawPos, duration) : 0
            let fraction = duration > 0 ? position / duration : 0
            let elapsed = podcastTime(position)
            let total = duration > 0 ? podcastTime(duration) : "–:–"

            GeometryReader { geometry in
                let width = geometry.size.width * CGFloat(min(1, max(0, fraction)))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white).frame(width: width)
                    if showingTime {
                        Circle().fill(.white)
                            .frame(width: 13, height: 13)
                            .offset(x: width - 6.5)
                    }
                }
                .frame(height: showingTime ? 5 : 2)
                .frame(height: 14)
            }
            .frame(height: Self.barHeight)
            .overlay(alignment: .bottom) {
                if showingTime {
                    Text("\(elapsed)/\(total)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: showingTime)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Tiến độ video")
            .accessibilityValue("\(elapsed) trên \(total)")
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .updating($showingTime) { _, state, _ in state = true })
    }
}

struct PodcastShortVideo: View {
    let podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    @Binding var muted: Bool
    @Binding var activePlayer: AVPlayer?
    @Binding var embedProgress: PodcastPlaybackProgress?
    let playingAllowed: Bool
    var showsCaptions: Bool = true
    var allowTapToPause: Bool = true
    var preloader: PodcastShortPreloader? = nil
    let onEnd: (PodcastPlaybackProgress) -> Void

    @State private var player = AVPlayer()
    @State private var item: AVPlayerItem?
    @State private var captionReceiver: PodcastPreviewCaptionReceiver?
    @State private var caption = ""
    @State private var lines: [PodcastPreviewCue] = []

    private var captionID: String? {
        guard playingAllowed else { return nil }
        if useVideoEmbed { return episode.id }
        return item.map { String(describing: ObjectIdentifier($0)) }
    }
    @State private var loadAttempt = 0
    @State private var useVideoEmbed = false
    @StateObject private var embedControls = PodcastEmbedControls()
    @State private var failed = false
    @State private var paused = false
    @State private var finished = false
    @State private var playbackPermitted = false
    @State private var interaction = 0
    @State private var showPiP = true
    @State private var feedback: String?

    var body: some View {
        Color.black
        .overlay {
            if let item {
                PodcastVideoSurface(player: player, gravity: .resizeAspect, allowsPictureInPicture: playingAllowed)
                    .accessibilityHidden(true)
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed, self.item === item { fallbackToEmbedOrFail() }
                    }
            } else if useVideoEmbed {
                ZStack {
                    SpotifyPodcastEmbed(episode: episode, preferVideo: true,
                                        playingAllowed: playingAllowed, autoplayOnLoad: true, allowsPictureInPicture: true,
                                        muted: muted, controls: embedControls, onCaptions: { embedded in
                        guard playbackPermitted else { return }
                        podcasts.cacheTranscript(embedded, for: episode.id)
                        lines = TranscriptQuality.choose(embedded, over: lines, duration: Double(episode.durationMs) / 1000)
                    }) { update in
                        guard playbackPermitted else { return }
                        embedProgress = update
                        onEnd(update)
                    }
                    .opacity(embedControls.readyVideoMode == true ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                    if embedControls.readyVideoMode != true {
                        ZStack {
                            Color.black
                            if let art = episode.videoArtwork ?? episode.artwork {
                                AsyncArtworkView(urlString: art, cornerRadius: 0, fallbackIcon: "video")
                                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                    .frame(maxWidth: .infinity)
                                    .clipped()
                                    .opacity(0.45)
                            }
                            if embedControls.videoFailed {
                                Label("Chạm để thử lại", systemImage: "arrow.clockwise")
                                    .padding(10).background(.black.opacity(0.7), in: Capsule())
                            } else {
                                ProgressView().tint(.white).accessibilityLabel("Đang tải video")
                            }
                        }
                        .allowsHitTesting(false)
                    }
                }
            } else if failed {
                VStack(spacing: 6) {
                    Text("Video chưa khả dụng").font(.subheadline.weight(.semibold))
                    Button("Thử lại") { loadAttempt += 1 }.frame(minHeight: 44).foregroundStyle(.white)
                }
            } else {
                ZStack {
                    Color.black
                    AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork ?? episode.show?.artwork,
                                     cornerRadius: 0, fallbackIcon: "video")
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .opacity(0.45)
                    ProgressView().tint(.white).accessibilityLabel("Đang tải video")
                }
            }
        }
        .overlay {
            if allowTapToPause && (item != nil || useVideoEmbed) {
                let resume = useVideoEmbed ? (embedProgress?.paused ?? true) : paused || finished
                Button {
                    guard playbackPermitted else { return }
                    if useVideoEmbed && embedControls.videoFailed { embedControls.retryVideo(); return }
                    guard !useVideoEmbed || embedControls.readyVideoMode == true else { return }
                    interaction &+= 1
                    showPiP = true
                    feedback = resume ? "play.fill" : "pause.fill"
                    if useVideoEmbed { embedControls.setPlaying(resume) }
                    else { togglePlayback() }
                } label: {
                    Color.clear.contentShape(Rectangle()).overlay {
                        if let feedback {
                            Image(systemName: feedback).font(.title.bold()).foregroundStyle(.white).shadow(radius: 4)
                        }
                    }
                }
                .accessibilityLabel(embedControls.videoFailed ? "Thử lại" : resume ? "Phát video" : "Tạm dừng video")
                .task(id: interaction) {
                    do {
                        try await Task.sleep(for: .milliseconds(450))
                        feedback = nil
                        try await Task.sleep(for: .milliseconds(2550))
                        showPiP = false
                    } catch {}
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if useVideoEmbed && showPiP && AVPictureInPictureController.isPictureInPictureSupported() {
                Button { embedControls.requestPictureInPicture(manual: true) } label: {
                    Image(systemName: "pip.enter").frame(width: 44, height: 44).foregroundStyle(.white).shadow(radius: 3)
                }
                .accessibilityLabel("Hình trong hình")
            }
        }
        .overlay(alignment: .bottom) {
            if showsCaptions && playingAllowed && !embedControls.intermission {
                TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                    let time = useVideoEmbed ? Double(embedProgress?.positionMs ?? 0) / 1000 : podcastSeconds(player.currentTime())
                    PodcastCaptionOverlay(text: caption.isEmpty ? PodcastPreviewCue.text(at: time, in: lines) : caption)
                        .padding(.horizontal, 10).padding(.bottom, 10)
                        .allowsHitTesting(false)
                }
            }
        }
        .task(id: captionID) {
            lines = []
            guard showsCaptions, playingAllowed, useVideoEmbed || item != nil else { return }
            let asset = item?.asset as? AVURLAsset
            if !useVideoEmbed && asset == nil { return }
            let result = await podcasts.fetchTranscript(for: episode, playingPreview: useVideoEmbed ? nil : asset?.url, asset: asset) { partial in
                guard !Task.isCancelled else { return }
                lines = useVideoEmbed
                    ? TranscriptQuality.choose(lines, over: partial, duration: Double(episode.durationMs) / 1000)
                    : partial
            }
            guard !Task.isCancelled else { return }
            lines = TranscriptQuality.choose(lines, over: result.cues, duration: Double(episode.durationMs) / 1000)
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
            fallbackToEmbedOrFail()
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
        useVideoEmbed = false
        embedProgress = nil
        do {
            let item: AVPlayerItem
            if loadAttempt == 0, let preloaded = preloader?.takePreloadedPlayer(for: episode.id) {
                player.pause()
                player.replaceCurrentItem(with: nil)
                player = preloaded.player
                item = preloaded.item
            } else {
                let url = try await podcasts.shortVideoURL(for: episode, refresh: loadAttempt > 0)
                try Task.checkCancellation()
                item = PodcastShortPreloader.makeItem(url: url, bufferDuration: 2.0)
                player.automaticallyWaitsToMinimizeStalling = false
                player.replaceCurrentItem(with: item)
            }
            if showsCaptions {
                let captionText = $caption
                let receiver = PodcastPreviewCaptionReceiver { [weak player, weak item] text in
                    guard let item, player?.currentItem === item else { return }
                    captionText.wrappedValue = text
                }
                _ = receiver.attach(to: item)
                captionReceiver = receiver
            } else {
                captionReceiver = nil
            }
            self.item = item
            player.isMuted = muted
            activePlayer = player
            updatePlayback()
        } catch {
            if !Task.isCancelled { fallbackToEmbedOrFail() }
        }
    }

    private func fallbackToEmbedOrFail() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if activePlayer === player { activePlayer = nil }
        item = nil
        captionReceiver = nil
        caption = ""
        if SpotifyPodcastPayload.id(episode.id, type: "episode") == episode.id {
            useVideoEmbed = true
        } else {
            failed = true
        }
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

/// Pre-buffers at most ONE upcoming Short video (`index + 1`) on its own dedicated `AVPlayer`
/// and hands off the ENTIRE `(AVPlayer, AVPlayerItem)` pair — never re-attaching an `AVPlayerItem`
/// to a second `AVPlayer` (which throws `NSInvalidArgumentException` in AVFoundation).
@MainActor
final class PodcastShortPreloader: ObservableObject {
    private var warmupPlayer: AVPlayer?
    private var preloadedEpisodeID: String?
    private var preloadedItem: AVPlayerItem?

    static func makeItem(url: URL, bufferDuration: TimeInterval) -> AVPlayerItem {
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
            ]
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = bufferDuration
        return item
    }

    func preloadNext(episode: SpotifyPodcastEpisode, podcasts: SpotifyPodcastStore) async {
        guard preloadedEpisodeID != episode.id else { return }
        guard let url = try? await podcasts.shortVideoURL(for: episode, refresh: false),
              !Task.isCancelled else { return }
        // Release any previous unused preloaded player before creating a fresh one
        clear()
        let item = Self.makeItem(url: url, bufferDuration: 3.0)
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = false
        p.pause()
        preloadedEpisodeID = episode.id
        preloadedItem = item
        warmupPlayer = p
    }

    func takePreloadedPlayer(for episodeID: String) -> (player: AVPlayer, item: AVPlayerItem)? {
        guard preloadedEpisodeID == episodeID, let p = warmupPlayer, let item = preloadedItem else { return nil }
        preloadedEpisodeID = nil
        preloadedItem = nil
        warmupPlayer = nil
        return (p, item)
    }

    func clear() {
        warmupPlayer?.pause()
        warmupPlayer?.replaceCurrentItem(with: nil)
        warmupPlayer = nil
        preloadedEpisodeID = nil
        preloadedItem = nil
    }
}

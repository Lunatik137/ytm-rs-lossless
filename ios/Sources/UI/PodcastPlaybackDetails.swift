import AVFoundation
import SwiftUI

@MainActor
final class PodcastPlaybackTranscript: ObservableObject {
    @Published var requested = false
    @Published private(set) var loading = false
    @Published private(set) var cues: [PodcastPreviewCue] = []
    @Published private(set) var sourceLabel = ""
    private var loadedEpisodeID: String?

    func load(for episode: SpotifyPodcastEpisode, podcasts: SpotifyPodcastStore,
              previewURL: URL? = nil, force: Bool = false) async {
        if !force && loadedEpisodeID == episode.id && (!cues.isEmpty || loading) { return }
        loadedEpisodeID = episode.id
        loading = true
        defer { loading = false }

        let fetched = await podcasts.fetchTranscript(for: episode) { partial in
            guard !Task.isCancelled, self.loadedEpisodeID == episode.id else { return }
            self.cues = partial
            self.sourceLabel = "Nhận diện giọng nói (Xem trước)"
        }
        guard !Task.isCancelled else { return }
        if !fetched.cues.isEmpty {
            cues = fetched.cues
            sourceLabel = fetched.source
            return
        }
        if let previewURL {
            do {
                let result = try await PodcastPreviewTranscription.cues(for: AVURLAsset(url: previewURL), episodeTitle: episode.title) {
                    self.cues = $0
                    self.sourceLabel = "Nhận diện giọng nói"
                }
                if !Task.isCancelled {
                    cues = result
                    sourceLabel = result.isEmpty ? "" : "Nhận diện giọng nói"
                }
            } catch {
                if !Task.isCancelled { cues = []; sourceLabel = "" }
            }
        } else {
            cues = []
            sourceLabel = ""
        }
    }

    func generate(for url: URL, title: String) async {
        loading = true
        defer { loading = false }
        do {
            let result = try await PodcastPreviewTranscription.cues(for: AVURLAsset(url: url), episodeTitle: title) {
                self.cues = $0
                self.sourceLabel = "Nhận diện giọng nói"
            }
            if !Task.isCancelled {
                cues = result
                sourceLabel = result.isEmpty ? "" : "Nhận diện giọng nói"
            }
        } catch {
            if !Task.isCancelled { cues = []; sourceLabel = "" }
        }
    }
}

struct PodcastPlaybackDetails: View {
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    @ObservedObject var transcript: PodcastPlaybackTranscript
    let caption: String
    let canGenerateTranscript: Bool
    let onSave: () -> Void
    let onTranscript: () -> Void
    let onShorts: (PodcastShortsSelection) -> Void

    @State private var showDetails: SpotifyPodcastShow?
    @State private var showFullDescription = false
    @State private var followError: String?

    var body: some View {
        VStack(spacing: 14) {
            PodcastCommentsCard(episode: episode)
            if let show = showDetails ?? episode.show { aboutShow(show) }
            aboutEpisode
            if !related.isEmpty { relatedEpisodes }
            readAlong
        }
        .task {
            if podcasts.feed == nil { await podcasts.refreshFeed(force: false) }
        }
        .task(id: episode.show?.id) {
            guard let show = episode.show else { return }
            async let details = try? podcasts.showDetails(show)
            async let refresh: Void = podcasts.refreshFollowing(force: false)
            let fetched = await details
            if !Task.isCancelled { showDetails = fetched }
            await refresh
        }
        .alert("Theo dõi podcast", isPresented: Binding(get: { followError != nil }, set: { if !$0 { followError = nil } })) {
            Button("Đóng", role: .cancel) {}
        } message: {
            Text(followError ?? "")
        }
    }

    private var related: [SpotifyPodcastEpisode] {
        podcasts.playbackQueue.relatedShorts(currentID: episode.id, recommendations: podcasts.feed?.recommendedShorts ?? [])
    }

    private func aboutShow(_ show: SpotifyPodcastShow) -> some View {
        PodcastDetailCard(title: "Giới thiệu về podcast") {
            HStack(spacing: 10) {
                Link(destination: show.url) {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: show.artwork, cornerRadius: 10, fallbackIcon: "mic")
                            .frame(width: 46, height: 46)
                            .accessibilityHidden(true)
                        Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if podcasts.signedIn {
                    let followed = podcasts.isFollowing(show)
                    Button {
                        Task {
                            do { try await podcasts.setFollowing([show], following: !followed) }
                            catch is CancellationError {}
                            catch { followError = SpotifyPodcastFollowRequest.errorMessage(for: error) }
                        }
                    } label: {
                        followLabel(followed ? "Đang theo dõi" : "Theo dõi", followed: followed)
                    }
                    .disabled(podcasts.saving)
                } else {
                    Link(destination: show.url) {
                        followLabel("Theo dõi", followed: false)
                    }
                    .accessibilityHint("Mở trên Spotify")
                }
            }
            let summary = show.description.isEmpty ? show.publisher : show.description
            if !summary.isEmpty {
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(4)
            }
        }
    }

    private func followLabel(_ title: String, followed: Bool) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(followed ? Color.white : .clear, in: Capsule())
            .foregroundStyle(followed ? .black : .white)
            .overlay { Capsule().strokeBorder(.white.opacity(0.55)) }
    }

    private var aboutEpisode: some View {
        PodcastDetailCard(title: "Giới thiệu về tập") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(episode.title).font(.subheadline.weight(.semibold))
                    if !episode.releaseDate.isEmpty {
                        Text(episode.releaseDate).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button(action: onSave) {
                    Image(systemName: "plus.circle").font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Lưu tập")
            }
            if !episode.description.isEmpty {
                Text(episode.description).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(showFullDescription ? nil : 4)
                Button(showFullDescription ? "Thu gọn" : "Xem thêm") { showFullDescription.toggle() }
                    .font(.caption.bold()).frame(minHeight: 44)
            }
        }
    }

    private var relatedEpisodes: some View {
        let videos = related
        return PodcastDetailCard(title: "Khám phá các tập liên quan") {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(Array(videos.enumerated()), id: \.element.id) { index, item in
                        Button {
                            onShorts(PodcastShortsSelection(episodes: videos, startingIndex: index))
                        } label: {
                            PodcastShortTile(episode: item, showVideoIcon: true)
                        }
                        .accessibilityHint("Mở Shorts")
                    }
                }
            }
        }
    }

    private var readAlong: some View {
        PodcastDetailCard(title: "Đọc theo") {
            Button(action: onTranscript) {
                HStack(alignment: .top, spacing: 12) {
                    if !caption.isEmpty {
                        Text(caption).font(.body.weight(.semibold)).lineLimit(3)
                    } else if !transcript.cues.isEmpty {
                        Text(transcript.cues.prefix(2).map(\.text).joined(separator: "\n"))
                            .font(.body.weight(.semibold)).lineLimit(3)
                    } else {
                        Text(canGenerateTranscript ? "Mở lời podcast của bản xem trước" : "Xem bản chép lời trên Spotify")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.subheadline)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Mở tab Lời podcast")
        }
    }
}

private struct PodcastDetailCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: 0x222222), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct PodcastTranscriptPage: View {
    let episode: SpotifyPodcastEpisode
    @ObservedObject var podcasts: SpotifyPodcastStore
    @ObservedObject var state: PodcastPlaybackTranscript
    let settings: AppSettings
    let caption: String
    let position: Double
    let seek: (Double) -> Void
    let canGenerate: Bool
    var previewURL: URL? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var userScrolledAway = false

    private var accent: Color { AppColors.spotifyGreen }

    var body: some View {
        let activeIdx = state.cues.lastIndex { $0.start <= position && position < $0.end } ?? -1
        let textScale = CGFloat(settings.lyricsTextScale)
        let alignment: Alignment = settings.lyricsCentered ? .center : .leading
        let scaleAnchor: UnitPoint = settings.lyricsCentered ? .center : .leading
        let textAlign: TextAlignment = settings.lyricsCentered ? .center : .leading

        VStack(spacing: 0) {
            HStack {
                Text(state.sourceLabel.isEmpty ? "Lời podcast" : state.sourceLabel)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer()
                if state.loading {
                    HStack(spacing: 6) {
                        ProgressView().tint(accent).scaleEffect(0.75)
                        Text("Đang tải…")
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.textSecondary)
                    }
                } else {
                    Button {
                        Task { await state.load(for: episode, podcasts: podcasts, previewURL: previewURL, force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(AppColors.textSecondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tải lại lời podcast")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 4)

            if !state.cues.isEmpty {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: settings.lyricsCentered ? .center : .leading, spacing: 14) {
                                Color.clear.frame(height: 56)
                                ForEach(Array(state.cues.enumerated()), id: \.offset) { idx, cue in
                                    let isActive = idx == activeIdx
                                    let dist = activeIdx >= 0 ? abs(idx - activeIdx) : 0
                                    let lineOpacity: Double = {
                                        if isActive { return 1.0 }
                                        if !settings.lyricsDimDistant || activeIdx < 0 { return 0.72 }
                                        switch dist {
                                        case 0: return 1.0
                                        case 1: return 0.72
                                        case 2: return 0.56
                                        case 3: return 0.42
                                        case 4: return 0.30
                                        default: return 0.22
                                        }
                                    }()
                                    let blurRadius: CGFloat = {
                                        if isActive || !settings.lyricsBlurDistant || activeIdx < 0 || dist <= 1 { return 0 }
                                        return min(CGFloat(dist - 1) * 0.9, 3.2)
                                    }()

                                    Text(cue.text)
                                        .font(.system(
                                            size: (isActive ? 23 : 21) * textScale,
                                            weight: isActive ? .bold : (settings.lyricsBold ? .semibold : .medium)
                                        ))
                                        .foregroundColor(.white.opacity(isActive ? 1.0 : (activeIdx > idx ? 0.54 : 0.68)))
                                        .multilineTextAlignment(textAlign)
                                        .shadow(color: isActive && settings.lyricsGlow ? accent.opacity(0.45) : .clear, radius: 10)
                                        .frame(maxWidth: .infinity, alignment: alignment)
                                        .scaleEffect(isActive ? 1.0 : 0.92, anchor: scaleAnchor)
                                        .opacity(lineOpacity)
                                        .blur(radius: blurRadius)
                                        .padding(.vertical, 2)
                                        .id(idx)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            userScrolledAway = false
                                            seek(cue.start)
                                        }
                                }
                                Color.clear.frame(height: 110)
                            }
                            .padding(.horizontal, 20)
                        }
                        .simultaneousGesture(
                            DragGesture().onChanged { swipe in
                                let drag = swipe.translation
                                if !userScrolledAway && abs(drag.height) > abs(drag.width) * 1.2 {
                                    userScrolledAway = true
                                }
                            }
                        )
                        .onChange(of: activeIdx) { newIdx in
                            guard !userScrolledAway, newIdx >= 0 else { return }
                            withAnimation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.88)) {
                                proxy.scrollTo(newIdx, anchor: .center)
                            }
                        }
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .black, location: 0.08),
                                    .init(color: .black, location: 0.88),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        if userScrolledAway && activeIdx >= 0 {
                            Button {
                                userScrolledAway = false
                                withAnimation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.88)) {
                                    proxy.scrollTo(activeIdx, anchor: .center)
                                }
                            } label: {
                                Label("Đồng bộ lại", systemImage: "scope")
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(accent.opacity(0.94)))
                                    .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
                            }
                            .padding(.bottom, 12)
                        }
                    }
                }
            } else if !caption.isEmpty {
                ScrollView(showsIndicators: false) {
                    Text(caption)
                        .font(.system(size: 20 * textScale, weight: settings.lyricsBold ? .semibold : .regular))
                        .foregroundColor(.white.opacity(0.9))
                        .multilineTextAlignment(textAlign)
                        .frame(maxWidth: .infinity, alignment: alignment)
                        .padding(24)
                }
            } else if state.loading {
                VStack(spacing: 14) {
                    ProgressView().tint(accent)
                    Text("Đang tìm lời podcast…")
                        .font(.system(size: 15))
                        .foregroundColor(AppColors.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        Image(systemName: "text.quote")
                            .font(.system(size: 40))
                            .foregroundColor(AppColors.textSecondary.opacity(0.6))
                        Text("Chưa có lời cho tập podcast này")
                            .font(.system(size: 15))
                            .foregroundColor(AppColors.textSecondary)
                        HStack(spacing: 12) {
                            Button {
                                Task { await state.load(for: episode, podcasts: podcasts, previewURL: previewURL, force: true) }
                            } label: {
                                Label("Thử lại", systemImage: "arrow.clockwise")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                            }
                            Link(destination: episode.url) {
                                Label("Mở trên Spotify", systemImage: "arrow.up.right")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                            }
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                    .padding(.horizontal, 24)
                }
            }
        }
        .task(id: episode.id) {
            await state.load(for: episode, podcasts: podcasts, previewURL: previewURL)
        }
    }
}

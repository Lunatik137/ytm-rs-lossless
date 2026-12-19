import AVFoundation
import SwiftUI

@MainActor
final class PodcastPlaybackTranscript: ObservableObject {
    @Published var requested = false
    @Published private(set) var loading = false
    @Published private(set) var cues: [PodcastPreviewCue] = []

    func generate(for url: URL, title: String) async {
        loading = true
        defer { loading = false }
        do {
            let result = try await PodcastPreviewTranscription.cues(for: AVURLAsset(url: url), episodeTitle: title) {
                self.cues = $0
            }
            if !Task.isCancelled { cues = result }
        } catch {
            if !Task.isCancelled { cues = [] }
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
    let onEpisode: (SpotifyPodcastEpisode) -> Void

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
        var ids: Set<String> = [episode.id]
        let queue = podcasts.playbackQueue.upcoming
        let recommendations = podcasts.feed?.recommendedShorts ?? []
        let related = Array(queue.prefix(3)) + recommendations + Array(queue.dropFirst(3))
        return Array(related.lazy.filter { ids.insert($0.id).inserted }.prefix(8))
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
        PodcastDetailCard(title: "Khám phá các tập liên quan") {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(related) { item in
                        Button { onEpisode(item) } label: {
                            PodcastShortTile(episode: item, showVideoIcon: item.hasVideo)
                        }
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
    @ObservedObject var state: PodcastPlaybackTranscript
    let caption: String
    let position: Double
    let seek: (Double) -> Void
    let canGenerate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = state.cues.lastIndex { $0.start <= position && position < $0.end }
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Lời podcast").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if !state.cues.isEmpty {
                        Text("Bản xem trước").font(.caption).foregroundStyle(.secondary)
                        ForEach(Array(state.cues.enumerated()), id: \.offset) { index, cue in
                            Button { seek(cue.start) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(podcastTime(cue.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(cue.text)
                                        .font(.title3.weight(active == index ? .bold : .medium))
                                        .foregroundStyle(active == index ? .white : .secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .id(index)
                        }
                    } else if !caption.isEmpty {
                        Text(caption).font(.title3.weight(.semibold))
                    } else if state.loading {
                        ProgressView("Đang tạo lời podcast…")
                    } else if canGenerate && !state.requested {
                        Button { state.requested = true } label: {
                            Label("Tạo lời cho bản xem trước", systemImage: "text.quote")
                                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                        }
                    } else {
                        Text(canGenerate ? "Chưa có lời cho bản xem trước này." : "Bản chép lời của tập đầy đủ có thể xem trên Spotify khi có sẵn.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Link(destination: episode.url) {
                            Label("Mở tập trên Spotify", systemImage: "arrow.up.right")
                                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                        }
                    }
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: active) { index in
                guard let index else { return }
                if reduceMotion { reader.scrollTo(index, anchor: .center) }
                else { withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(index, anchor: .center) } }
            }
        }
    }
}

import AVFoundation
import SwiftUI

@MainActor
final class PodcastPlaybackTranscript: ObservableObject {
    @Published private(set) var loading = false
    @Published private(set) var recognizing = false
    private(set) var display = PodcastTranscriptDisplay()
    @Published private(set) var cues: [PodcastPreviewCue] = [] {
        didSet {
            display = PodcastTranscriptDisplay(cues)
            lyrics = LyricsResponse(lines: display.lines)
            translatedBlocks.removeAll()
            revision += 1
        }
    }
    @Published private(set) var lyrics = LyricsResponse()
    private(set) var revision = 0
    private var translatedBlocks = Set<Int>()

    func translate(block: Int, using engine: LyricsEngine) async {
        let generation = revision
        for index in [block, block + 1, block - 1] where index >= 0 {
            let start = index * 6
            guard start < lyrics.lines.count, !translatedBlocks.contains(index) else { continue }
            let range = start..<min(start + 6, lyrics.lines.count)
            let lines = await engine.translateLines(Array(lyrics.lines[range]), targetLang: "vi")
            guard !Task.isCancelled, generation == revision else { return }
            lyrics.lines.replaceSubrange(range, with: lines)
            translatedBlocks.insert(index)
        }
    }

    @Published private(set) var paragraphs: [String] = []
    @Published private(set) var failure: String?
    @Published private(set) var alignment = TranscriptAlignment()
    private var speechCache: (PodcastTranscriptDisk, String)?
    private var speechLines: [PodcastPreviewCue] = []
    private var publisherURL: URL?
    private var publisherAsset: AVURLAsset?
    private var loadedEpisodeID: String?
    private(set) var usingSpeech = false
    var hasPublisherAudio: Bool { publisherURL != nil }

    var needsSpokenText: Bool {
        paragraphs.isEmpty || (paragraphs.count <= 10 && paragraphs.joined().count < 600)
    }

    func canSync(_ id: String) -> Bool {
        loadedEpisodeID == id && !loading
    }

    func missingSpeech(at position: Double) -> Bool {
        !usingSpeech && !cues.isEmpty && TranscriptQuality.hasGap(cues, at: correctedTime(position))
    }

    func recognize(_ episode: SpotifyPodcastEpisode, at position: Double, controls: PodcastEmbedControls?) async {
        let request = generation
        if usingSpeech, let active = PodcastPreviewCue.active(at: position, in: cues),
           active.end > position + 1 {
            checkAfter = active.end
            return
        }
        recognizing = true
        defer { if generation == request { recognizing = false } }
        var sample: (Double, [PodcastPreviewCue])? = nil
        if (usingSpeech || cues.isEmpty), let publisherURL, position.isFinite, position >= 0 {
            let totalSec = Double(episode.durationMs) / 1000
            let duration = min(30, max(0, totalSec - position))
            if duration > 0 {
                // Fast path: direct HTTP Range byte-slice -> Groq Whisper (works on extensionless MP3 CDNs like Barstool/Spreaker/Podtrac)
                let directLines = await PodcastPreviewTranscription.transcribePublisherSlice(
                    url: publisherURL,
                    totalDuration: totalSec,
                    start: position,
                    length: duration,
                    episodeTitle: episode.title
                )
                guard !Task.isCancelled, request == generation else { return }
                if !directLines.isEmpty {
                    sample = (position, directLines)
                } else {
                    if publisherAsset == nil {
                        let asset = await PodcastPreviewTranscription.publisherAsset(publisherURL, episode: episode)
                        guard !Task.isCancelled, request == generation else { return }
                        publisherAsset = asset
                    }
                    if let asset = publisherAsset,
                       let lines = try? await PodcastPreviewTranscription.cues(
                        for: asset, episodeTitle: episode.title, sampleStart: position, sampleDuration: duration,
                        onPartial: { _ in }
                       ), !lines.isEmpty {
                        sample = (position, lines)
                    }
                }
            }
        }
        if sample?.1.isEmpty != false {
            sample = await controls?.sample(at: position, title: episode.title, seconds: 30)
            guard !Task.isCancelled, request == generation else { return }
        }
        guard let (start, words) = sample, !words.isEmpty else {
            if !Task.isCancelled, request == generation {
                publisherAsset = nil
                checkAfter = position + 12
            }
            return
        }
        guard !Task.isCancelled, request == generation, loadedEpisodeID == episode.id else { return }
        guard let end = words.last?.end else { return }
        let fillingGap = !usingSpeech && !cues.isEmpty
        let updated = TranscriptQuality.filling(cues, with: words, shift: fillingGap ? correctedTime(start) : start)
        checkAfter = max(position + 3, start + end - 5)
        let formatted = PodcastTranscriptDisplay.reflowCues(updated)
        guard formatted != cues else { return }
        speechLines = TranscriptQuality.filling(speechLines, with: words, shift: start)
        usingSpeech = !fillingGap
        if needsSpokenText { paragraphs = [] }
        failure = nil
        cues = formatted
        if let (disk, id) = speechCache {
            await disk.save(.init(cues: speechLines, paragraphs: []), key: id)
        }
    }

    private var key = ""
    private var generation = 0
    private var policy = TranscriptSyncPolicy()
    private var stored = TranscriptAlignment()
    @Published private(set) var checkAfter = 0.0

    func recheck() {
        policy = TranscriptSyncPolicy()
        checkAfter = 0
    }

    func receive(_ lines: [PodcastPreviewCue], for episode: SpotifyPodcastEpisode, preview: Bool) {
        guard let first = lines.first, let last = lines.last else { return }
        if !usingSpeech && !cues.isEmpty && !preview && !loading && loadedEpisodeID == episode.id {
            let selected = TranscriptQuality.choose(lines, over: cues, duration: Double(episode.durationMs) / 1000)
            if selected != lines { return }
        }
        usingSpeech = false
        paragraphs = []
        publisherURL = nil
        publisherAsset = nil
        generation += 1
        recognizing = false
        loading = false
        failure = nil
        loadedEpisodeID = episode.id
        let version = "\(episode.id):\(episode.durationMs):\(preview):\(lines.count):\(first.start):\(last.start)"
        if key != version {
            key = version
            stored = TranscriptAlignment.restore(key)
            alignment = TranscriptAlignment()
            alignment.manualMs = stored.manualMs
            recheck()
        }
        let combined = preview ? lines : TranscriptQuality.filling(lines, with: speechLines, shift: Double(alignment.manualMs) / 1000)
        let formatted = PodcastTranscriptDisplay.reflowCues(combined)
        if cues != formatted { cues = formatted }
    }

    func load(for episode: SpotifyPodcastEpisode, podcasts: SpotifyPodcastStore,
              previewURL: URL? = nil, force: Bool = false) async {
        if !force && loadedEpisodeID == episode.id && !cues.isEmpty && !loading { return }
        generation += 1
        recognizing = false
        let request = generation
        if loadedEpisodeID != episode.id {
            speechLines = []
            usingSpeech = false
            recheck()
            cues = []
            paragraphs = []
            publisherURL = nil
            publisherAsset = nil
            alignment = TranscriptAlignment()
            key = ""
        }
        failure = nil
        loadedEpisodeID = episode.id
        loading = true
        defer { if generation == request { loading = false } }
        speechCache = previewURL == nil ? podcasts.speechCache(for: episode) : nil
        if let (disk, id) = speechCache, cues.isEmpty,
           let saved = await disk.read(id), !saved.cues.isEmpty {
            guard !Task.isCancelled, generation == request else { return }
            let formatted = PodcastTranscriptDisplay.reflowCues(saved.cues)
            speechLines = formatted
            cues = formatted
            usingSpeech = true
        }
        guard !Task.isCancelled, generation == request else { return }
        let fetched = await podcasts.fetchTranscript(for: episode, playingPreview: previewURL, refresh: force, onText: { _ in
            // Avoid flashing unformatted plain paragraphs while timed cues are still loading;
            // paragraphs are shown only if the final fetch yields no timed cues.
        }) { partial in
            guard !Task.isCancelled, self.generation == request else { return }
            let formatted = PodcastTranscriptDisplay.reflowCues(partial)
            self.paragraphs = []
            if self.cues != formatted { self.cues = formatted }
        }
        guard !Task.isCancelled, generation == request else { return }
        if fetched.cues.isEmpty {
            if force { recheck() }
            if let url = fetched.audioURL, publisherURL != url {
                publisherAsset = nil
                publisherURL = url
            }
            if !fetched.paragraphs.isEmpty { paragraphs = fetched.paragraphs }
            if usingSpeech && !cues.isEmpty && needsSpokenText { paragraphs = [] }
            let canRecognizeFromRSS = publisherURL != nil && PodcastPreviewTranscription.canTranscribe
            failure = (cues.isEmpty && paragraphs.isEmpty && !canRecognizeFromRSS) ? fetched.failure : nil
        } else {
            if force { recheck() }
            receive(fetched.cues, for: episode, preview: previewURL != nil)
        }
    }

    func adjustOffset(_ step: Int) {
        alignment.manualMs = min(120000, max(-120000, alignment.manualMs + step))
        stored.manualMs = alignment.manualMs
        if !key.isEmpty { stored.save(key) }
    }

    /// 1-tap manual sync: snaps the tapped/held transcript line's start time to the current playhead
    /// and persists the verified offset to Cloudflare KV so future plays stay aligned automatically.
    func snapToLine(startSec: Double, at position: Double) {
        guard startSec.isFinite, position.isFinite, position >= 0 else { return }
        let shift = startSec - position
        guard abs(shift) <= 1800 else { return }
        alignment.manualMs = 0
        alignment.record(position: position, offset: shift)
        stored.manualMs = 0
        stored.record(position: position, offset: shift)
        if !key.isEmpty { stored.save(key) }
        checkAfter = position + 240
        if let epId = loadedEpisodeID, !epId.isEmpty {
            Task.detached(priority: .utility) {
                await LyricsCloudClient.shared.savePodcastOffset(episodeId: epId, offsetSec: shift, positionSec: position)
            }
        }
    }

    /// Auto-aligns third-party transcripts (Whipscribe/PodScripts) against Spotify's own embedded
    /// `media.textTracks` cues — works even on DRM-protected video podcasts where audio capture is blocked.
    func alignWithEmbeddedCaptions(_ embedded: [PodcastPreviewCue]) {
        guard !cues.isEmpty, !embedded.isEmpty else { return }
        let valid = embedded.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.start >= 0 && $0.end > $0.start }
        guard let first = valid.first else { return }
        let start = first.start
        let relative = valid.prefix(12).map { cue in
            PodcastPreviewCue(start: max(0, cue.start - start), end: max(0.1, cue.end - start), text: cue.text)
        }
        let lines = cues
        let currentRevision = revision
        let epId = loadedEpisodeID
        Task { [weak self] in
            let shift = await Task.detached(priority: .utility) {
                TranscriptAlignment.match(lines, sample: relative, start: start)
            }.value
            guard let self, !Task.isCancelled, self.revision == currentRevision, let shift,
                  abs(shift) <= 600 else { return }
            let previous = self.alignment.offset(at: start)
            guard abs(shift - previous) >= 0.4 else { return }
            self.alignment.record(position: start, offset: shift)
            self.stored.record(position: start, offset: shift)
            if !self.key.isEmpty { self.stored.save(self.key) }
            self.checkAfter = start + 240
            if let epId, !epId.isEmpty {
                Task.detached(priority: .utility) {
                    await LyricsCloudClient.shared.savePodcastOffset(episodeId: epId, offsetSec: shift, positionSec: start)
                }
            }
        }
    }

    func correctedTime(_ position: Double) -> Double {
        position + alignment.offset(at: position) + Double(alignment.manualMs) / 1000
    }

    func align(at position: Double, controls: PodcastEmbedControls?, now: () -> Double) async {
        guard !loading, !key.isEmpty, !cues.isEmpty, position.isFinite, position >= 0 else { return }
        let current = revision
        var retry = 12.0
        defer {
            if !Task.isCancelled, current == revision { checkAfter = max(position, now()) + retry }
        }
        if alignment.points.isEmpty, let epId = loadedEpisodeID, !epId.isEmpty,
           let cached = await LyricsCloudClient.shared.fetchPodcastOffset(episodeId: epId),
           !Task.isCancelled, current == revision {
            alignment.record(position: cached.positionSec, offset: cached.offsetSec)
            stored.record(position: cached.positionSec, offset: cached.offsetSec)
            stored.save(key)
            retry = 240
            return
        }
        let title = cues.prefix(4).map(\.text).joined(separator: " ")
        guard let (start, sample) = await controls?.sample(at: position, title: title),
              !Task.isCancelled, current == revision, !sample.isEmpty else { return }
        let lines = cues
        let shift = await Task.detached(priority: .utility) {
            TranscriptAlignment.match(lines, sample: sample, start: start)
        }.value
        guard !Task.isCancelled, current == revision else { return }
        let playhead = max(start, now())
        let previous = alignment.offset(at: playhead)
        let accepted = policy.confirm(shift, at: start, current: previous)
        retry = policy.interval
        guard let shift else { return }
        // Only reuse a saved section when a fresh sample agrees with that section.
        if alignment.points.isEmpty, let saved = stored.points.last(where: { $0.position <= start }),
           abs(saved.offset - shift) < 0.3 {
            alignment.record(position: saved.position, offset: saved.offset)
            retry = 240
            return
        }
        let immediateInitial = alignment.points.isEmpty && !accepted && abs(shift - previous) >= 0.5 && abs(shift - previous) <= 180
        guard accepted || immediateInitial || abs(shift - previous) < 0.3 else { return }
        if accepted || immediateInitial {
            if let gap = controls?.interruptedRange, start >= gap.upperBound, start - gap.upperBound < 60,
               alignment.compensate(gap, confirmedShift: shift) {
                retry = 240
            } else if abs(shift - previous) > 4 || immediateInitial {
                alignment.record(position: playhead, offset: shift)
            } else {
                alignment.transition(at: playhead, to: shift)
            }
        }
        stored.record(position: start, offset: shift)
        stored.save(key)
        if let epId = loadedEpisodeID, !epId.isEmpty {
            Task.detached(priority: .utility) {
                await LyricsCloudClient.shared.savePodcastOffset(episodeId: epId, offsetSec: shift, positionSec: start)
            }
        }
    }
}

struct PodcastPlaybackDetails: View {
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    @ObservedObject var transcript: PodcastPlaybackTranscript
    let caption: String
    let cardColor: Color
    let accent: Color
    let settings: AppSettings
    let readPosition: () -> Double
    let onSave: () -> Void
    let onTranscript: () -> Void
    let onShow: (SpotifyPodcastShow) -> Void
    let onShorts: (PodcastShortsSelection) -> Void

    @State private var showDetails: SpotifyPodcastShow?
    @State private var showFullDescription = false
    @State private var followError: String?

    var body: some View {
        VStack(spacing: 14) {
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
        PodcastDetailCard(cardColor: cardColor, title: "Giới thiệu về podcast") {
            HStack(spacing: 10) {
                Button { onShow(show) } label: {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: show.artwork, cornerRadius: 10, fallbackIcon: "mic")
                            .frame(width: 46, height: 46)
                            .accessibilityHidden(true)
                        Text(show.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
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
        PodcastDetailCard(cardColor: cardColor, title: "Giới thiệu về tập") {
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
        return PodcastDetailCard(cardColor: cardColor, title: "Khám phá các tập liên quan") {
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
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: PodcastSwipeExclusions.self,
                                           value: .init(shelf: proxy.frame(in: .global)))
                }
            }
        }
    }

    private var readAlong: some View {
        PodcastDetailCard(cardColor: cardColor, title: "Đọc theo") {
            Button(action: onTranscript) {
                HStack(alignment: .top, spacing: 12) {
                    TimelineView(.periodic(from: .now, by: 0.12)) { _ in
                        let position = readPosition()
                        let ms = PodcastTranscriptDisplay.milliseconds(position: position, sectionOffset: transcript.alignment.offset(at: position))
                            + Int64(transcript.alignment.manualMs)
                        if let index = transcript.display.activeIndex(at: ms) {
                            PodcastReadAlongLine(line: transcript.lyrics.lines[index], positionMs: ms,
                                                 accent: accent, settings: settings)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(transcript.lyrics.lines[index].text)
                        } else if !caption.isEmpty {
                            Text(caption).font(.body.weight(.semibold)).lineLimit(3)
                        } else if let paragraph = transcript.paragraphs.first, transcript.display.lines.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Văn bản không có mốc thời gian").font(.caption).foregroundStyle(.secondary)
                                Text(paragraph).lineLimit(3)
                            }
                        } else {
                            Text(transcript.display.lines.isEmpty ? "Mở lời podcast" : "Chưa có lời tại vị trí này")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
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
    let cardColor: Color
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardColor, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct PodcastTranscriptPage: View {
    let episode: SpotifyPodcastEpisode
    @ObservedObject var podcasts: SpotifyPodcastStore
    @ObservedObject var state: PodcastPlaybackTranscript
    @ObservedObject var store: PlayerStore
    let accent: Color
    let caption: String
    let followsPlayback: Bool
    let position: Double
    let seek: (Double) -> Void
    var previewURL: URL? = nil
    let loadOnSelection: Bool
    @State private var preferPlain = false
    private struct TranslationRequest: Equatable {
        let revision: Int
        let block: Int
    }

    var body: some View {
        let settings = store.settings
        let positionMs = PodcastTranscriptDisplay.milliseconds(position: position, sectionOffset: state.alignment.offset(at: position))
        let mode = state.display.mode(hasParagraphs: !state.paragraphs.isEmpty, hasCaption: !caption.isEmpty,
                                      preferPlain: preferPlain)
        let textScale = CGFloat(settings.lyricsTextScale)
        let alignment: Alignment = settings.lyricsCentered ? .center : .leading
        let textAlign: TextAlignment = settings.lyricsCentered ? .center : .leading

        VStack(spacing: 0) {
            HStack {
                Text("Lời podcast")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer()
                if !state.display.lines.isEmpty && !state.paragraphs.isEmpty {
                    Button(preferPlain ? "Đọc theo" : "Toàn văn") { preferPlain.toggle() }
                        .font(.caption.weight(.semibold)).frame(minHeight: 44)
                }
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

            if mode == .timed {
                let index = state.display.activeIndex(at: positionMs + Int64(state.alignment.manualMs))
                let block = (index ?? 0) / 6
                let request = settings.lyricsTranslateLang == "vi" && !state.loading
                    ? TranslationRequest(revision: state.revision, block: block) : nil
                KaraokeLyricsView(store: store, transcript: .init(
                    lyrics: state.lyrics, positionMs: positionMs, accent: accent,
                    seek: { seek(state.alignment.seekTime(for: $0, from: position)) },
                    offsetMs: state.alignment.manualMs, adjustOffset: state.adjustOffset, activeIndex: index,
                    snapToLine: { startMs in state.snapToLine(startSec: Double(startMs) / 1000.0, at: position) }
                ), followsPlayback: followsPlayback)
                .task(id: request) {
                    if let request { await state.translate(block: request.block, using: store.lyricsEngine) }
                }
            } else if mode == .paragraphs {
                ScrollView {
                    LazyVStack(alignment: alignment.horizontal, spacing: 18) {
                        ForEach(state.paragraphs.indices, id: \.self) { index in
                            Text(state.paragraphs[index])
                                .font(.system(size: 20 * textScale, weight: settings.lyricsBold ? .semibold : .regular))
                                .multilineTextAlignment(textAlign)
                        }
                    }
                    .foregroundColor(.white.opacity(0.9))
                    .padding(24)
                }
                .id(episode.id)
            } else if mode == .liveCaption {
                ScrollView(showsIndicators: false) {
                    Text(caption)
                        .font(.system(size: 20 * textScale, weight: settings.lyricsBold ? .semibold : .regular))
                        .foregroundColor(.white.opacity(0.9))
                        .multilineTextAlignment(textAlign)
                        .frame(maxWidth: .infinity, alignment: alignment)
                        .padding(24)
                }
            } else if state.loading || state.recognizing {
                VStack(spacing: 14) {
                    ProgressView().tint(accent)
                    Text(state.recognizing ? "Đang nhận dạng lời podcast…" : "Đang tìm lời podcast…")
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
                        Text(state.failure ?? "Chưa có lời cho tập podcast này")
                            .multilineTextAlignment(.center)
                            .font(.system(size: 15))
                            .foregroundColor(AppColors.textSecondary)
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
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                    .padding(.horizontal, 24)
                }
            }
            if mode != .timed {
                if mode == .paragraphs {
                    Text("Văn bản không có mốc thời gian. Hiệu ứng áp dụng cho lời đồng bộ.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
                LyricsControlStrip(store: store, accent: accent, offset: state.alignment.manualMs,
                                   offsetLimit: 120000, timedControlsEnabled: false, adjustOffset: { _ in })
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .onChange(of: episode.id) { _ in preferPlain = false }
        .task(id: loadOnSelection ? episode.id : nil) {
            guard loadOnSelection else { return }
            await state.load(for: episode, podcasts: podcasts, previewURL: previewURL)
        }
    }
}

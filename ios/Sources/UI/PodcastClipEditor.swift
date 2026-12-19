import AVKit
import SwiftUI
import UIKit

struct PodcastClipSource {
    let position: Double
    let duration: Double
    let previewURL: URL?
    let showsVideo: Bool
}

struct PodcastClipEditor: View {
    let episode: SpotifyPodcastEpisode
    let source: PodcastClipSource
    let duration: Int

    @Environment(\.dismiss) private var dismiss
    @AppStorage("spotube.podcastClips") private var storedClips = Data()
    @StateObject private var embedControls = PodcastEmbedControls()
    @State private var player = AVPlayer()
    @State private var range: PodcastClipRange
    @State private var windowStart: Int
    @State private var handleAnchor: Int?
    @State private var progress: PodcastPlaybackProgress?
    @State private var caption = ""
    @State private var captionReceiver: PodcastPreviewCaptionReceiver?
    @State private var frames: [UIImage?] = Array(repeating: nil, count: 6)
    @State private var cues: [PodcastPreviewCue] = []
    @State private var saveFailed = false

    init(episode: SpotifyPodcastEpisode, source: PodcastClipSource) {
        self.episode = episode
        self.source = source
        let duration = Int(source.duration.rounded(.down))
        let range = PodcastClipRange(position: Int(source.position), duration: duration)
        self.duration = duration
        _range = State(initialValue: range)
        _windowStart = State(initialValue: min(max(0, range.start - 15), max(0, duration - 60)))
    }

    private var isNativePreview: Bool { source.previewURL != nil }
    private var windowEnd: Int { min(windowStart + 60, duration) }
    private var savedClips: [SavedPodcastClip] {
        (try? JSONDecoder().decode([SavedPodcastClip].self, from: storedClips)) ?? []
    }
    private var isSaved: Bool {
        savedClips.contains { $0.episodeID == episode.id && $0.isPreview == isNativePreview && $0.range == range }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    media
                    transcripts
                    if saveFailed {
                        Text("Không lưu được clip.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(20)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                editingControls
            }
            .padding(20)
            .background(Color(hex: 0x202020))
        }
        .background(Color(hex: 0x151515).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(.white)
        .buttonStyle(.plain)
        .task {
            guard let url = source.previewURL else { return }
            let item = AVPlayerItem(url: url)
            let receiver = PodcastPreviewCaptionReceiver { caption = $0 }
            _ = receiver.attach(to: item)
            captionReceiver = receiver
            player.replaceCurrentItem(with: item)
            player.seek(to: time(range.start))
        }
        .task(id: source.previewURL) {
            guard let url = source.previewURL else { return }
            let result = try? await PodcastPreviewTranscription.cues(for: AVURLAsset(url: url),
                                                                        episodeTitle: episode.title) { cues = $0 }
            if let result, !Task.isCancelled { cues = result }
        }
        .task(id: windowStart) {
            guard let url = source.previewURL, source.showsVideo else { return }
            await loadFrames(asset: AVURLAsset(url: url))
        }
        .onDisappear { pause() }
        .onChange(of: range) { _ in pause() }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.body.bold()).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Đóng trình tạo clip")

            Text("Tạo clip").font(.headline)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)

            Menu {
                let clips = savedClips.filter { $0.episodeID == episode.id && $0.isPreview == isNativePreview }
                if clips.isEmpty { Text("Chưa có clip đã lưu") }
                ForEach(clips) { clip in
                    Button("\(podcastTime(Double(clip.range.start))) – \(podcastTime(Double(clip.range.end)))") {
                        guard clip.range.start >= 0, clip.range.end <= duration, clip.range.start < clip.range.end else { return }
                        range = clip.range
                        windowStart = min(max(0, range.start - 15, range.end - 60), max(0, duration - 60))
                    }
                }
            } label: {
                Image(systemName: "bookmark").font(.body).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Clip đã lưu của tập")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var transcripts: some View {
        let lines = cues.filter { $0.end > Double(windowStart) && $0.start < Double(windowEnd) }
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    let selected = line.end > Double(range.start) && line.start < Double(range.end)
                    Button {
                        range.trimStart(to: windowStart)
                        range.trimEnd(to: Int(ceil(line.end)), duration: windowEnd)
                        range.trimStart(to: max(windowStart, Int(line.start)))
                    } label: {
                        Text(line.text)
                            .font(.body.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                }
            }
        } else if !caption.isEmpty {
            Text(caption).font(.body.weight(.medium))
        }
    }

    private var media: some View {
        Color.black.aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay {
                if isNativePreview {
                    if source.showsVideo {
                        PodcastVideoSurface(player: player, gravity: .resizeAspect)
                    } else {
                        AsyncArtworkView(urlString: episode.artwork, cornerRadius: 12, fallbackIcon: "mic")
                            .frame(width: 96, height: 96)
                    }
                } else {
                    SpotifyPodcastEmbed(episode: episode, preferVideo: source.showsVideo,
                                        startPositionMs: range.start * 1_000, autoplayOnLoad: false,
                                        controls: embedControls) { progress = $0 }
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var editingControls: some View {
        let playing = isNativePreview ? player.timeControlStatus != .paused : progress?.paused == false
        let seconds = isNativePreview ? podcastSeconds(player.currentTime()) : Double(progress?.positionMs ?? 0) / 1_000
        let ready = isNativePreview ? player.currentItem?.status == .readyToPlay : embedControls.readyVideoMode != nil
        return VStack(spacing: 12) {
            HStack {
                windowButton(back: true)
                Text(podcastTime(Double(range.start)))
                Spacer()
                Text("\(range.end - range.start) giây").foregroundStyle(.white)
                Spacer()
                Text(podcastTime(Double(range.end)))
                windowButton(back: false)
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            trimTimeline(position: seconds)

            HStack(spacing: 10) {
                Button {
                    if playing { pause() } else { playSelection() }
                } label: {
                    Label(playing ? "Tạm dừng" : "Xem trước", systemImage: playing ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Capsule().strokeBorder(.white.opacity(0.65)))
                }
                .disabled(!ready)
                .opacity(ready ? 1 : 0.45)

                Button(action: save) {
                    Label(isSaved ? "Đã lưu" : "Lưu", systemImage: isSaved ? "checkmark" : "plus")
                        .foregroundStyle(.black)
                        .padding(.horizontal, 26)
                        .frame(minHeight: 48)
                        .background(.white, in: Capsule())
                }
                .disabled(isSaved)
            }
            .font(.subheadline.weight(.semibold))
        }
    }

    private func trimTimeline(position: Double) -> some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width - 32, 1)
            let span = CGFloat(max(1, windowEnd - windowStart))
            let xStart = 16 + CGFloat(range.start - windowStart) / span * width
            let xEnd = 16 + CGFloat(range.end - windowStart) / span * width
            let playhead = 16 + CGFloat((position - Double(windowStart)) / Double(span)) * width
            ZStack(alignment: .leading) {
                HStack(spacing: 1) {
                    ForEach(frames.indices, id: \.self) { index in
                        Rectangle()
                            .fill(.white.opacity(index.isMultiple(of: 2) ? 0.12 : 0.07))
                            .overlay {
                                if let frame = frames[index] {
                                    Color.clear.overlay { Image(uiImage: frame).resizable().scaledToFill() }
                                        .clipped()
                                }
                            }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
                Rectangle().fill(.black.opacity(0.48)).frame(width: xStart)
                Rectangle().fill(.black.opacity(0.48))
                    .frame(width: max(0, proxy.size.width - xEnd)).offset(x: xEnd)
                Rectangle().strokeBorder(.white, lineWidth: 2).frame(width: xEnd - xStart).offset(x: xStart)
                if position >= Double(windowStart), position <= Double(windowEnd) {
                    Capsule().fill(.white).frame(width: 2).offset(x: playhead)
                }

                trimHandle(start: true, x: xStart, width: width)
                trimHandle(start: false, x: xEnd, width: width)
            }
            .coordinateSpace(name: "podcastTrim")
        }
        .frame(height: 52)
    }

    private func trimHandle(start: Bool, x: CGFloat, width: CGFloat) -> some View {
        Capsule().fill(.white)
            .overlay { Capsule().fill(.black).frame(width: 2, height: 18) }
            .frame(width: 14, height: 50)
            .frame(width: 30)
            .contentShape(Rectangle())
            .offset(x: x - 15)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("podcastTrim"))
                .onChanged { drag in
                    let anchor = handleAnchor ?? (start ? range.start : range.end)
                    handleAnchor = anchor
                    let distance = drag.translation.width / width * CGFloat(windowEnd - windowStart)
                    trim(start: start, to: anchor + Int(distance.rounded()))
                }
                .onEnded { _ in handleAnchor = nil })
            .accessibilityLabel(start ? "Đầu clip" : "Cuối clip")
            .accessibilityValue(podcastTime(Double(start ? range.start : range.end)))
            .accessibilityAdjustableAction { direction in
                let seconds = start ? range.start : range.end
                switch direction {
                case .increment: trim(start: start, to: seconds + 1)
                case .decrement: trim(start: start, to: seconds - 1)
                @unknown default: break
                }
            }
    }

    private func trim(start: Bool, to seconds: Int) {
        if start {
            range.trimStart(to: max(seconds, windowStart))
        } else {
            range.trimEnd(to: seconds, duration: windowEnd)
        }
    }

    private func windowButton(back: Bool) -> some View {
        Button {
            let next = windowStart + (back ? -45 : 45)
            windowStart = min(max(next, 0), max(duration - 60, 0))
            range = PodcastClipRange(position: windowStart + 15, duration: duration)
        } label: {
            Image(systemName: back ? "chevron.left" : "chevron.right")
                .frame(width: 32, height: 44)
        }
        .disabled(back ? windowStart == 0 : windowEnd >= duration)
        .accessibilityLabel(back ? "Xem vùng trước" : "Xem vùng sau")
    }

    private func playSelection() {
        if isNativePreview {
            player.currentItem?.forwardPlaybackEndTime = time(range.end)
            player.seek(to: time(range.start), toleranceBefore: .zero, toleranceAfter: .zero)
            player.play()
        } else {
            embedControls.playClip(from: range.start, to: range.end)
        }
    }

    private func pause() {
        if isNativePreview { player.pause() } else { embedControls.setPlaying(false) }
    }

    private func save() {
        let clip = SavedPodcastClip(episodeID: episode.id, isPreview: isNativePreview, range: range)
        do {
            storedClips = try JSONEncoder().encode([clip] + savedClips)
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    private func time(_ seconds: Int) -> CMTime {
        CMTime(seconds: Double(seconds), preferredTimescale: 600)
    }

    private func loadFrames(asset: AVAsset) async {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 180, height: 100)
        let start = windowStart
        let span = windowEnd - start
        frames = Array(repeating: nil, count: frames.count)
        for index in frames.indices {
            let seconds = Double(start) + (Double(index) + 0.5) * Double(span) / Double(frames.count)
            guard !Task.isCancelled else { return }
            if let frame = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) {
                if !Task.isCancelled { frames[index] = UIImage(cgImage: frame.image) }
            }
        }
    }
}

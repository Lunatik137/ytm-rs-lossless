import AVFoundation
import AVKit
import SwiftUI
import UIKit

struct PodcastVideoSelection: Identifiable {
    let episode: SpotifyPodcastEpisode
    let startAt: Double
    var id: String { episode.id }
}

struct SpotifyPodcastVideoCard: View {
    let store: PlayerStore
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    private func onPlay() { store.playPodcast(episode) }

    private var active: Bool { podcasts.previewID == episode.id }
    private var audible: Bool { active && !podcasts.previewMuted }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onPlay) {
                Color.black.aspectRatio(16.0 / 9, contentMode: .fit)
                    .overlay {
                        AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork, cornerRadius: 0, fallbackIcon: "video")
                    }
                    .overlay {
                        if active, let session = podcasts.embeddedPreview {
                            SpotifyPodcastEmbed(episode: episode, preferVideo: true,
                                                muted: podcasts.previewMuted || !podcasts.previewPlaying,
                                                previewLimitMs: SpotifyPodcastEpisode.feedPreviewLimitMs,
                                                onCaptions: { cues in
                                guard podcasts.embeddedPreview == session else { return }
                                podcasts.cacheTranscript(cues, for: episode.id)
                            }) { progress in
                                podcasts.updateEmbeddedPreview(progress, session: session)
                            }
                            .id(session)
                            .opacity(podcasts.previewPlaying ? 1 : 0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .onDisappear {
                                if podcasts.embeddedPreview == session { podcasts.stopPreview() }
                            }
                        } else if podcasts.previewHasVideo, active, podcasts.previewPlaying, let player = podcasts.previewPlayer {
                            PodcastVideoSurface(player: player, gravity: .resizeAspectFill)
                                .allowsHitTesting(false)
                        }
                    }
            }
            .accessibilityLabel("Xem video \(episode.title)")
            .overlay(alignment: .topLeading) {
                if episode.durationMs > 0 {
                    Text(podcastTime(Double(episode.durationMs) / 1_000))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                VStack(spacing: 4) {
                    PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: podcasts, episode: episode) {
                        store.playlistEditorTarget = .episode(episode)
                    }
                    Button {
                        podcasts.togglePreviewSound(episode, videoCard: true) {
                            store.pauseForPodcastPreview()
                        }
                    } label: {
                        Group {
                            if audible && podcasts.previewPlaying {
                                PodcastPreviewWave()
                            } else if audible {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Image(systemName: "speaker.slash.fill")
                            }
                        }
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.66), in: Circle())
                    }
                    .accessibilityLabel(audible ? "Tắt âm xem trước" : "Bật âm xem trước")
                    .accessibilityValue(audible && !podcasts.previewPlaying ? "Đang tải" : "")
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .foregroundStyle(Color.black)
                            .frame(width: 44, height: 44)
                            .background(.white, in: Circle())
                    }
                    .accessibilityLabel("Xem video")
                }
                .padding(10)
            }
            .overlay(alignment: .bottomLeading) {
                if active {
                    TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                        let time = podcasts.embeddedPreview != nil ? podcasts.embeddedPreviewSeconds
                            : podcastSeconds(podcasts.previewPlayer?.currentTime())
                        PodcastCaptionOverlay(text: podcasts.previewCaption.isEmpty
                            ? PodcastPreviewCue.text(at: time, in: podcasts.previewSpeechCues)
                            : podcasts.previewCaption)
                    }
                        .padding(.horizontal, 66)
                        .padding(.bottom, 13)
                        .allowsHitTesting(false)
                }
            }
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 16))

            HStack(spacing: 0) {
                if let show = episode.show {
                    Button { store.openPodcastShow(show) } label: {
                        AsyncArtworkView(urlString: show.artwork, cornerRadius: 8, fallbackIcon: "mic",
                                         fallbackURLString: episode.artwork)
                            .frame(width: 42, height: 42)
                    }
                    .accessibilityLabel("Xem các tập của \(show.title)")
                }
                Button(action: onPlay) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(episode.title).font(.headline).lineLimit(2)
                        Text([episode.show?.title ?? "", episode.releaseDate]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                SpotifyEpisodeOptions(store: store, episode: episode,
                                      onShow: episode.show.map { show in { store.openPodcastShow(show) } })
            }
            if podcasts.previewFailedID == episode.id, let message = podcasts.previewError {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

struct SpotifyPodcastVideoPlayer: View {
    @ObservedObject var store: PlayerStore
    let episode: SpotifyPodcastEpisode
    let startAt: Double
    let onFullEpisode: (SpotifyPodcastEpisode) -> Void
    @State private var player = AVPlayer()
    @StateObject private var videoOptions = PodcastVideoOptions()
    @State private var pip = PodcastPiPHandle()
    @State private var audioOnly = false
    @State private var muted = false
    @State private var speed: Float = 1
    @State private var timer: Date?
    @State private var caption = ""
    @State private var captionReceiver: PodcastPreviewCaptionReceiver?

    var body: some View {
        PodcastPlaybackLayout(store: store, episode: episode, canSwitchMode: episode.hasVideo,
                              videoOptions: videoOptions, audioOnly: $audioOnly, muted: $muted, onFullEpisode: { onFullEpisode(episode) },
                              clipSource: {
            player.pause()
            return PodcastClipSource(position: podcastSeconds(player.currentTime()),
                                     duration: podcastSeconds(player.currentItem?.duration),
                                     previewURL: episode.previewURL, showsVideo: !audioOnly)
        }, onNext: onFullEpisode, enterPiP: { pip.start() }, transcriptPreview: episode.previewURL, caption: caption,
                              playback: playbackSnapshot, togglePlayback: togglePlayback, seek: seek) { _ in
            media
        } transport: {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                transport
            }
        }
        .task(id: episode.id) {
            guard player.currentItem == nil, let url = episode.previewURL else { return }
            let item = AVPlayerItem(url: url)
            let receiver = PodcastPreviewCaptionReceiver { caption = $0 }
            _ = receiver.attach(to: item)
            captionReceiver = receiver
            player.allowsExternalPlayback = true
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            player.replaceCurrentItem(with: item)
            if startAt.isFinite, startAt > 0 {
                _ = await player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
                guard !Task.isCancelled, player.currentItem === item else { return }
            }
            player.playImmediately(atRate: speed)
            await videoOptions.inspect(item)
        }
        .onChange(of: muted && !audioOnly) { player.isMuted = $0 }
        .onDisappear { player.pause() }
        .onChange(of: store.podcastShorts?.id) { if $0 != nil { player.pause() } }
        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { _ in
            syncPodcastTime()
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemTimeJumped)) { note in
            if let item = note.object as? AVPlayerItem, item === player.currentItem { syncPodcastTime() }
        }
        .onChange(of: store.isPlaying) { if $0 { player.pause() } }
        .task(id: timer) {
            guard let timer else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, timer.timeIntervalSinceNow)))
                player.pause()
                self.timer = nil
            } catch {}
        }
    }

    private var media: some View {
        PodcastVideoSurface(player: player, gravity: .resizeAspect, audioOnly: audioOnly || !episode.hasVideo,
                            allowsPictureInPicture: episode.hasVideo && !audioOnly, pipHandle: pip)
            .clipped()
            .accessibilityHidden(true)
    }

    private var transport: some View {
        let playback = playbackSnapshot()
        return VStack(spacing: 8) {
            if player.currentItem?.status == .failed {
                Text("Không phát được video xem trước.").font(.subheadline).foregroundStyle(.secondary)
            }
            PodcastTransport(position: playback.position, duration: playback.duration, playing: playback.playing,
                             ready: playback.ready,
                             speed: speed, setSpeed: { rate in
                speed = rate
                if playback.playing { player.playImmediately(atRate: rate) }
            }, timer: $timer, seek: seek, togglePlayback: togglePlayback)
        }
    }

    private func syncPodcastTime() {
        let snapshot = playbackSnapshot()
        store.updatePodcastTime(episode, position: snapshot.position, duration: snapshot.duration, rate: player.rate)
    }

    private func playbackSnapshot() -> PodcastPlaybackSnapshot {
        PodcastPlaybackSnapshot(position: podcastSeconds(player.currentTime()),
                                duration: podcastSeconds(player.currentItem?.duration),
                                playing: player.timeControlStatus != .paused,
                                ready: player.currentItem?.status == .readyToPlay)
    }

    private func togglePlayback() {
        let playback = playbackSnapshot()
        if playback.playing {
            player.pause()
        } else {
            if playback.duration > 0, playback.position >= playback.duration - 0.2 { seek(0) }
            player.playImmediately(atRate: speed)
        }
    }

    private func seek(_ seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }
}

struct PodcastCaptionOverlay: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 7))
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
    }
}

struct PodcastSaveButton: View {
    @ObservedObject var library: PersonalLibrary
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    var savedTint: Color = AppColors.spotifyGreen
    var compact = false
    let action: () -> Void

    var body: some View {
        let saved = podcasts.isSaved(episode, in: library)
        Button(action: action) {
            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                .font(compact ? .system(size: 22) : .title3.weight(.semibold))
                .foregroundStyle(saved ? savedTint : (compact ? AppColors.textSecondary : Color.white))
                .frame(width: 44, height: 44)
                .background(.black.opacity(compact ? 0 : 0.66), in: Circle())
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Lưu tập vào danh sách phát")
        .accessibilityValue(saved ? "Đã lưu" : "")
    }
}

@MainActor
final class PodcastPiPHandle {
    weak var controller: AVPictureInPictureController?

    func start() {
        guard let controller, controller.isPictureInPicturePossible, !controller.isPictureInPictureActive else { return }
        controller.startPictureInPicture()
    }
}

struct PodcastVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    let gravity: AVLayerVideoGravity
    var audioOnly = false
    var allowsPictureInPicture = false
    var pipHandle: PodcastPiPHandle?

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        view.videoLayer.videoGravity = gravity
        let renderedPlayer = audioOnly ? nil : player
        if view.videoLayer.player !== renderedPlayer { view.videoLayer.player = renderedPlayer }
        view.configurePictureInPicture(enabled: allowsPictureInPicture)
        pipHandle?.controller = view.pictureInPicture
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.configurePictureInPicture(enabled: false)
        view.videoLayer.player = nil
    }

    final class Surface: UIView, AVPictureInPictureControllerDelegate {
        fileprivate var pictureInPicture: AVPictureInPictureController?

        func configurePictureInPicture(enabled: Bool) {
            guard enabled else {
                pictureInPicture?.stopPictureInPicture()
                pictureInPicture = nil
                return
            }
            guard pictureInPicture == nil, AVPictureInPictureController.isPictureInPictureSupported(),
                  let controller = AVPictureInPictureController(playerLayer: videoLayer) else { return }
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pictureInPicture = controller
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController,
                                        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            completionHandler(window != nil)
        }

        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

func podcastSeconds(_ time: CMTime?) -> Double {
    guard let seconds = time?.seconds, seconds.isFinite else { return 0 }
    return max(0, seconds)
}

func podcastTime(_ seconds: Double) -> String {
    let total = Int(seconds)
    if total >= 3_600 {
        return String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

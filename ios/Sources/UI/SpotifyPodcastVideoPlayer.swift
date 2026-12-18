import AVFoundation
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
    let onPlay: () -> Void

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
                        if episode.videoPreview, active, podcasts.previewPlaying, let player = podcasts.previewPlayer {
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
                }
            }
            .overlay(alignment: .bottomTrailing) {
                VStack(spacing: 4) {
                    PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: podcasts, episode: episode) {
                        store.playlistEditorTarget = .episode(episode)
                    }
                    Button {
                        podcasts.togglePreviewSound(episode) {
                            if store.isPlaying { store.togglePlayPause() }
                        }
                    } label: {
                        Group {
                            if audible && podcasts.previewPlaying { PodcastPreviewWave() }
                            else { Image(systemName: audible ? "speaker.wave.2.fill" : "speaker.slash.fill") }
                        }
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.66), in: Circle())
                    }
                    .accessibilityLabel(audible ? "Tắt âm xem trước" : "Bật âm xem trước")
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
                if active, let player = podcasts.previewPlayer {
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        let duration = podcastSeconds(player.currentItem?.duration)
                        let position = podcastSeconds(player.currentTime())
                        if duration > 0 {
                            ProgressView(value: min(position / duration, 1))
                                .tint(AppColors.spotifyGreen)
                        }
                    }
                    .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomLeading) {
            if active {
                PodcastCaptionOverlay(text: podcasts.previewCaption)
                    .padding(.horizontal, 66)
                    .padding(.bottom, 13)
                }
            }
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 16))

            HStack(spacing: 10) {
                Button { store.openPodcastEpisode(episode) } label: {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: episode.artwork, cornerRadius: 8, fallbackIcon: "mic")
                            .frame(width: 42, height: 42)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(episode.title).font(.headline).lineLimit(2)
                            Text([episode.show?.title ?? "", episode.releaseDate]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                SpotifyEpisodeOptions(store: store, episode: episode,
                                      onShow: episode.show.map { show in { store.openPodcastShow(show) } },
                                      onDetails: { store.openPodcastEpisode(episode) },
                                      onPreview: episode.videoPreview ? { store.openPodcastVideoPreview(episode) } : nil)
            }
            if podcasts.previewFailedID == episode.id, let message = podcasts.previewError {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

struct SpotifyPodcastVideoPlayer: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    let startAt: Double
    let onFullEpisode: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var player = AVPlayer()
    @State private var audioOnly = false
    @State private var speed: Float = 1
    @State private var sleepMinutes: Int?
    @State private var scrubPosition: Double?
    @State private var choosingPlaylist = false
    @State private var caption = ""
    @State private var captionReceiver: PodcastPreviewCaptionReceiver?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                media
                Button {
                    audioOnly.toggle()
                } label: {
                    Label(audioOnly ? "Chuyển sang video" : "Chỉ nghe âm thanh",
                          systemImage: audioOnly ? "play.rectangle" : "headphones")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .playerGlass(cornerRadius: 14, interactive: true)
                }
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: episode.show?.artwork ?? episode.artwork, cornerRadius: 10, fallbackIcon: "mic")
                        .frame(width: 50, height: 50)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(episode.title).font(.title2.bold())
                        Text(episode.show?.title ?? "Bản xem trước").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    PodcastSaveButton(library: store.spotifyPersonalLibrary, podcasts: store.spotifyPodcasts, episode: episode) {
                        choosingPlaylist = true
                    }
                }
                TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                    transport
                }
                HStack {
                    SpotifyShareMenu(url: episode.url) {
                        Label("Chia sẻ tập", systemImage: "square.and.arrow.up")
                            .frame(minHeight: 44)
                    }
                    Spacer()
                    Button("Xem tập đầy đủ", action: onFullEpisode)
                        .frame(minHeight: 44)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppColors.spotifyGreen)
                PodcastVideoDetails(store: store, episode: episode) { dismiss() }
            }
            .frame(maxWidth: 650)
            .padding(18)
            .frame(maxWidth: .infinity)
        }
        .background(Color(hex: 0x111820).ignoresSafeArea())
        .buttonStyle(.plain)
        .overlay {
            if choosingPlaylist {
                let close = { choosingPlaylist = false }
                PlaylistTray(close: close) {
                    PlaylistEditorSheet(store: store, library: store.spotifyPersonalLibrary, episode: episode, onClose: close)
                }
            }
        }
        .onAppear {
            guard let url = episode.previewURL else { return }
            let item = AVPlayerItem(url: url)
            let receiver = PodcastPreviewCaptionReceiver { caption = $0 }
            _ = receiver.attach(to: item)
            captionReceiver = receiver
            player.replaceCurrentItem(with: item)
            if startAt.isFinite, startAt > 0 {
                player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
            }
            player.play()
        }
        .onDisappear { player.pause() }
        .onChange(of: scenePhase) { if $0 == .background { player.pause() } }
        .onChange(of: store.isPlaying) { if $0 { player.pause() } }
        .task(id: sleepMinutes) {
            guard let sleepMinutes else { return }
            try? await Task.sleep(nanoseconds: UInt64(sleepMinutes) * 60_000_000_000)
            guard !Task.isCancelled else { return }
            player.pause()
            self.sleepMinutes = nil
        }
    }

    private var header: some View {
        HStack {
            PlaylistIconButton(icon: "chevron.down", title: "Đóng video") { dismiss() }
            Text(episode.show?.title ?? "Video podcast")
                .font(.headline).lineLimit(1).frame(maxWidth: .infinity)
            SpotifyEpisodeOptions(store: store, episode: episode, onSave: { choosingPlaylist = true })
        }
    }

    private var media: some View {
        Color.black.aspectRatio(audioOnly ? 1 : 16.0 / 9, contentMode: .fit)
            .overlay {
                if audioOnly {
                    AsyncArtworkView(urlString: episode.artwork, cornerRadius: 0, fallbackIcon: "headphones")
                } else {
                    PodcastVideoSurface(player: player, gravity: .resizeAspect)
                }
            }
            .overlay(alignment: .bottom) {
                PodcastCaptionOverlay(text: caption).padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .accessibilityHidden(true)
    }

    private var transport: some View {
        let duration = podcastSeconds(player.currentItem?.duration)
        let position = min(scrubPosition ?? podcastSeconds(player.currentTime()), duration)
        let playing = player.timeControlStatus != .paused
        return VStack(spacing: 12) {
            if player.currentItem?.status == .failed {
                Text("Không phát được video xem trước.").font(.subheadline).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { position }, set: { scrubPosition = $0 }), in: 0...max(duration, 1)) { editing in
                if !editing, let scrubPosition {
                    seek(scrubPosition, duration: duration)
                    self.scrubPosition = nil
                }
            }
            .tint(AppColors.spotifyGreen)
            .disabled(duration <= 0)
            .accessibilityLabel("Vị trí phát")

            HStack {
                Text(podcastTime(position))
                Spacer()
                Text("−" + podcastTime(max(0, duration - position)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            HStack {
                Menu {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { rate in
                        Button("\(rate.formatted())×") {
                            speed = rate
                            if playing { player.playImmediately(atRate: rate) }
                        }
                    }
                } label: {
                    Text("\(speed.formatted())×").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Tốc độ phát")
                Spacer()
                skipButton("gobackward.15", label: "Lùi 15 giây", time: position - 15, duration: duration)
                Spacer()
                Button {
                    if playing {
                        player.pause()
                    } else {
                        if duration > 0 && position >= duration - 0.2 { seek(0, duration: duration) }
                        player.playImmediately(atRate: speed)
                    }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.title2.bold()).foregroundStyle(Color.black)
                        .frame(width: 58, height: 58)
                        .background(AppColors.spotifyGreen, in: RoundedRectangle(cornerRadius: 20))
                }
                .accessibilityLabel(playing ? "Tạm dừng" : "Phát")
                Spacer()
                skipButton("goforward.15", label: "Tiến 15 giây", time: position + 15, duration: duration)
                Spacer()
                Menu {
                    ForEach([5, 15, 30], id: \.self) { minutes in
                        Button("\(minutes) phút") { sleepMinutes = minutes }
                    }
                    if sleepMinutes != nil { Button("Tắt hẹn giờ") { sleepMinutes = nil } }
                } label: {
                    Image(systemName: "timer").frame(width: 44, height: 44)
                        .foregroundStyle(sleepMinutes == nil ? Color.primary : AppColors.spotifyGreen)
                }
                .accessibilityLabel("Hẹn giờ tắt")
            }
            .font(.headline)
        }
    }

    private func skipButton(_ icon: String, label: String, time: Double, duration: Double) -> some View {
        Button { seek(time, duration: duration) } label: {
            Image(systemName: icon).font(.title2).frame(width: 44, height: 44)
        }
        .disabled(duration <= 0)
        .accessibilityLabel(label)
    }

    private func seek(_ time: Double, duration: Double) {
        player.seek(to: CMTime(seconds: min(max(time, 0), duration), preferredTimescale: 600))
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
                .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 7))
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
    }
}

struct PodcastSaveButton: View {
    @ObservedObject var library: PersonalLibrary
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    let action: () -> Void

    var body: some View {
        let saved = podcasts.savedEpisodeIDs.contains(episode.id) || library.playlists.contains { $0.contains(episode) }
        Button(action: action) {
            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(saved ? AppColors.spotifyGreen : Color.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.66), in: Circle())
        }
        .accessibilityLabel("Lưu tập vào danh sách phát")
        .accessibilityValue(saved ? "Đã lưu" : "")
    }
}

private struct PodcastVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    let gravity: AVLayerVideoGravity

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        view.videoLayer.videoGravity = gravity
        view.videoLayer.player = player
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.videoLayer.player = nil
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

private func podcastSeconds(_ time: CMTime?) -> Double {
    guard let seconds = time?.seconds, seconds.isFinite else { return 0 }
    return max(0, seconds)
}

private func podcastTime(_ seconds: Double) -> String {
    let total = Int(seconds)
    if total >= 3_600 {
        return String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

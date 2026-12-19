import SwiftUI

struct SpotifyEpisodeOptions: View {
    let store: PlayerStore
    let episode: SpotifyPodcastEpisode
    var onShow: (() -> Void)?
    var onDetails: (() -> Void)?
    var onSave: (() -> Void)?
    var onPreview: (() -> Void)?
    var onFullEpisode: (() -> Void)?
    var horizontalIcon = false

    @State private var showing = false
    @State private var openPickerAfterDismissal = false
    @State private var openPreviewAfterDismissal = false
    @State private var error: String?

    var body: some View {
        Button { showing = true } label: {
            Group {
                if horizontalIcon { Image(systemName: "ellipsis") }
                else { VerticalMoreIcon() }
            }
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tùy chọn tập")
        .sheet(isPresented: $showing, onDismiss: {
            if openPickerAfterDismissal {
                openPickerAfterDismissal = false
                if let onSave { onSave() } else { store.playlistEditorTarget = .episode(episode) }
            }
            if openPreviewAfterDismissal {
                openPreviewAfterDismissal = false
                (onFullEpisode ?? onPreview)?()
            }
        }) {
            PlaylistActionSheet {
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: episode.artwork, cornerRadius: 9, fallbackIcon: "mic")
                        .frame(width: 54, height: 54)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(episode.title).font(.headline).accessibilityAddTraits(.isHeader)
                        if let show = episode.show {
                            Text(show.title).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                ShareLink(item: episode.url) {
                    PlaylistActionLabel(title: "Chia sẻ liên kết", icon: "square.and.arrow.up", animated: true)
                }
                .buttonStyle(.plain)
                if onPreview != nil || onFullEpisode != nil {
                    PlaylistActionRow(title: onFullEpisode == nil ? "Xem trước toàn màn hình" : "Phát tập đầy đủ",
                                      icon: "play.rectangle") {
                        openPreviewAfterDismissal = true
                        showing = false
                    }
                }
                PlaylistActionRow(title: "Thêm vào danh sách phát", icon: "plus.circle") {
                    openPickerAfterDismissal = true
                    showing = false
                }
                ForEach(store.spotifyPersonalLibrary.frequentPlaylists()) { playlist in
                    PlaylistActionRow(title: playlist.title, subtitle: playlist.contains(episode) ? "Đã thêm" : "Thêm nhanh",
                                      icon: playlist.contains(episode) ? "checkmark.circle" : "music.note.list") {
                        do {
                            if !playlist.contains(episode) {
                                try store.spotifyPersonalLibrary.toggleEpisode(episode, in: playlist.id)
                            }
                            showing = false
                        } catch {
                            showing = false
                            self.error = "Không thể thêm tập vào danh sách phát."
                        }
                    }
                }
                if let onShow {
                    PlaylistActionRow(title: "Xem chương trình", icon: "mic") {
                        showing = false
                        onShow()
                    }
                }
                if let onDetails {
                    PlaylistActionRow(title: "Chi tiết tập", icon: "text.alignleft") {
                        showing = false
                        onDetails()
                    }
                }
            }
        }
        .libraryError($error)
    }
}

struct PodcastPreviewControl: View {
    @ObservedObject var podcasts: SpotifyPodcastStore
    let episode: SpotifyPodcastEpisode
    let beforePlayback: () -> Void
    var active: Bool { podcasts.previewID == episode.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                podcasts.togglePreviewSound(episode, beforeSound: beforePlayback)
            } label: {
                HStack(spacing: 8) {
                    if active && podcasts.previewPlaying && !podcasts.previewMuted {
                        PodcastPreviewWave()
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            let time = podcasts.previewPlayer?.currentTime().seconds ?? 0
                            let seconds = time.isFinite ? max(0, Int(time)) : 0
                            Text("Đang nghe thử \(String(format: "%02d:%02d", seconds / 60, seconds % 60))")
                                .monospacedDigit()
                        }
                    } else if active && podcasts.previewMuted {
                        Image(systemName: "speaker.slash.fill")
                        Text("Bật âm nghe thử")
                    } else if active {
                        ProgressView().controlSize(.small)
                        Text("Đang tải…")
                    } else {
                        Image(systemName: "waveform")
                        Text("Nghe thử")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .playerGlass(cornerRadius: 13, interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint(active && !podcasts.previewMuted ? "Tắt âm bản nghe thử" : "Bật âm bản nghe thử")
            if podcasts.previewFailedID == episode.id, let message = podcasts.previewError {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct PodcastSpokenPreview: View {
    @ObservedObject var podcasts: SpotifyPodcastStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.16)) { _ in
            let time = podcastSeconds(podcasts.previewPlayer?.currentTime())
            let text = podcasts.previewCaption.isEmpty
                ? PodcastPreviewCue.text(at: time, in: podcasts.previewSpeechCues) : podcasts.previewCaption
            if !text.isEmpty {
                MiniPlayerTitle(title: text, manualDrag: nil, active: podcasts.previewPlaying)
                    .id(text)
                    .frame(height: 36)
                    .padding(.horizontal, 8)
                    .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(height: 36)
    }
}

struct PodcastPreviewWave: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: reduceMotion)) { timeline in
            HStack(spacing: 2) {
                ForEach(0..<4) { index in
                    let phase = timeline.date.timeIntervalSinceReferenceDate * 9 + Double(index)
                    let height = reduceMotion ? 10.0 : 4 + abs(sin(phase)) * 12
                    Capsule().frame(width: 2.5, height: height)
                }
            }
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
        }
    }
}

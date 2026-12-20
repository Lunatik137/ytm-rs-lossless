import SwiftUI
import UIKit

struct PlaylistArtworkSource: Equatable {
    var cover: Data?
    var url: String?
    var fallbackURL: String?

    func palette() async -> ArtworkPalette? {
        if let cover, let image = UIImage(data: cover),
           let palette = ArtworkPalette.extract(from: image) {
            return palette
        }
        let candidates = ArtworkURL.candidates(primary: url, fallback: fallbackURL)
        guard let image = await ArtworkLoader.shared.image(from: candidates, maximumPixels: 320),
              !Task.isCancelled else { return nil }
        return ArtworkPalette.extract(from: image)
    }
}

extension PersonalPlaylist {
    var artworkSource: PlaylistArtworkSource {
        PlaylistArtworkSource(cover: cover, url: tracks.first?.artworkURL ?? episodes.first?.artwork,
                              fallbackURL: tracks.first?.youtubeThumbnailURL)
    }
}

let playlistDetailSurface = Color(hex: 0x101115)

struct PlaylistDetailPage<Artwork: View, Controls: View, Content: View>: View {
    let title: String
    let subtitle: String
    let description: String
    let tracks: [TrackItem]
    var loading = false
    var tracksUnavailable = false
    var episodesCount = 0
    let source: PlaylistArtworkSource
    let onBack: () -> Void
    let onRefresh: () async -> Void
    var onEdit: (() -> Void)?
    var onCover: (() -> Void)?
    @ViewBuilder let artwork: (CGFloat) -> Artwork
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.artworkRefreshGeneration) private var refreshGeneration
    @State private var armed = false
    @State private var artworkPalette: ArtworkPalette?

    private struct PaletteRequest: Equatable {
        let source: PlaylistArtworkSource
        let generation: UInt
    }

    var body: some View {
        let request = PaletteRequest(source: source, generation: refreshGeneration)
        return VStack(spacing: 0) {
            HStack {
                PlaylistIconButton(icon: "chevron.left", title: "Quay lại", action: onBack)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    playlistHeader
                    controls()
                        .padding(.horizontal, 18)
                    content()
                }
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await onRefresh() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { bounds in
                ZStack(alignment: .top) {
                    playlistDetailSurface
                    LinearGradient(
                        colors: [
                            artworkPalette?.primary ?? Color(hex: 0x42454D),
                            artworkPalette?.secondary ?? Color(hex: 0x292C33)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .opacity(0.65)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.16),
                                .init(color: .black.opacity(0.65), location: 0.48),
                                .init(color: .black.opacity(0.16), location: 0.82),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .frame(height: min(440, bounds.size.height * 0.9))
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .task(id: request) {
            let palette = await request.source.palette()
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                artworkPalette = palette
            }
        }
    }

    @ViewBuilder private var cover: some View {
        let size: CGFloat = dynamicTypeSize.isAccessibilitySize ? 128 : 112
        if let onCover {
            Button {
                if armed { armed = false; onCover() }
                else { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { armed = true } }
            } label: {
                artwork(size)
                    .blur(radius: armed ? 4 : 0)
                    .overlay {
                        if armed {
                            Color.black.opacity(0.38)
                            Image(systemName: "pencil").font(.title).foregroundStyle(.white)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(armed ? "Mở trình chỉnh sửa ảnh bìa" : "Hiện nút sửa ảnh bìa")
            .task(id: armed) {
                guard armed else { return }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                armed = false
            }
        } else {
            artwork(size)
        }
    }

    private var playlistHeader: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                cover
                    .shadow(color: .black.opacity(0.24), radius: 12, x: 0, y: 6)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                        .onTapGesture { onEdit?() }
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline.weight(.medium))
                    }
                    Text(trackSummary).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .onTapGesture { onEdit?() }
            }
        }
        .padding(.horizontal, 18)
    }

    private var trackSummary: String {
        if loading && tracks.isEmpty { return "Đang tải bài hát…" }
        if tracksUnavailable && tracks.isEmpty { return "Chưa tải được bài hát" }
        let seconds = tracks.reduce(0) { $0 + max(0, $1.effectiveDurationSec) }
        if tracks.isEmpty { return episodesCount > 0 ? "\(episodesCount) tập" : "0 bài hát · 0 phút" }
        let items = episodesCount > 0 ? "\(tracks.count) bài hát · \(episodesCount) tập" : "\(tracks.count) bài hát"
        if seconds == 0 { return items }
        let minutes = seconds / 60
        let duration = minutes == 0 ? "< 1 phút" : "\(minutes) phút"
        return "\(items) · \(duration)"
    }
}

struct PlaylistIconButton: View {
    let icon: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .playerGlass(cornerRadius: 15, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

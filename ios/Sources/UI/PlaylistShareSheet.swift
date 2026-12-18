import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SpotifyShareActions: View {
    let url: URL

    var body: some View {
        ShareLink(item: url) {
            Label("Chia sẻ liên kết Spotify", systemImage: "link")
        }
        Link(destination: url) {
            Label("Mở Spotify để chia sẻ", systemImage: "arrow.up.right")
        }
    }
}

struct SpotifyShareMenu<Label: View>: View {
    let url: URL
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu {
            SpotifyShareActions(url: url)
        } label: {
            label()
        }
        .accessibilityLabel("Chia sẻ trên Spotify")
    }
}
struct PlaylistShareContent {
    let title: String
    let subtitle: String
    let tracks: [TrackItem]
    let coverData: Data?
    let coverURL: String?
    let link: URL?
    let playlist: PersonalPlaylist?

    init(playlist: PersonalPlaylist) {
        title = playlist.title
        subtitle = playlist.itemSummary
        tracks = Array(playlist.tracks.prefix(4))
        coverData = playlist.cover
        coverURL = playlist.tracks.first?.artworkURL
        link = nil
        self.playlist = playlist
    }

    init(detail: CollectionDetail, link: URL) {
        title = detail.title
        subtitle = detail.platform == .SPOTIFY ? "Playlist Spotify" : "Playlist YouTube Music"
        tracks = Array(detail.tracks.prefix(4))
        coverData = nil
        coverURL = detail.thumb ?? detail.tracks.first?.artworkURL
        self.link = link
        playlist = nil
    }
}

struct PlaylistShareSheet: View {
    let content: PlaylistShareContent

    @Environment(\.dismiss) private var dismiss
    @State private var format = PlaylistCardFormat.square
    @State private var palette = PlaylistCardPalette.plum
    @State private var artwork: [Int: UIImage] = [:]
    @State private var loadingArtwork = true
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Picker("Định dạng ảnh", selection: $format) {
                        ForEach(PlaylistCardFormat.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)

                    TabView(selection: $format) {
                        ForEach(PlaylistCardFormat.allCases) { style in
                            GeometryReader { geometry in
                                let fit = max(0, min((geometry.size.width - 40) / style.size.width,
                                                     geometry.size.height / style.size.height))
                                PlaylistShareCard(image: card(style), rounded: true)
                                    .scaleEffect(fit)
                                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                            }
                            .tag(style)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(height: 366)

                    palettePicker
                    shareActions
                }
                .padding(.vertical, 12)
            }
            .navigationTitle("Chia sẻ playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .appSheetBackground()
        .preferredColorScheme(.dark)
        .presentationDetents([.height(620), .large])
        .presentationDragIndicator(.visible)
        .task { await loadArtwork() }
    }

    private var palettePicker: some View {
        HStack(spacing: 16) {
            ForEach(PlaylistCardPalette.allCases) { option in
                Button { palette = option } label: {
                    Circle()
                        .fill(option.gradient)
                        .frame(width: 32, height: 32)
                        .overlay {
                            Circle().strokeBorder(.white.opacity(palette == option ? 1 : 0.35), lineWidth: 2)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(palette == option ? .isSelected : [])
            }
        }
    }

    private var shareActions: some View {
        VStack(spacing: 10) {
            ShareLink(item: card(format), preview: SharePreview(content.title)) {
                Label("Chia sẻ ảnh", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .overlay(alignment: .trailing) {
                        if loadingArtwork {
                            ProgressView()
                                .accessibilityLabel("Đang tải ảnh cho thẻ chia sẻ")
                        }
                    }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(hex: 0xC86250))

            if let link = content.link {
                ViewThatFits(in: .horizontal) {
                    HStack { linkActions(link) }
                    VStack { linkActions(link) }
                }
            } else if let playlist = content.playlist {
                ShareLink(item: PlaylistTransfer(playlist: playlist), preview: SharePreview(playlist.title)) {
                    Label("Gửi tệp playlist", systemImage: "doc")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func linkActions(_ link: URL) -> some View {
        Button {
            UIPasteboard.general.url = link
            copied = true
        } label: {
            Label(copied ? "Đã sao chép" : "Sao chép link", systemImage: copied ? "checkmark" : "link")
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.bordered)
        ShareLink(item: link) {
            Label("Gửi liên kết", systemImage: "paperplane")
                .frame(maxWidth: .infinity, minHeight: 30)
        }
        .buttonStyle(.bordered)
    }

    private func card(_ style: PlaylistCardFormat) -> PlaylistCardImage {
        PlaylistCardImage(
            title: content.title,
            subtitle: content.subtitle,
            cover: artwork[-1] ?? artwork[0],
            rows: content.tracks.enumerated().map { index, track in
                PlaylistCardImage.Row(title: track.title, artist: track.artist, cover: artwork[index])
            },
            format: style,
            palette: palette
        )
    }

    private func loadArtwork() async {
        if let data = content.coverData { artwork[-1] = UIImage(data: data) }
        let trackSources = content.tracks.enumerated().map { index, track in
            (index, ArtworkURL.candidates(primary: track.artworkURL, fallback: track.youtubeThumbnailURL))
        }
        var sources = trackSources
        if artwork[-1] == nil {
            let fallback = content.tracks.first?.youtubeThumbnailURL
            sources.append((-1, ArtworkURL.candidates(primary: content.coverURL, fallback: fallback)))
        }
        await withTaskGroup(of: (Int, UIImage?).self) { group in
            for (index, urls) in sources where !urls.isEmpty {
                group.addTask { (index, await ArtworkLoader.shared.image(from: urls, maximumPixels: 384)) }
            }
            for await (index, image) in group {
                guard !Task.isCancelled else { return }
                artwork[index] = image
            }
        }
        if !Task.isCancelled { loadingArtwork = false }
    }
}

private enum PlaylistCardFormat: String, CaseIterable, Identifiable {
    case square, story

    var id: Self { self }
    var title: String { self == .square ? "Vuông" : "Tin dọc" }
    var size: CGSize { CGSize(width: 360, height: self == .square ? 360 : 640) }
}

private enum PlaylistCardPalette: String, CaseIterable, Identifiable {
    case plum, ocean, ember

    var id: Self { self }

    var title: String {
        switch self {
        case .plum: return "Mận tím"
        case .ocean: return "Xanh biển"
        case .ember: return "Đỏ gạch"
        }
    }

    var gradient: LinearGradient {
        let colors: [Color]
        switch self {
        case .plum: colors = [Color(hex: 0x694576), Color(hex: 0x20192E)]
        case .ocean: colors = [Color(hex: 0x276870), Color(hex: 0x092A38)]
        case .ember: colors = [Color(hex: 0x9A443E), Color(hex: 0x371E2B)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

private struct PlaylistCardImage: Transferable {
    struct Row {
        let title: String
        let artist: String
        let cover: UIImage?
    }

    let title: String
    let subtitle: String
    let cover: UIImage?
    let rows: [Row]
    let format: PlaylistCardFormat
    let palette: PlaylistCardPalette

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation<PlaylistCardImage>(exportedContentType: .png) { card in
            let data = try await card.pngData()
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("Spotube-\(card.format.rawValue)-\(UUID().uuidString.prefix(8))")
                .appendingPathExtension("png")
            try data.write(to: file, options: .atomic)
            return SentTransferredFile(file)
        }
    }

    @MainActor
    private func pngData() throws -> Data {
        let renderer = ImageRenderer(content: PlaylistShareCard(image: self, rounded: false))
        renderer.scale = 3
        renderer.isOpaque = true
        guard let data = renderer.uiImage?.pngData() else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}

private struct PlaylistShareCard: View {
    let image: PlaylistCardImage
    let rounded: Bool
    private var story: Bool { image.format == .story }

    var body: some View {
        VStack(alignment: .leading, spacing: story ? 18 : 10) {
            if story {
                art(image.cover, size: 174, corner: 18)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 20)
                heading
            } else {
                HStack(spacing: 14) {
                    art(image.cover, size: 78, corner: 11)
                    heading
                }
            }

            if !image.rows.isEmpty {
                VStack(spacing: story ? 8 : 4) {
                    ForEach(image.rows.indices, id: \.self) { index in
                        trackRow(image.rows[index], number: index + 1)
                    }
                }
                .padding(.vertical, 8)
                .background(.black.opacity(0.19), in: RoundedRectangle(cornerRadius: 14))
            }

            Spacer(minLength: 0)
            Label("Spotube", systemImage: "waveform")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .padding(.top, 2)
        }
        .foregroundStyle(.white)
        .padding(story ? 26 : 20)
        .frame(width: image.format.size.width, height: image.format.size.height)
        .background(image.palette.gradient)
        .clipShape(RoundedRectangle(cornerRadius: rounded ? 22 : 0))
        .environment(\.dynamicTypeSize, .large)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(image.title)
                .font(.system(size: story ? 30 : 23, weight: .heavy, design: .rounded))
                .lineLimit(2)
            Text(image.subtitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func trackRow(_ row: PlaylistCardImage.Row, number: Int) -> some View {
        HStack(spacing: 9) {
            Text("\(number)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.73))
                .frame(width: 16)
            art(row.cover, size: story ? 40 : 32, corner: 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(row.artist).font(.system(size: 11)).foregroundStyle(.white.opacity(0.77)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
    }

    private func art(_ image: UIImage?, size: CGFloat, corner: CGFloat) -> some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.12)
                    .overlay { Image(systemName: "music.note").font(.system(size: size * 0.36)) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner))
        .accessibilityHidden(true)
    }
}

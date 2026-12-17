import SwiftUI

struct SearchDiscoveryView: View {
    @ObservedObject var store: PlayerStore

    private let topics = [
        Topic(title: "Nhạc Việt", query: "Nhạc Việt mới", icon: "music.note", color: 0x8E3163, cover: "07c446a3f88bbf7cd5dc159e"),
        Topic(title: "Pop", query: "Pop hits", icon: "sparkles", color: 0x4C4CA3, cover: "21a4937872f1dc81e2f37cd1"),
        Topic(title: "Thư giãn", query: "Nhạc chill thư giãn", icon: "moon.stars", color: 0x285D6B, cover: "0408713c731caaf1f800615a"),
        Topic(title: "Rap & Hip-Hop", query: "Rap Hip-Hop", icon: "mic", color: 0x8B4137, cover: "2ff8c7fee99b375152a6a10b"),
        Topic(title: "K-Pop", query: "K-Pop hits", icon: "music.note.list", color: 0x693B8F, cover: "85282fe04a5f3a07a1750d83"),
        Topic(title: "Tập trung", query: "Nhạc tập trung học tập", icon: "headphones", color: 0x2B6957, cover: "6020f2f6476db518ef747da4")
    ]

    var body: some View {
        let isSpotify = store.platform == .SPOTIFY
        let tracks = isSpotify ? store.spotifyHome.recommendedTracks : store.ytmHome.quickPicks
        let shelves = isSpotify ? store.spotifyHome.shelves : store.ytmHome.shelves

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if isSpotify {
                    spotifyTopics
                } else {
                    youtubeDiscovery
                }

                if !tracks.isEmpty {
                    SectionHeaderView(title: "Gợi ý nghe")
                    ForEach(Array(tracks.prefix(4).enumerated()), id: \.offset) { index, track in
                        TrackRowView(
                            track: track,
                            highlight: store.currentTrack?.id == track.id,
                            accent: store.accentColor,
                            isDownloaded: store.downloadedTracks.contains { $0.id == track.id },
                            downloadProgress: store.downloadProgress[track.id],
                            onDownload: { store.downloadTrack(track) },
                            onInfo: { store.detailTrack = track }
                        ) {
                            store.playQueue(tracks, startIndex: index)
                        }
                    }
                }
                ForEach(shelves.filter { !$0.cards.isEmpty }.prefix(2)) { shelf in
                    SectionHeaderView(title: shelf.title.isEmpty ? "Đề xuất" : shelf.title)
                    CardShelfRow(cards: Array(shelf.cards.prefix(8))) { store.openCard($0) }
                }
            }
            .padding(.bottom, 12)
        }
        .refreshable {
            let refresh = await store.refreshAll()
            if !isSpotify {
                await store.loadDiscoveryVideos(force: true)
            }
            await refresh.value
        }
        .task(id: isSpotify) {
            if !isSpotify { await store.loadDiscoveryVideos() }
        }
    }

    private var spotifyTopics: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "Khám phá theo chủ đề")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 12)], spacing: 12) {
                ForEach(topics) { topic in
                    Button {
                        store.submitSearch(topic.query)
                    } label: {
                        Text(topic.title)
                            .font(.headline)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 12)
                            .padding(.trailing, 65)
                            .frame(maxWidth: .infinity, minHeight: 94, alignment: .leading)
                            .background(alignment: .trailing) {
                                AsyncArtworkView(urlString: "https://i.scdn.co/image/ab67706f00000002\(topic.cover)",
                                                 cornerRadius: 8, fallbackIcon: topic.icon)
                                    .frame(width: 70, height: 70)
                                    .rotationEffect(.degrees(12))
                                    .offset(x: 7, y: 14)
                            }
                            .background {
                                LinearGradient(colors: [Color(hex: topic.color), AppColors.ytmSurface],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var youtubeDiscovery: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 8) {
                youtubeShortcut("Nhạc mới", icon: "sparkles", query: "Nhạc Việt mới")
                youtubeShortcut("Bảng xếp hạng", icon: "chart.line.uptrend.xyaxis", query: "Bảng xếp hạng nhạc Việt")
                youtubeShortcut("Tâm trạng", icon: "waveform", query: "Tuyển tập nhạc theo tâm trạng")
            }
            .padding(.horizontal, 16)

            let videos = store.discoveryVideos
            if !videos.isEmpty {
                SectionHeaderView(title: "Video nhạc")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in
                            Button {
                                store.playQueue(videos, startIndex: index)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    AsyncArtworkView(urlString: video.artworkURL, fallbackURLString: video.youtubeThumbnailURL)
                                        .frame(width: 184, height: 104)
                                    Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(video.artist).font(.caption).foregroundStyle(AppColors.textSecondary).lineLimit(1)
                                }
                                .frame(width: 184, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private func youtubeShortcut(_ title: String, icon: String, query: String) -> some View {
        Button {
            store.submitSearch(query)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(store.accentColor)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
            .padding(12)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private struct Topic: Identifiable {
        let title: String
        let query: String
        let icon: String
        let color: UInt32
        let cover: String

        var id: String { query }
    }
}

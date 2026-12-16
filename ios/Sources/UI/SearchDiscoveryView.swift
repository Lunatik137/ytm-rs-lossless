import SwiftUI

struct SearchDiscoveryView: View {
    @ObservedObject var store: PlayerStore

    private let topics = [
        Topic(title: "Nhạc Việt", query: "Nhạc Việt mới", icon: "music.note", color: 0x8E3163),
        Topic(title: "Pop", query: "Pop hits", icon: "sparkles", color: 0x4C4CA3),
        Topic(title: "Thư giãn", query: "Nhạc chill thư giãn", icon: "moon.stars", color: 0x285D6B),
        Topic(title: "Rap & Hip-Hop", query: "Rap Hip-Hop", icon: "mic", color: 0x8B4137),
        Topic(title: "K-Pop", query: "K-Pop hits", icon: "music.note.list", color: 0x693B8F),
        Topic(title: "Tập trung", query: "Nhạc tập trung học tập", icon: "headphones", color: 0x2B6957)
    ]

    var body: some View {
        let isSpotify = store.platform == .SPOTIFY
        let tracks = isSpotify ? store.spotifyHome.recommendedTracks : store.ytmHome.quickPicks
        let shelves = isSpotify ? store.spotifyHome.shelves : store.ytmHome.shelves

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                SectionHeaderView(title: "Khám phá theo chủ đề")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 10)], spacing: 10) {
                    ForEach(topics) { topic in
                        Button {
                            store.submitSearch(topic.query)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Image(systemName: topic.icon)
                                    .font(.system(size: 20, weight: .medium))
                                    .accessibilityHidden(true)
                                Text(topic.title)
                                    .font(.headline)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
                            .background {
                                LinearGradient(
                                    colors: [Color(hex: topic.color), AppColors.ytmSurface],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)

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
    }

    private struct Topic: Identifiable {
        let title: String
        let query: String
        let icon: String
        let color: UInt32

        var id: String { query }
    }
}

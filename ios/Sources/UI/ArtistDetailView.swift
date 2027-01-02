import SwiftUI
import AVFoundation
import UIKit

private struct ArtistPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

struct ArtistDetailView: View {
    @ObservedObject var store: PlayerStore
    let detail: CollectionDetail

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAllPopularTracks = false
    @State private var showingDiscography = false
    @State private var showingAbout = false
    @State private var showingPreviewFeed = false
    @State private var isFollowed = false
    @State private var togglingFollow = false
    @State private var scrollOffset: CGFloat = 0
    @State private var contentAppeared = false

    private var profile: ArtistProfileDetail {
        detail.artistProfile ?? ArtistProfileDetail(avatarImage: detail.thumb)
    }

    private var heroImageURL: String? {
        profile.headerImage ?? profile.galleryImages.first ?? profile.avatarImage ?? detail.thumb
    }

    private var aboutImageURL: String? {
        profile.galleryImages.first ?? profile.headerImage ?? profile.avatarImage ?? detail.thumb
    }

    private var popularReleases: [ArtistReleaseItem] {
        let base = profile.popularReleases.isEmpty ? profile.allReleases : profile.popularReleases
        return Array(base.prefix(4))
    }

    private var isPlayingThisArtist: Bool {
        guard store.isPlaying, let current = store.currentTrack else { return false }
        return detail.tracks.contains { $0.id == current.id }
    }

    private var stickyOpacity: Double {
        let progress = (-scrollOffset - 180) / 70
        return min(max(Double(progress), 0), 1)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(hex: 0x121212).ignoresSafeArea()

            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    GeometryReader { geo in
                        Color.clear
                            .preference(key: ArtistScrollOffsetKey.self, value: geo.frame(in: .named("artistScroll")).minY)
                    }
                    .frame(height: 0)

                    heroHeader

                    VStack(alignment: .leading, spacing: 22) {
                        statsAndControls

                        if store.loadingCollection && detail.tracks.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView().tint(AppColors.providerAccent(detail.platform)).padding(28)
                                Spacer()
                            }
                        }

                        if !detail.tracks.isEmpty {
                            popularTracksSection
                        }

                        if !popularReleases.isEmpty {
                            popularReleasesSection
                        }

                        if !profile.featuring.isEmpty {
                            featuringSection
                        }

                        if !profile.biography.isEmpty || aboutImageURL != nil {
                            aboutCardSection
                        }

                        if !profile.relatedArtists.isEmpty {
                            relatedArtistsSection
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 32)
                    .opacity(contentAppeared ? 1 : 0)
                    .offset(y: (contentAppeared || reduceMotion) ? 0 : 14)
                    .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86), value: contentAppeared)
                }
            }
            .coordinateSpace(name: "artistScroll")
            .onPreferenceChange(ArtistScrollOffsetKey.self) { scrollOffset = $0 }

            stickyTopBar
        }
        .onAppear {
            isFollowed = profile.isFollowed
            contentAppeared = true
        }
        .onChange(of: detail.id) { _ in
            showAllPopularTracks = false
            isFollowed = profile.isFollowed
            contentAppeared = false
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                contentAppeared = true
            }
        }
        .onChange(of: detail.artistProfile?.isFollowed) { updated in
            if let updated { isFollowed = updated }
        }
        .sheet(isPresented: $showingDiscography) {
            ArtistDiscographySheet(store: store, artistName: detail.title, profile: profile)
        }
        .sheet(isPresented: $showingAbout) {
            ArtistAboutSheet(artistName: detail.title, avatarURL: profile.avatarImage ?? detail.thumb, profile: profile)
        }
        .fullScreenCover(isPresented: $showingPreviewFeed) {
            ArtistTrackPreviewFeedView(
                store: store,
                detail: detail,
                profile: profile,
                isFollowed: $isFollowed
            )
        }
    }

    // MARK: - Sticky Top Bar

    private var stickyTopBar: some View {
        HStack(spacing: 12) {
            Button {
                store.closeCollection()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Quay lại")

            Spacer()

            Text(detail.title)
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .opacity(stickyOpacity)

            Spacer()

            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
            Color(hex: 0x121212)
                .opacity(stickyOpacity * 0.94)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - Hero Banner

    private var heroHeader: some View {
        let stretch = (!reduceMotion && scrollOffset > 0) ? scrollOffset : 0
        return ZStack(alignment: .bottomLeading) {
            AsyncArtworkView(urlString: heroImageURL, cornerRadius: 0, fallbackIcon: "person.fill", fallbackTint: Color(hex: 0x262626))
                .frame(height: 310 + stretch)
                .frame(maxWidth: .infinity)
                .clipped()
                .offset(y: -stretch / 2)

            LinearGradient(
                colors: [
                    Color.black.opacity(0.25),
                    Color.black.opacity(0.15),
                    Color(hex: 0x121212).opacity(0.72),
                    Color(hex: 0x121212)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(detail.title)
                    .font(.system(size: 40, weight: .black))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.65)
                    .shadow(color: .black.opacity(0.6), radius: 8, y: 2)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .opacity(max(0, 1 - stickyOpacity * 1.15))
        }
        .frame(height: 310)
    }

    // MARK: - Stats & Controls Row

    private var statsAndControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let listeners = profile.monthlyListeners, listeners > 0 {
                Text("\(Self.formatCompactVietnamese(listeners)) người nghe hằng tháng")
                    .font(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
            } else if let followers = profile.followers, followers > 0 {
                Text("\(Self.formatCompactVietnamese(followers)) người theo dõi")
                    .font(.subheadline)
                    .foregroundStyle(AppColors.textSecondary)
            }

            HStack(spacing: 14) {
                if let previewThumb = detail.tracks.first?.artworkURL ?? profile.avatarImage ?? detail.thumb {
                    Button {
                        if !detail.tracks.isEmpty {
                            showingPreviewFeed = true
                        }
                    } label: {
                        ZStack(alignment: .trailing) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 30, height: 36)
                                .offset(x: 4)
                            AsyncArtworkView(urlString: previewThumb, cornerRadius: 6)
                                .frame(width: 34, height: 42)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.55), lineWidth: 1.4))
                        }
                        .padding(.trailing, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ArtistPressButtonStyle(scale: 0.92))
                    .disabled(detail.tracks.isEmpty)
                    .accessibilityLabel("Xem preview các bài hát của \(detail.title)")
                }

                if detail.platform == .SPOTIFY {
                    Button {
                        guard !togglingFollow else { return }
                        togglingFollow = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        let current = isFollowed
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8)) {
                            isFollowed = !current
                        }
                        Task {
                            let ok = await store.toggleFollowArtist(detail.id, currentlyFollowed: current)
                            if !ok {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                    isFollowed = current
                                }
                            }
                            togglingFollow = false
                        }
                    } label: {
                        Text(isFollowed ? "Đang theo dõi" : "Theo dõi")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .overlay(
                                Capsule().stroke(Color.white.opacity(isFollowed ? 0.85 : 0.45), lineWidth: 1)
                            )
                    }
                    .buttonStyle(ArtistPressButtonStyle(scale: 0.95))
                }

                Menu {
                    if let url = detail.artistShareURL {
                        Button {
                            UIPasteboard.general.string = url.absoluteString
                            store.statusMessage = "Đã sao chép liên kết nghệ sĩ"
                        } label: {
                            Label("Sao chép liên kết", systemImage: "link")
                        }
                    }
                    if !detail.tracks.isEmpty {
                        Button {
                            store.playQueue(detail.tracks.shuffled(), startIndex: 0)
                        } label: {
                            Label("Phát ngẫu nhiên", systemImage: "shuffle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(AppColors.textSecondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }

                Spacer()

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78)) {
                        store.toggleShuffle()
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(store.shuffleEnabled ? AppColors.providerAccent(detail.platform) : AppColors.textSecondary)
                        Circle()
                            .fill(store.shuffleEnabled ? AppColors.providerAccent(detail.platform) : .clear)
                            .frame(width: 4, height: 4)
                            .scaleEffect(store.shuffleEnabled ? 1.0 : 0.2)
                    }
                    .frame(width: 40, height: 40)
                }
                .buttonStyle(ArtistPressButtonStyle(scale: 0.90))
                .accessibilityLabel("Phát ngẫu nhiên")

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let currentInArtist = store.currentTrack.map { cur in
                        detail.tracks.contains(where: { $0.libraryKey == cur.libraryKey })
                    } ?? false
                    if isPlayingThisArtist || currentInArtist {
                        store.togglePlayPause()
                    } else if !detail.tracks.isEmpty {
                        let list = store.shuffleEnabled ? detail.tracks.shuffled() : detail.tracks
                        store.playQueue(list, startIndex: 0)
                    }
                } label: {
                    Image(systemName: isPlayingThisArtist ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(detail.platform == .SPOTIFY ? .black : .white)
                        .offset(x: isPlayingThisArtist ? 0 : 1.5)
                        .frame(width: 52, height: 52)
                        .background(AppColors.providerAccent(detail.platform), in: Circle())
                        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.8), value: isPlayingThisArtist)
                }
                .buttonStyle(ArtistPressButtonStyle(scale: 0.92))
                .disabled(detail.tracks.isEmpty)
                .accessibilityLabel(isPlayingThisArtist ? "Tạm dừng" : "Phát")
            }
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Popular Tracks

    private var popularTracksSection: some View {
        let visibleTracks = showAllPopularTracks ? detail.tracks : Array(detail.tracks.prefix(5))
        return VStack(alignment: .leading, spacing: 10) {
            Text("Phổ biến")
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            LazyVStack(spacing: 2) {
                ForEach(Array(visibleTracks.enumerated()), id: \.offset) { index, track in
                    let isCurrent = store.currentTrack?.id == track.id
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(isCurrent ? AppColors.providerAccent(detail.platform) : .white.opacity(0.85))
                            .frame(width: 20, alignment: .center)

                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 4, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 48, height: 48)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(isCurrent ? AppColors.providerAccent(detail.platform) : .white)
                                .lineLimit(1)

                            HStack(spacing: 5) {
                                if track.explicit {
                                    Text("E")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.black)
                                        .frame(width: 14, height: 14)
                                        .background(Color.white.opacity(0.72), in: RoundedRectangle(cornerRadius: 2.5))
                                }
                                if let pc = track.playcount, pc > 0 {
                                    Text(Self.formatFullNumber(pc))
                                        .font(.caption)
                                        .foregroundStyle(AppColors.textSecondary)
                                        .lineLimit(1)
                                } else {
                                    Text(track.artist)
                                        .font(.caption)
                                        .foregroundStyle(AppColors.textSecondary)
                                        .lineLimit(1)
                                }
                            }
                        }

                        Spacer()

                        let downloaded = store.downloadedTracks.contains { $0.libraryKey == track.libraryKey }
                        CircularDownloadButton(
                            isDownloaded: downloaded,
                            progress: store.downloadProgress[track.id],
                            accent: AppColors.providerAccent(detail.platform),
                            size: 28
                        ) {
                            store.downloadTrack(track)
                        }
                        .accessibilityLabel(downloaded ? "Đã tải xuống" : "Tải bài hát")

                        Button {
                            store.detailTrack = track
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16))
                                .foregroundStyle(AppColors.textSecondary)
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        store.playQueue(detail.tracks, startIndex: index)
                    }
                }
            }

            if detail.tracks.count > 5 {
                HStack {
                    Spacer()
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)) {
                            showAllPopularTracks.toggle()
                        }
                    } label: {
                        Text(showAllPopularTracks ? "Ẩn bớt" : "Hiện thêm")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .frame(height: 34)
                            .overlay(Capsule().stroke(Color.white.opacity(0.42), lineWidth: 1))
                    }
                    .buttonStyle(ArtistPressButtonStyle(scale: 0.95))
                    Spacer()
                }
                .padding(.top, 6)
            }
        }
    }

    // MARK: - Popular Releases

    private var popularReleasesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Bản phát hành nổi tiếng")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Spacer()
                Button("Hiện tất cả") {
                    showingDiscography = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppColors.textSecondary)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            VStack(spacing: 12) {
                ForEach(popularReleases) { release in
                    Button {
                        store.openCard(release.asCard)
                    } label: {
                        HStack(spacing: 14) {
                            AsyncArtworkView(urlString: release.thumb, cornerRadius: 6)
                                .frame(width: 74, height: 74)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(release.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(release.subtitleText)
                                    .font(.subheadline)
                                    .foregroundStyle(AppColors.textSecondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if profile.allReleases.count > 4 {
                HStack {
                    Spacer()
                    Button {
                        showingDiscography = true
                    } label: {
                        Text("Xem danh sách đĩa nhạc")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .frame(height: 36)
                            .overlay(Capsule().stroke(Color.white.opacity(0.42), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Featuring / Appears On

    private var featuringSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Có sự xuất hiện của \(detail.title)")
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(profile.featuring.prefix(12)) { card in
                        Button {
                            store.openCard(card)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                AsyncArtworkView(urlString: card.thumb, cornerRadius: 6)
                                    .frame(width: 148, height: 148)
                                Text(card.subtitle.isEmpty ? card.title : card.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(AppColors.textSecondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(width: 148, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - About Card

    private var aboutCardSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Giới thiệu")
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            Button {
                showingAbout = true
            } label: {
                VStack(alignment: .leading, spacing: 0) {
                    if let img = aboutImageURL {
                        AsyncArtworkView(urlString: img, cornerRadius: 0, fallbackIcon: "person.fill")
                            .frame(height: 250)
                            .frame(maxWidth: .infinity)
                            .clipped()
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(detail.title)
                                    .font(.title3.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                if let listeners = profile.monthlyListeners, listeners > 0 {
                                    Text("\(Self.formatCompactVietnamese(listeners)) người nghe hằng tháng")
                                        .font(.subheadline)
                                        .foregroundStyle(AppColors.textSecondary)
                                }
                            }
                            Spacer()
                            if detail.platform == .SPOTIFY {
                                Text(isFollowed ? "Đang theo dõi" : "Theo dõi")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 32)
                                    .overlay(Capsule().stroke(Color.white.opacity(0.45), lineWidth: 1))
                            }
                        }

                        if !profile.biography.isEmpty {
                            HStack(alignment: .bottom, spacing: 4) {
                                Text(profile.biography)
                                    .font(.subheadline)
                                    .foregroundStyle(AppColors.textSecondary)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                                Text("hiện thêm")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .padding(16)
                }
                .background(Color(hex: 0x1F1F1F))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(ArtistPressButtonStyle(scale: 0.97))
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Related Artists ("Người hâm mộ cũng thích")

    private var relatedArtistsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Người hâm mộ cũng thích")
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(profile.relatedArtists.prefix(15)) { artist in
                        Button {
                            store.openCard(artist)
                        } label: {
                            VStack(spacing: 10) {
                                AsyncArtworkView(urlString: artist.thumb, cornerRadius: 68, fallbackIcon: "person.fill")
                                    .frame(width: 136, height: 136)
                                    .clipShape(Circle())
                                Text(artist.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(width: 136)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - Number Formatters

    static func formatCompactVietnamese(_ value: Int64) -> String {
        if value >= 1_000_000 {
            let millions = Double(value) / 1_000_000.0
            let formatted = String(format: "%.1f", millions)
                .replacingOccurrences(of: ".", with: ",")
                .replacingOccurrences(of: ",0", with: "")
            return "\(formatted) Tr"
        }
        if value >= 1_000 {
            return formatFullNumber(value)
        }
        return "\(value)"
    }

    static func formatFullNumber(_ value: Int64) -> String {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        fmt.groupingSeparator = "."
        return fmt.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

private struct ArtistScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Full About Sheet (Matches Spotify About Detail)

private struct ArtistAboutSheet: View {
    let artistName: String
    let avatarURL: String?
    let profile: ArtistProfileDetail
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var gallery: [String] {
        var urls = profile.galleryImages
        if urls.isEmpty, let header = profile.headerImage { urls.append(header) }
        if urls.isEmpty, let avatar = avatarURL { urls.append(avatar) }
        return urls
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !gallery.isEmpty {
                        if gallery.count == 1 {
                            AsyncArtworkView(urlString: gallery[0], cornerRadius: 8)
                                .frame(height: 320)
                                .frame(maxWidth: .infinity)
                                .clipped()
                        } else {
                            TabView {
                                ForEach(gallery, id: \.self) { img in
                                    AsyncArtworkView(urlString: img, cornerRadius: 8)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .clipped()
                                }
                            }
                            .frame(height: 320)
                            .tabViewStyle(.page(indexDisplayMode: .automatic))
                        }
                    }

                    VStack(alignment: .leading, spacing: 18) {
                        if let listeners = profile.monthlyListeners, listeners > 0 {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ArtistDetailView.formatFullNumber(listeners))
                                    .font(.system(size: 34, weight: .black))
                                    .foregroundStyle(.white)
                                Text("người nghe hằng tháng")
                                    .font(.subheadline)
                                    .foregroundStyle(AppColors.textSecondary)
                            }
                        }

                        if !profile.biography.isEmpty {
                            Text(profile.biography)
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.86))
                                .lineSpacing(4)
                        }

                        HStack(spacing: 10) {
                            AsyncArtworkView(urlString: avatarURL, cornerRadius: 16, fallbackIcon: "person.fill")
                                .frame(width: 32, height: 32)
                                .clipShape(Circle())
                            Text("Đăng bởi \(artistName)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }

                        artistInfoBox

                        if !profile.externalLinks.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(profile.externalLinks) { link in
                                    if let url = URL(string: link.url) {
                                        Button {
                                            openURL(url)
                                        } label: {
                                            HStack(spacing: 14) {
                                                Image(systemName: socialIcon(for: link.name))
                                                    .font(.system(size: 18, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .frame(width: 28, height: 28)
                                                Text(socialLabel(for: link.name))
                                                    .font(.body.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 32)
                }
            }
            .background(Color(hex: 0x121212).ignoresSafeArea())
            .navigationTitle(artistName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var artistInfoBox: some View {
        let totalReleases = profile.allReleases.count
        let sinceYear = profile.earliestReleaseYear
        let featNames = profile.featuring.prefix(3).map(\.title)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Thông tin nghệ sĩ")
                .font(.headline.bold())
                .foregroundStyle(.white)

            if totalReleases > 0 {
                let releaseText = sinceYear.map {
                    "Đã phát hành nhạc từ năm \($0), với \(totalReleases) album, EP, đĩa đơn hoặc bản phối."
                } ?? "Hiện có \(totalReleases) album, EP và đĩa đơn."
                infoRow(icon: "music.note", iconColor: .white.opacity(0.85), text: releaseText)
            }

            if !featNames.isEmpty {
                infoRow(
                    icon: "music.note.list",
                    iconColor: .white.opacity(0.85),
                    text: "Có nhạc xuất hiện trong các danh sách phát \(featNames.joined(separator: ", "))."
                )
            }

            if let followers = profile.followers, followers > 0 {
                infoRow(
                    icon: "person.2.fill",
                    iconColor: .white.opacity(0.85),
                    text: "\(ArtistDetailView.formatFullNumber(followers)) người đang theo dõi hồ sơ nghệ sĩ này."
                )
            }
        }
        .padding(16)
        .background(Color(hex: 0x1F1F1F), in: RoundedRectangle(cornerRadius: 14))
    }

    private func infoRow(icon: String, iconColor: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(iconColor)
                .frame(width: 22, alignment: .center)
                .padding(.top, 2)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func socialIcon(for name: String) -> String {
        switch name.uppercased() {
        case "FACEBOOK": return "f.circle.fill"
        case "INSTAGRAM": return "camera.aperture"
        case "TWITTER", "X": return "at"
        case "WIKIPEDIA": return "book.closed.fill"
        case "TIKTOK": return "music.note"
        default: return "globe"
        }
    }

    private func socialLabel(for name: String) -> String {
        switch name.uppercased() {
        case "FACEBOOK": return "Facebook"
        case "INSTAGRAM": return "Instagram"
        case "TWITTER": return "Twitter / X"
        case "WIKIPEDIA": return "Wikipedia"
        case "TIKTOK": return "TikTok"
        default: return name.capitalized
        }
    }
}

// MARK: - Full Discography Sheet

private struct ArtistDiscographySheet: View {
    @ObservedObject var store: PlayerStore
    let artistName: String
    let profile: ArtistProfileDetail
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if !profile.albums.isEmpty {
                        releaseGroup(title: "Album", items: profile.albums)
                    }
                    if !profile.singles.isEmpty {
                        releaseGroup(title: "Đĩa đơn và EP", items: profile.singles)
                    }
                    if !profile.compilations.isEmpty {
                        releaseGroup(title: "Tuyển tập", items: profile.compilations)
                    }
                    if profile.albums.isEmpty && profile.singles.isEmpty && profile.compilations.isEmpty {
                        releaseGroup(title: "Tất cả bản phát hành", items: profile.allReleases)
                    }
                }
                .padding(.vertical, 16)
            }
            .background(Color(hex: 0x121212).ignoresSafeArea())
            .navigationTitle("Danh sách đĩa nhạc")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Đóng") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func releaseGroup(title: String, items: [ArtistReleaseItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            ForEach(items) { release in
                Button {
                    dismiss()
                    store.openCard(release.asCard)
                } label: {
                    HStack(spacing: 14) {
                        AsyncArtworkView(urlString: release.thumb, cornerRadius: 6)
                            .frame(width: 68, height: 68)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(release.title)
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(release.subtitleText)
                                .font(.subheadline)
                                .foregroundStyle(AppColors.textSecondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Spotify-Style Fullscreen Track Preview Feed

@MainActor
private final class ArtistPreviewAudioController: ObservableObject {
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var isMuted = false {
        didSet { player?.isMuted = isMuted }
    }

    private struct PreparedPreview {
        let item: AVPlayerItem
        let isShortPreview: Bool
        let seekTargetSec: Double
    }

    private var player: AVPlayer?
    private var loadTask: Task<Void, Never>?
    private var preloadTasks: [String: Task<Void, Never>] = [:]
    private var warmCache: [String: PreparedPreview] = [:]
    private var activeTrackId: String?

    func playPodcastPreview(for episode: SpotifyPodcastEpisode, podcasts: SpotifyPodcastStore) {
        let id = "ep:\(episode.id)"
        if activeTrackId == id, player != nil { return }
        loadTask?.cancel()
        loadTask = nil
        player?.pause()
        player = nil
        activeTrackId = id
        isPlaying = false
        if let direct = episode.previewURL {
            let item = AVPlayerItem(url: direct)
            item.preferredForwardBufferDuration = 2.0
            startPrepared(PreparedPreview(item: item, isShortPreview: true, seekTargetSec: 0), trackId: id)
            return
        }
        isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            let url = await podcasts.audioPreviewURL(for: episode)
            guard !Task.isCancelled, self.activeTrackId == id else { return }
            if let url {
                let item = AVPlayerItem(url: url)
                item.preferredForwardBufferDuration = 2.0
                self.startPrepared(PreparedPreview(item: item, isShortPreview: true, seekTargetSec: 0), trackId: id)
            } else {
                self.isLoading = false
            }
        }
    }

    func playPreview(for track: TrackItem, store: PlayerStore, upcoming: [TrackItem]) {
        if activeTrackId == track.id, player != nil {
            schedulePreloads(upcoming, keeping: track.id, store: store)
            return
        }
        loadTask?.cancel()
        loadTask = nil
        player?.pause()
        player = nil
        activeTrackId = track.id
        isPlaying = false

        if let ready = warmCache.removeValue(forKey: track.id) {
            startPrepared(ready, trackId: track.id)
            schedulePreloads(upcoming, keeping: track.id, store: store)
            return
        }

        isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            let prepared = await Self.prepareItem(for: track, store: store)
            guard !Task.isCancelled, self.activeTrackId == track.id else { return }
            if let prepared {
                self.startPrepared(prepared, trackId: track.id)
            } else {
                self.isLoading = false
            }
            self.schedulePreloads(upcoming, keeping: track.id, store: store)
        }
    }

    private func startPrepared(_ prepared: PreparedPreview, trackId: String) {
        let avPlayer = AVPlayer(playerItem: prepared.item)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        avPlayer.isMuted = isMuted
        player = avPlayer
        isLoading = false
        isPlaying = true
        if !prepared.isShortPreview && prepared.seekTargetSec > 0 {
            let target = CMTime(seconds: prepared.seekTargetSec, preferredTimescale: 600)
            Task { [weak self, weak avPlayer] in
                await avPlayer?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                guard let self, self.activeTrackId == trackId else { return }
                avPlayer?.play()
            }
        } else {
            avPlayer.play()
        }
    }

    private func schedulePreloads(_ upcoming: [TrackItem], keeping activeId: String, store: PlayerStore) {
        let keepIds = Set([activeId] + upcoming.prefix(2).map(\.id))
        for (id, task) in preloadTasks where !keepIds.contains(id) {
            task.cancel()
            preloadTasks.removeValue(forKey: id)
        }
        for id in Array(warmCache.keys) where !keepIds.contains(id) {
            warmCache.removeValue(forKey: id)
        }

        for nextTrack in upcoming.prefix(2) {
            let tid = nextTrack.id
            if warmCache[tid] != nil || preloadTasks[tid] != nil { continue }
            preloadTasks[tid] = Task(priority: .utility) { [weak self] in
                defer { self?.preloadTasks.removeValue(forKey: tid) }
                let prepared = await Self.prepareItem(for: nextTrack, store: store)
                guard !Task.isCancelled, let self, let prepared else { return }
                if self.warmCache.count >= 3 {
                    if let evict = self.warmCache.keys.first(where: { $0 != self.activeTrackId }) {
                        self.warmCache.removeValue(forKey: evict)
                    }
                }
                self.warmCache[tid] = prepared
            }
        }
    }

    private static func prepareItem(for track: TrackItem, store: PlayerStore) async -> PreparedPreview? {
        guard let stream = await store.resolveFastPreview(for: track), !Task.isCancelled else { return nil }
        let asset: AVURLAsset = stream.headers.isEmpty
            ? AVURLAsset(url: stream.url)
            : AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 5
        let seekSec: Double = (!stream.isShortPreview && stream.durationSec >= 70)
            ? min(32.0, Double(stream.durationSec) * 0.25)
            : 0
        return PreparedPreview(item: item, isShortPreview: stream.isShortPreview, seekTargetSec: seekSec)
    }

    func toggleMute() {
        isMuted.toggle()
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        for task in preloadTasks.values { task.cancel() }
        preloadTasks.removeAll()
        warmCache.removeAll()
        player?.pause()
        player = nil
        activeTrackId = nil
        isPlaying = false
        isLoading = false
    }
}

struct PlaylistTrackPreviewFeedView: View {
    @ObservedObject var store: PlayerStore
    let title: String
    let items: [PlaylistDraftItem]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var audio = ArtistPreviewAudioController()
    @State private var currentIndex = 0
    @State private var dragOffsetY: CGFloat = 0
    @State private var dragOffsetX: CGFloat = 0
    @State private var dragAxis: DragAxis? = nil
    @State private var isSettlingPage = false
    @State private var cardColors: [String: Color] = [:]
    @State private var wasMainPlaying = false
    @State private var videoPlayer: AVPlayer? = nil
    @State private var videoEmbedProgress: PodcastPlaybackProgress? = nil
    @State private var activeSaveTrack: TrackItem? = nil
    @State private var activeOptionsTrack: TrackItem? = nil
    @State private var localToast: String? = nil
    @State private var toastTask: Task<Void, Never>? = nil

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) { localToast = text }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { localToast = nil }
        }
    }

    private func clearToast() {
        toastTask?.cancel()
        toastTask = nil
        if localToast != nil { localToast = nil }
        if store.statusMessage != nil { store.statusMessage = nil }
    }

    private enum DragAxis {
        case vertical, horizontal
    }

    init(store: PlayerStore, title: String, tracks: [TrackItem]) {
        self.store = store
        self.title = title
        self.items = tracks.enumerated().map { PlaylistDraftItem(id: $0.offset, track: $0.element, episode: nil) }
    }

    init(store: PlayerStore, title: String, items: [PlaylistDraftItem]) {
        self.store = store
        self.title = title
        self.items = items
    }

    private static let fallbackColors: [Color] = [
        Color(hex: 0x8F5E32),
        Color(hex: 0x7D426E),
        Color(hex: 0x223E6D),
        Color(hex: 0x8E1420),
        Color(hex: 0x2E5C4D),
        Color(hex: 0x5A3D7A)
    ]

    private func itemKey(for index: Int) -> String {
        guard items.indices.contains(index) else { return "\(index)" }
        let item = items[index]
        if let t = item.track { return "t:\(t.id)" }
        if let e = item.episode { return "e:\(e.id)" }
        return "\(index)"
    }

    private func bgColor(for index: Int) -> Color {
        guard items.indices.contains(index) else { return Color(hex: 0x1A1A1A) }
        return cardColors[itemKey(for: index)] ?? Self.fallbackColors[index % Self.fallbackColors.count]
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets ?? UIEdgeInsets(top: 54, left: 0, bottom: 34, right: 0)
    }

    var body: some View {
        GeometryReader { geo in
            let pageH = max(geo.size.height, 1)
            let pageW = max(geo.size.width, 1)
            let safeTop = max(geo.safeAreaInsets.top, windowSafeArea.top)
            let safeBottom = max(geo.safeAreaInsets.bottom, windowSafeArea.bottom)
            ZStack {
                Color.black.ignoresSafeArea()

                if dragOffsetY > 0, items.indices.contains(currentIndex - 1) {
                    previewPage(for: items[currentIndex - 1], index: currentIndex - 1, isCurrent: false,
                                safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(y: -pageH + dragOffsetY)
                }

                if items.indices.contains(currentIndex) {
                    previewPage(for: items[currentIndex], index: currentIndex, isCurrent: true,
                                safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(x: dragOffsetX, y: dragOffsetY)
                }

                if dragOffsetY < 0, items.indices.contains(currentIndex + 1) {
                    previewPage(for: items[currentIndex + 1], index: currentIndex + 1, isCurrent: false,
                                safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(y: pageH + dragOffsetY)
                }
            }
            .frame(width: pageW, height: pageH)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onChanged { value in
                        guard !isSettlingPage else { return }
                        clearToast()
                        let tx = value.translation.width
                        let ty = value.translation.height
                        if dragAxis == nil {
                            dragAxis = abs(tx) > abs(ty) * 1.15 ? .horizontal : .vertical
                        }
                        if dragAxis == .horizontal {
                            dragOffsetX = tx * 0.85
                            dragOffsetY = 0
                        } else {
                            dragOffsetX = 0
                            let canPrev = currentIndex > 0
                            let canNext = currentIndex + 1 < items.count
                            if (ty > 0 && !canPrev) || (ty < 0 && !canNext) {
                                dragOffsetY = ty * 0.24
                            } else {
                                dragOffsetY = ty
                            }
                        }
                    }
                    .onEnded { value in
                        guard !isSettlingPage else { return }
                        let axis = dragAxis ?? (abs(value.translation.width) > abs(value.translation.height) ? .horizontal : .vertical)
                        dragAxis = nil
                        if axis == .horizontal {
                            let projectedX = value.predictedEndTranslation.width
                            if abs(value.translation.width) > 90 || abs(projectedX) > 220 {
                                isSettlingPage = true
                                let exitX: CGFloat = value.translation.width >= 0 ? pageW : -pageW
                                withAnimation(.easeOut(duration: 0.20)) { dragOffsetX = exitX }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.19) {
                                    audio.stop()
                                    dismiss()
                                }
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { dragOffsetX = 0 }
                            }
                            return
                        }
                        let threshold = min(pageH * 0.18, 120)
                        let predicted = value.predictedEndTranslation.height
                        if (value.translation.height < -threshold || predicted < -240), currentIndex + 1 < items.count {
                            isSettlingPage = true
                            withAnimation(.easeOut(duration: 0.22)) { dragOffsetY = -pageH }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                var tx = Transaction(); tx.disablesAnimations = true
                                withTransaction(tx) {
                                    currentIndex += 1
                                    dragOffsetY = 0
                                }
                                isSettlingPage = false
                                playCurrentItem()
                            }
                        } else if (value.translation.height > threshold || predicted > 240), currentIndex > 0 {
                            isSettlingPage = true
                            withAnimation(.easeOut(duration: 0.22)) { dragOffsetY = pageH }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                                var tx = Transaction(); tx.disablesAnimations = true
                                withTransaction(tx) {
                                    currentIndex -= 1
                                    dragOffsetY = 0
                                }
                                isSettlingPage = false
                                playCurrentItem()
                            }
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { dragOffsetY = 0 }
                        }
                    }
            )
            .overlay(alignment: .top) {
                HStack {
                    Button {
                        audio.stop()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        audio.toggleMute()
                    } label: {
                        Image(systemName: audio.isMuted ? "speaker.slash" : "speaker.wave.2")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.top, safeTop + 6)
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear {
            wasMainPlaying = store.isPlaying
            if store.isPlaying { store.togglePlayPause() }
            playCurrentItem()
            prefetchColors(around: 0)
        }
        .onDisappear {
            audio.stop()
            videoPlayer?.pause()
            videoPlayer = nil
            if wasMainPlaying && !store.isPlaying {
                store.togglePlayPause()
            }
        }
        .onChange(of: currentIndex) { idx in
            clearToast()
            prefetchColors(around: idx)
        }
        .task(id: currentIndex, priority: .utility) {
            // Lightweight URL-only prefetch for the next 2 video podcast episodes (zero AVPlayer/RAM overhead)
            let start = currentIndex + 1
            let end = min(items.count - 1, currentIndex + 2)
            guard start <= end else { return }
            for idx in start...end {
                guard !Task.isCancelled else { return }
                if let ep = items[idx].episode, ep.hasVideo {
                    _ = try? await store.spotifyPodcasts.shortVideoURL(for: ep)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let msg = localToast {
                Text(msg)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.76), in: Capsule())
                    .padding(.bottom, 120)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .sheet(item: $activeOptionsTrack) { TrackActionsSheet(store: store, track: $0) }
        .sheet(item: $activeSaveTrack) { track in
            PlaylistEditorSheet(
                store: store,
                library: store.library(on: track.libraryPlatform),
                track: track,
                onClose: { activeSaveTrack = nil }
            )
        }
    }

    @ViewBuilder
    private func previewPage(for item: PlaylistDraftItem, index: Int, isCurrent: Bool,
                             safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        if let track = item.track {
            musicStyleCard(
                artworkURL: track.artworkURL,
                fallbackURL: track.youtubeThumbnailURL,
                avatarURL: track.artworkURL,
                creatorTitle: track.artist,
                tags: ["#nhạc", "#danh sách phát"],
                itemTitle: track.title,
                itemSubtitle: track.artist,
                index: index,
                isCurrent: isCurrent,
                safeTop: safeTop,
                safeBottom: safeBottom,
                isSaved: store.library(on: track.libraryPlatform).playlists.contains(where: { $0.contains(track) }) || store.isLiked(track),
                onToggleSave: { activeSaveTrack = track },
                onMore: { activeOptionsTrack = track },
                onPlayFull: {
                    audio.stop()
                    wasMainPlaying = false
                    let allTracks = items.compactMap(\.track)
                    let startIdx = allTracks.firstIndex(where: { $0.libraryKey == track.libraryKey }) ?? 0
                    store.playQueue(allTracks, startIndex: startIdx)
                    dismiss()
                },
                onShare: {
                    let link = track.isSpotify ? "https://open.spotify.com/track/\(track.spotifyTrackId)" : "https://music.youtube.com/watch?v=\(track.id)"
                    showToast("Đã sao chép liên kết bài hát")
                    DispatchQueue.global(qos: .userInitiated).async {
                        UIPasteboard.general.string = link
                    }
                }
            )
        } else if let episode = item.episode, episode.hasVideo {
            // Video podcast: directly embed Spotify Podcast Short video in a clean 16:9 stage (never zoomed full-height while loading)
            ZStack {
                Color.black
                if isCurrent {
                    PodcastShortVideo(
                        podcasts: store.spotifyPodcasts,
                        episode: episode,
                        muted: Binding(get: { audio.isMuted }, set: { if $0 != audio.isMuted { audio.toggleMute() } }),
                        activePlayer: $videoPlayer,
                        embedProgress: $videoEmbedProgress,
                        playingAllowed: true,
                        showsCaptions: false,
                        allowTapToPause: false,
                        onEnd: { _ in }
                    )
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .id(episode.id)
                } else {
                    AsyncArtworkView(urlString: episode.videoArtwork ?? episode.artwork, cornerRadius: 0, fallbackIcon: "video")
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipped()
                }

                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.55), location: 0),
                        .init(color: .clear, location: 0.22),
                        .init(color: .clear, location: 0.62),
                        .init(color: .black.opacity(0.88), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 12) {
                    Spacer()
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: episode.show?.artwork ?? episode.artwork, cornerRadius: 18, fallbackIcon: "mic")
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.show?.title ?? "Podcast")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("Podcast hình ảnh")
                                .font(.caption)
                                .foregroundStyle(Color.white.opacity(0.75))
                        }
                        Spacer()
                    }
                    Button {
                        audio.stop()
                        videoPlayer?.pause()
                        wasMainPlaying = false
                        store.playPodcast(episode)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            AsyncArtworkView(urlString: episode.artwork ?? episode.show?.artwork, cornerRadius: 6, fallbackIcon: "video")
                                .frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(episode.title)
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(episode.show?.title ?? "Podcast")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(AppColors.spotifyGreen)
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, max(safeBottom, 20) + 12)
            }
        } else if let episode = item.episode {
            // Audio podcast: styled identically to a music track preview card
            musicStyleCard(
                artworkURL: episode.artwork ?? episode.show?.artwork,
                fallbackURL: episode.show?.artwork,
                avatarURL: episode.show?.artwork ?? episode.artwork,
                creatorTitle: episode.show?.title ?? "Podcast",
                tags: ["#podcast", "#âm thanh"],
                itemTitle: episode.title,
                itemSubtitle: episode.show?.title ?? "Podcast",
                index: index,
                isCurrent: isCurrent,
                safeTop: safeTop,
                safeBottom: safeBottom,
                isSaved: false,
                onToggleSave: {
                    audio.stop()
                    wasMainPlaying = false
                    store.playPodcast(episode)
                    dismiss()
                },
                onMore: nil,
                onPlayFull: {
                    audio.stop()
                    wasMainPlaying = false
                    store.playPodcast(episode)
                    dismiss()
                },
                onShare: {
                    let link = episode.url.absoluteString
                    showToast("Đã sao chép liên kết tập podcast")
                    DispatchQueue.global(qos: .userInitiated).async {
                        UIPasteboard.general.string = link
                    }
                }
            )
        }
    }

    private func musicStyleCard(
        artworkURL: String?,
        fallbackURL: String?,
        avatarURL: String?,
        creatorTitle: String,
        tags: [String],
        itemTitle: String,
        itemSubtitle: String,
        index: Int,
        isCurrent: Bool,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        isSaved: Bool,
        onToggleSave: @escaping () -> Void,
        onMore: (() -> Void)?,
        onPlayFull: @escaping () -> Void,
        onShare: @escaping () -> Void
    ) -> some View {
        let baseBg = bgColor(for: index)
        return ZStack {
            LinearGradient(
                stops: [
                    .init(color: baseBg.opacity(0.95), location: 0.0),
                    .init(color: baseBg.opacity(0.82), location: 0.55),
                    .init(color: Color.black.opacity(0.88), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(spacing: 0) {
                Spacer(minLength: max(safeTop, 44) + 32)

                let waveActive = isCurrent && dragOffsetY == 0 && dragOffsetX == 0 && audio.isPlaying && !audio.isMuted
                HStack(spacing: 14) {
                    PreviewWaveformView(active: waveActive, mirrored: false)
                    AsyncArtworkView(urlString: artworkURL, cornerRadius: 12, fallbackURLString: fallbackURL)
                        .frame(width: 230, height: 230)
                        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                    PreviewWaveformView(active: waveActive, mirrored: true)
                }

                Spacer(minLength: 24)

                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        AsyncArtworkView(urlString: avatarURL, cornerRadius: 18)
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())
                        Text(creatorTitle)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Button(action: onShare) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 10) {
                        ForEach(tags, id: \.self) { tag in
                            Text(tag)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.85))
                        }
                        Spacer()
                        if let onMore {
                            Button(action: onMore) {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button(action: onPlayFull) {
                        HStack(spacing: 12) {
                            AsyncArtworkView(urlString: artworkURL, cornerRadius: 6, fallbackURLString: fallbackURL)
                                .frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(itemTitle)
                                    .font(.system(size: 15.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(itemSubtitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(action: onToggleSave) {
                                Image(systemName: isSaved ? "checkmark.circle.fill" : "plus.circle")
                                    .font(.system(size: 23))
                                    .foregroundStyle(isSaved ? AppColors.providerAccent(store.platform) : Color.white.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, max(safeBottom, 20) + 12)
            }
        }
    }

    private func playCurrentItem() {
        guard items.indices.contains(currentIndex) else { return }
        let item = items[currentIndex]
        if let track = item.track {
            videoPlayer?.pause()
            videoPlayer = nil
            let upcoming = (currentIndex + 1 ..< min(items.count, currentIndex + 4)).compactMap { items[$0].track }
            audio.playPreview(for: track, store: store, upcoming: upcoming)
        } else if let episode = item.episode {
            if episode.hasVideo {
                audio.stop()
            } else {
                videoPlayer?.pause()
                videoPlayer = nil
                audio.playPodcastPreview(for: episode, podcasts: store.spotifyPodcasts)
            }
        }
    }

    private func prefetchColors(around index: Int) {
        let range = max(0, index - 1)...min(items.count - 1, index + 2)
        for idx in range where items.indices.contains(idx) {
            let key = itemKey(for: idx)
            guard cardColors[key] == nil else { continue }
            let item = items[idx]
            let primary = item.track?.artworkURL ?? item.episode?.artwork ?? item.episode?.show?.artwork
            let fallback = item.track?.youtubeThumbnailURL ?? item.episode?.show?.artwork
            let urls = ArtworkURL.candidates(primary: primary, fallback: fallback)
            guard !urls.isEmpty else { continue }
            Task {
                guard let image = await ArtworkLoader.shared.image(from: urls, maximumPixels: 96) else { return }
                let extracted = await Task.detached(priority: .utility) {
                    ArtworkPalette.extract(from: image)?.primary
                }.value
                if let color = extracted {
                    await MainActor.run { cardColors[key] = color }
                }
            }
        }
    }
}

private struct ArtistTrackPreviewFeedView: View {
    @ObservedObject var store: PlayerStore
    let detail: CollectionDetail
    let profile: ArtistProfileDetail
    @Binding var isFollowed: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var audio = ArtistPreviewAudioController()
    @State private var currentIndex = 0
    @State private var dragOffsetY: CGFloat = 0
    @State private var dragOffsetX: CGFloat = 0
    @State private var dragAxis: PreviewDragAxis? = nil
    @State private var isSettlingPage = false
    @State private var cardColors: [String: Color] = [:]
    @State private var wasMainPlaying = false
    @State private var togglingFollow = false
    @State private var activeOptionsTrack: TrackItem? = nil
    @State private var activeSaveTrack: TrackItem? = nil
    @State private var localToast: String? = nil
    @State private var toastTask: Task<Void, Never>? = nil

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) { localToast = text }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { localToast = nil }
        }
    }

    private func clearToast() {
        toastTask?.cancel()
        toastTask = nil
        if localToast != nil { localToast = nil }
        if store.statusMessage != nil { store.statusMessage = nil }
    }

    private enum PreviewDragAxis {
        case vertical, horizontal
    }

    private var tracks: [TrackItem] { detail.tracks }

    private static let fallbackColors: [Color] = [
        Color(hex: 0x8F5E32),
        Color(hex: 0x7D426E),
        Color(hex: 0x223E6D),
        Color(hex: 0x8E1420),
        Color(hex: 0x2E5C4D),
        Color(hex: 0x5A3D7A)
    ]

    private func bgColor(for index: Int) -> Color {
        guard tracks.indices.contains(index) else { return Color(hex: 0x1A1A1A) }
        let track = tracks[index]
        return cardColors[track.id] ?? Self.fallbackColors[index % Self.fallbackColors.count]
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets ?? UIEdgeInsets(top: 54, left: 0, bottom: 34, right: 0)
    }

    var body: some View {
        GeometryReader { geo in
            let pageH = max(geo.size.height, 1)
            let pageW = max(geo.size.width, 1)
            let safeTop = max(geo.safeAreaInsets.top, windowSafeArea.top)
            let safeBottom = max(geo.safeAreaInsets.bottom, windowSafeArea.bottom)
            ZStack {
                Color.black.ignoresSafeArea()

                // Previous card (visible only while dragging down)
                if dragOffsetY > 0, tracks.indices.contains(currentIndex - 1) {
                    fullBleedCard(for: tracks[currentIndex - 1], index: currentIndex - 1, isCurrent: false, safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(y: -pageH + dragOffsetY)
                }

                // Current card
                if tracks.indices.contains(currentIndex) {
                    fullBleedCard(for: tracks[currentIndex], index: currentIndex, isCurrent: true, safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(x: dragOffsetX, y: dragOffsetY)
                }

                // Next card (visible only while dragging up)
                if dragOffsetY < 0, tracks.indices.contains(currentIndex + 1) {
                    fullBleedCard(for: tracks[currentIndex + 1], index: currentIndex + 1, isCurrent: false, safeTop: safeTop, safeBottom: safeBottom)
                        .frame(width: pageW, height: pageH)
                        .offset(y: pageH + dragOffsetY)
                }
            }
            .frame(width: pageW, height: pageH)
            .contentShape(Rectangle())
            .clipped()
            .simultaneousGesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onChanged { value in
                        guard !isSettlingPage else { return }
                        clearToast()
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if dragAxis == nil {
                            if abs(dx) > abs(dy) * 1.15 && abs(dx) > 10 {
                                dragAxis = .horizontal
                            } else if abs(dy) > 10 {
                                dragAxis = .vertical
                            }
                        }
                        switch dragAxis {
                        case .horizontal:
                            dragOffsetX = dx
                        case .vertical:
                            if (currentIndex == 0 && dy > 0) || (currentIndex == tracks.count - 1 && dy < 0) {
                                dragOffsetY = dy * 0.25
                            } else {
                                dragOffsetY = dy
                            }
                        case nil:
                            break
                        }
                    }
                    .onEnded { value in
                        guard !isSettlingPage else { return }
                        let axis = dragAxis
                        dragAxis = nil
                        let dx = value.translation.width
                        let dy = value.translation.height
                        let vx = value.predictedEndTranslation.width - dx
                        let vy = value.predictedEndTranslation.height - dy

                        if axis == .horizontal {
                            let shouldDismiss = (dx < -80 || vx < -220) || (dx > 80 || vx > 220)
                            if shouldDismiss {
                                isSettlingPage = true
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                withAnimation(.easeOut(duration: 0.22)) {
                                    dragOffsetX = dx < 0 ? -pageW : pageW
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    audio.stop()
                                    dismiss()
                                }
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    dragOffsetX = 0
                                }
                            }
                            return
                        }

                        let shouldNext = (dy < -75 || vy < -200) && currentIndex + 1 < tracks.count
                        let shouldPrev = (dy > 75 || vy > 200) && currentIndex > 0
                        if shouldNext || shouldPrev {
                            isSettlingPage = true
                            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                            let targetY = shouldNext ? -pageH : pageH
                            withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .easeOut(duration: 0.24)) {
                                dragOffsetY = targetY
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) {
                                    currentIndex += shouldNext ? 1 : -1
                                    dragOffsetY = 0
                                    isSettlingPage = false
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                                dragOffsetY = 0
                            }
                        }
                    }
            )
        }
        .ignoresSafeArea()
        .onAppear {
            wasMainPlaying = store.pauseMainPlaybackForPreview()
            startCurrentPreview()
        }
        .onChange(of: currentIndex) { _ in
            startCurrentPreview()
        }
        .onDisappear {
            clearToast()
            audio.stop()
            if wasMainPlaying && !store.isPlaying {
                store.togglePlayPause()
            }
        }
        .onChange(of: currentIndex) { _ in
            clearToast()
        }
        .overlay(alignment: .bottom) {
            if let msg = localToast {
                Text(msg)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.76), in: Capsule())
                    .padding(.bottom, 120)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .sheet(item: $activeOptionsTrack) { TrackActionsSheet(store: store, track: $0) }
        .sheet(item: $activeSaveTrack) { track in
            PlaylistEditorSheet(
                store: store,
                library: store.library(on: track.libraryPlatform),
                track: track,
                onClose: { activeSaveTrack = nil }
            )
        }
    }

    private func startCurrentPreview() {
        guard tracks.indices.contains(currentIndex) else { return }
        let track = tracks[currentIndex]
        var upcoming: [TrackItem] = []
        if tracks.indices.contains(currentIndex + 1) { upcoming.append(tracks[currentIndex + 1]) }
        if tracks.indices.contains(currentIndex + 2) { upcoming.append(tracks[currentIndex + 2]) }
        audio.playPreview(for: track, store: store, upcoming: upcoming)
        loadDominantColor(for: track)
        for nextTrack in upcoming {
            loadDominantColor(for: nextTrack)
        }
        if tracks.indices.contains(currentIndex - 1) {
            loadDominantColor(for: tracks[currentIndex - 1])
        }
    }

    private func loadDominantColor(for track: TrackItem) {
        guard cardColors[track.id] == nil,
              let urlStr = track.artworkURL, let url = URL(string: urlStr) else { return }
        Task.detached(priority: .utility) {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data),
                  let palette = ArtworkPalette.extract(from: image) else { return }
            await MainActor.run {
                cardColors[track.id] = palette.primary
            }
        }
    }

    @ViewBuilder
    private func fullBleedCard(for track: TrackItem, index: Int, isCurrent: Bool, safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        let artists = track.artist
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let extraCount = max(0, artists.count - 1)
        let tags = Self.hashtags(for: track, artistName: detail.title)
        let waveActive = isCurrent && dragOffsetY == 0 && dragOffsetX == 0 && audio.isPlaying && !audio.isMuted

        ZStack {
            bgColor(for: index)
                .animation(.easeInOut(duration: 0.3), value: cardColors[track.id])

            VStack(spacing: 0) {
                // Top bar
                HStack {
                    Button {
                        audio.stop()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(detail.title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer()

                    Button {
                        audio.toggleMute()
                    } label: {
                        Image(systemName: audio.isMuted ? "speaker.slash" : "speaker.wave.2")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(audio.isMuted ? "Bật âm thanh preview" : "Tắt âm thanh preview")
                }
                .padding(.horizontal, 12)
                .padding(.top, max(safeTop, 12) + 4)

                Spacer()

                // Center Artwork + Dual Animated Waveforms
                HStack(spacing: 14) {
                    PreviewWaveformView(active: waveActive, mirrored: true)
                    AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 8, fallbackURLString: track.youtubeThumbnailURL)
                        .frame(width: 236, height: 236)
                        .shadow(color: .black.opacity(0.32), radius: 18, y: 10)
                        .scaleEffect(waveActive || reduceMotion ? 1.0 : 0.94)
                        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.8), value: waveActive)
                    PreviewWaveformView(active: waveActive, mirrored: false)
                }
                .padding(.horizontal, 6)

                Spacer()

                // Bottom Overlay
                VStack(alignment: .leading, spacing: 12) {
                    // Artist + Follow + Share
                    HStack(spacing: 10) {
                        HStack(spacing: -6) {
                            AsyncArtworkView(urlString: profile.avatarImage ?? detail.thumb, cornerRadius: 18, fallbackIcon: "person.fill")
                                .frame(width: 36, height: 36)
                                .clipShape(Circle())
                            if extraCount > 0 {
                                Text("+\(extraCount)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(Color.black.opacity(0.45), in: Circle())
                            }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.artist.isEmpty ? detail.title : track.artist)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if extraCount == 0, let followers = profile.followers, followers > 0 {
                                Text("\(ArtistDetailView.formatCompactVietnamese(followers)) người theo dõi")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }

                        if detail.platform == .SPOTIFY {
                            Button {
                                guard !togglingFollow else { return }
                                togglingFollow = true
                                let current = isFollowed
                                isFollowed = !current
                                let targetFollow = !current
                                showToast(targetFollow ? "Đã theo dõi \(detail.title)" : "Đã bỏ theo dõi \(detail.title)")
                                Task {
                                    let ok = await store.toggleFollowArtist(detail.id, currentlyFollowed: current)
                                    if !ok { isFollowed = current }
                                    togglingFollow = false
                                }
                            } label: {
                                Text(isFollowed ? "Đang theo dõi" : "Theo dõi")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 28)
                                    .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 4)

                        if let url = detail.artistShareURL {
                            Button {
                                showToast("Đã sao chép liên kết nghệ sĩ")
                                let link = url.absoluteString
                                DispatchQueue.global(qos: .userInitiated).async {
                                    UIPasteboard.general.string = link
                                }
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Hashtags + More button
                    HStack {
                        HStack(spacing: 12) {
                            ForEach(tags, id: \.self) { tag in
                                Text(tag)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                        }
                        Spacer()
                        Button {
                            activeOptionsTrack = track
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    // Interactive Track Card
                    HStack(spacing: 12) {
                        Button {
                            wasMainPlaying = false
                            audio.stop()
                            dismiss()
                            store.playQueue(tracks, startIndex: index)
                        } label: {
                            HStack(spacing: 12) {
                                AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 6, fallbackURLString: track.youtubeThumbnailURL)
                                    .frame(width: 48, height: 48)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.title)
                                        .font(.system(size: 15.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    HStack(spacing: 5) {
                                        if track.explicit {
                                            Text("E")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(.black)
                                                .frame(width: 14, height: 14)
                                                .background(Color.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 2.5))
                                        }
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.82))
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        let saved = store.library(on: track.libraryPlatform).playlists.contains(where: { $0.contains(track) }) || store.isLiked(track)
                        Button {
                            activeSaveTrack = track
                        } label: {
                            Image(systemName: saved ? "checkmark.circle.fill" : "plus.circle")
                                .font(.system(size: 23, weight: .regular))
                                .foregroundStyle(saved ? AppColors.providerAccent(track.libraryPlatform) : .white)
                                .frame(width: 40, height: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Lưu vào danh sách phát")
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, max(safeBottom, 16) + 12)
            }
        }
        .contentShape(Rectangle())
    }

    private static func hashtags(for track: TrackItem, artistName: String) -> [String] {
        let joined = "\(track.title) \(track.artist) \(artistName)".lowercased()
        if joined.contains("remix") || joined.contains("vmix") || joined.contains("vinahouse") {
            return ["#remix", "#v-pop", "#sôi động"]
        }
        if joined.contains("rap") || joined.contains("mck") || joined.contains("wxrdie") || joined.contains("obito") || joined.contains("low g") {
            return ["#hip hop việt nam", "#trap", "#rap"]
        }
        return ["#v-pop", "#thư giãn", "#nhạc phổ biến"]
    }
}

private struct PreviewWaveformView: View {
    let active: Bool
    let mirrored: Bool

    private let barCount = 7

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05, paused: !active)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<barCount, id: \.self) { idx in
                    // Continuous traveling wave from left side -> behind artwork -> right side
                    let globalIdx = mirrored ? idx : (barCount + 4 + idx)
                    let edgeFade: Double = {
                        let distFromOuter = mirrored ? idx : (barCount - 1 - idx)
                        if distFromOuter == 0 { return 0.25 }
                        if distFromOuter == 1 { return 0.52 }
                        return 0.82
                    }()
                    let pulse = active
                        ? pow(0.5 + 0.5 * sin(t * 3.4 - Double(globalIdx) * 0.55), 1.6)
                        : 0.0
                    let h = active ? (6.0 + 38.0 * pulse * (0.45 + 0.55 * edgeFade)) : 5.0
                    Capsule()
                        .fill(Color.white.opacity((active ? 0.55 : 0.25) * edgeFade))
                        .frame(width: 3.5, height: h)
                }
            }
            .frame(height: 46)
        }
    }
}


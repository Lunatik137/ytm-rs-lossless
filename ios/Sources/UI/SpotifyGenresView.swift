import SwiftUI

/// Spotify-only Genres & Categories browser matching Spotify's 2-column tilted-artwork card layout
/// and multi-shelf category detail pages (e.g. Thể loại, Tâm trạng và hoạt động, Podcasts, Nhạc Việt).
struct SpotifyGenresScreen: View {
    @ObservedObject var store: PlayerStore
    @State private var navStack: [SpotifyBrowseCategory] = []

    var body: some View {
        ZStack {
            if let active = navStack.last {
                SpotifyBrowsePageView(
                    store: store,
                    category: active,
                    onBack: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            _ = navStack.popLast()
                        }
                    },
                    onOpenCategory: { next in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            navStack.append(next)
                        }
                    }
                )
                .id(active.uri)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                rootGrid
            }
        }
        .task {
            await store.loadSpotifyBrowseAll(force: false)
        }
    }

    private var rootGrid: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if store.loadingSpotifyBrowse && store.spotifyBrowseSections.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView().tint(AppColors.spotifyGreen)
                        Text("Đang tải thể loại từ Spotify…")
                            .font(.subheadline)
                            .foregroundStyle(AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else if store.spotifyBrowseSections.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 36))
                            .foregroundStyle(AppColors.textSecondary)
                        Text("Chưa tải được danh sách thể loại")
                            .font(.subheadline)
                            .foregroundStyle(AppColors.textSecondary)
                        Button("Thử lại") {
                            Task { await store.loadSpotifyBrowseAll(force: true) }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(AppColors.spotifyGreen, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else {
                    ForEach(store.spotifyBrowseSections) { section in
                        if store.spotifyBrowseSections.count > 1 && !section.title.isEmpty {
                            Text(section.title)
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.top, 4)
                        }
                        SpotifyGenreGrid(categories: section.categories) { cat in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                navStack.append(cat)
                            }
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .refreshable {
            await store.loadSpotifyBrowseAll(force: true)
        }
    }
}

private struct SpotifyGenreGrid: View {
    let categories: [SpotifyBrowseCategory]
    let onSelect: (SpotifyBrowseCategory) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(categories) { category in
                SpotifyGenreCard(category: category) {
                    onSelect(category)
                }
            }
        }
        .padding(.horizontal, 16)
    }
}

/// Exact Spotify-style category tile: rich brand color fill, bold top-left title,
/// and 25-degree tilted rounded cover artwork anchored to bottom-right.
private struct SpotifyGenreCard: View {
    let category: SpotifyBrowseCategory
    let onTap: () -> Void

    var body: some View {
        let baseColor = Self.color(fromHex: category.colorHex)
        Button(action: onTap) {
            ZStack(alignment: .topLeading) {
                LinearGradient(
                    colors: [baseColor, baseColor.opacity(0.84)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Bottom-right tilted Spotify artwork
                if !category.artworkURL.isEmpty {
                    VStack {
                        Spacer(minLength: 0)
                        HStack {
                            Spacer(minLength: 0)
                            AsyncArtworkView(urlString: category.artworkURL, cornerRadius: 6)
                                .frame(width: 68, height: 68)
                                .shadow(color: .black.opacity(0.35), radius: 6, x: -2, y: 4)
                                .rotationEffect(.degrees(25))
                                .offset(x: 12, y: 10)
                        }
                    }
                }

                // Top-left bold title
                Text(category.title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 112, alignment: .topLeading)
                    .padding(.top, 12)
                    .padding(.leading, 12)
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 98)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    static func color(fromHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        guard cleaned.count == 6, Scanner(string: cleaned).scanHexInt64(&value) else {
            return Color(red: 0.28, green: 0.49, blue: 0.58)
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

private struct SpotifyBrowsePageView: View {
    @ObservedObject var store: PlayerStore
    let category: SpotifyBrowseCategory
    let onBack: () -> Void
    let onOpenCategory: (SpotifyBrowseCategory) -> Void

    @State private var page: SpotifyBrowsePage?
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            // Floating circular Liquid Glass back button + centered title matching Spotify
            ZStack {
                Text(page?.title.isEmpty == false ? page!.title : category.title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 60)

                HStack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .playerGlass(cornerRadius: 20, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quay lại")
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if loading {
                        VStack(spacing: 12) {
                            ProgressView().tint(AppColors.spotifyGreen)
                            Text("Đang tải \(category.title)…")
                                .font(.subheadline)
                                .foregroundStyle(AppColors.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 96)
                    } else if let page, !page.subcategories.isEmpty || !page.shelves.isEmpty {
                        if !page.shelves.isEmpty {
                            Text(page.title.isEmpty ? category.title : page.title)
                                .font(.system(size: 32, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                        }

                        if !page.subcategories.isEmpty {
                            SpotifyGenreGrid(categories: page.subcategories, onSelect: onOpenCategory)
                        }

                        ForEach(page.shelves) { shelf in
                            if !shelf.cards.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(shelf.title)
                                        .font(.title3.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 16)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(alignment: .top, spacing: 14) {
                                            ForEach(shelf.cards) { card in
                                                SpotifyBrowseShelfCard(card: card) {
                                                    if card.kind == "podcast" {
                                                        store.selectSpotifyFilter("Podcast")
                                                    } else {
                                                        store.openCard(card)
                                                    }
                                                }
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                    }
                                }
                            }
                        }
                    } else {
                        VStack(spacing: 12) {
                            Text(failed ? "Không tải được trang \(category.title)" : "Chưa có nội dung cho \(category.title)")
                                .font(.subheadline)
                                .foregroundStyle(AppColors.textSecondary)
                            Button("Thử lại") {
                                Task { await loadPage() }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(AppColors.spotifyGreen, in: Capsule())
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 96)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
        }
        .task {
            await loadPage()
        }
    }

    private func loadPage() async {
        loading = true
        failed = false
        defer { loading = false }
        do {
            page = try await store.fetchSpotifyBrowsePage(uri: category.uri, fallbackTitle: category.title)
        } catch {
            failed = true
        }
    }
}

private struct SpotifyBrowseShelfCard: View {
    let card: CardItem
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 7) {
                AsyncArtworkView(urlString: card.thumb, cornerRadius: card.round ? 76 : 6)
                    .frame(width: 152, height: 152)
                    .clipShape(RoundedRectangle(cornerRadius: card.round ? 76 : 6, style: .continuous))
                Text(card.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !card.subtitle.isEmpty {
                    Text(card.subtitle)
                        .font(.caption)
                        .foregroundStyle(AppColors.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(width: 152, alignment: .topLeading)
        }
        .buttonStyle(.plain)
    }
}


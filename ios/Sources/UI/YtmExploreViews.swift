import SwiftUI

// MARK: - YouTube Music Explore Data Models

struct YtmChartArtist: Identifiable, Hashable {
    enum Trend: Hashable {
        case up, down, neutral
    }
    let rank: Int
    let card: CardItem
    let trend: Trend
    var id: String { "\(rank):\(card.id):\(card.title)" }
}

struct YtmChartCountry: Identifiable, Hashable {
    let code: String
    let name: String
    let isPinned: Bool
    var id: String { code }
}

struct YtmChartsData: Hashable {
    let countryCode: String
    let countries: [YtmChartCountry]
    let chartPlaylists: [CardItem]
    let topArtists: [YtmChartArtist]
    let topTracks: [TrackItem]
}

struct YtmNewReleasesData: Hashable {
    let albums: [CardItem]
    let videos: [TrackItem]
}

// MARK: - Bảng xếp hạng (YouTube Music Charts UI)

struct YtmChartsView: View {
    let store: PlayerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var countries: [YtmChartCountry] = [
        YtmChartCountry(code: "VN", name: "Việt Nam", isPinned: true),
        YtmChartCountry(code: "ZZ", name: "Toàn cầu", isPinned: true),
    ]
    @State private var selectedCountry = "VN"
    @State private var showingCountryPicker = false
    @State private var cache: [String: YtmChartsData] = [:]
    @State private var data: YtmChartsData?
    @State private var loading = true
    @State private var switchingCountry = false
    @State private var errorMessage: String?
    @State private var menuArtist: YtmChartArtist?

    private var selectedCountryName: String {
        countries.first(where: { $0.code == selectedCountry })?.name
            ?? (selectedCountry == "ZZ" ? "Toàn cầu" : "Việt Nam")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quay lại")

                Text("Bảng xếp hạng")
                    .font(.headline.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Bảng xếp hạng")
                            .font(.largeTitle.bold())
                            .foregroundColor(.white)

                        HStack(spacing: 12) {
                            Button {
                                showingCountryPicker = true
                            } label: {
                                HStack(spacing: 10) {
                                    Text(selectedCountryName)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.white)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 12.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                                .padding(.horizontal, 16)
                                .frame(height: 38)
                                .background(
                                    Capsule()
                                        .fill(Color.white.opacity(0.08))
                                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                                )
                            }
                            .buttonStyle(.plain)

                            if switchingCountry {
                                ProgressView()
                                    .tint(.white)
                                    .scaleEffect(0.82)
                                    .transition(.opacity)
                            }
                        }
                    }
                    .padding(.horizontal, 16)

                    if loading && data == nil {
                        VStack(spacing: 12) {
                            ProgressView().tint(.white)
                            Text("Đang tải bảng xếp hạng…")
                                .font(.subheadline)
                                .foregroundColor(AppColors.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 56)
                    } else if let errorMessage, data == nil {
                        ErrorBannerView(message: errorMessage) {
                            Task { await loadCharts() }
                        }
                        .padding(.horizontal, 16)
                    } else if let charts = data {
                        // Section 1: Bảng xếp hạng video / playlist
                        if !charts.chartPlaylists.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Bảng xếp hạng video")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 16)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) {
                                        ForEach(charts.chartPlaylists, id: \.uniqueKey) { card in
                                            Button {
                                                dismiss()
                                                store.openCard(card)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 8) {
                                                    AsyncArtworkView(urlString: card.thumb, cornerRadius: 8)
                                                        .frame(width: 168, height: 168)
                                                    Text(card.title)
                                                        .font(.system(size: 14, weight: .semibold))
                                                        .foregroundColor(.white)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                    Text(card.subtitle.isEmpty ? "Bảng xếp hạng · YouTube Music" : card.subtitle)
                                                        .font(.system(size: 12.5))
                                                        .foregroundColor(AppColors.textSecondary)
                                                        .lineLimit(1)
                                                }
                                                .frame(width: 168, alignment: .leading)
                                            }
                                            .buttonStyle(TactileCardButtonStyle())
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }

                        // Section 2: Nghệ sĩ hàng đầu (4-row horizontal column grid matching YTM)
                        if !charts.topArtists.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Nghệ sĩ hàng đầu")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 16)

                                let colWidth = max(280, UIScreen.main.bounds.width * 0.84)
                                let rows = Array(repeating: GridItem(.fixed(66), spacing: 12), count: min(4, charts.topArtists.count))
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHGrid(rows: rows, alignment: .top, spacing: 16) {
                                        ForEach(charts.topArtists) { artist in
                                            chartArtistRow(artist)
                                                .frame(width: colWidth)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }

                        // Section 3: Bài hát / Video thịnh hành (if available)
                        if !charts.topTracks.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Thịnh hành")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 16)

                                let colWidth = max(280, UIScreen.main.bounds.width * 0.84)
                                let rows = Array(repeating: GridItem(.fixed(64), spacing: 10), count: min(4, charts.topTracks.count))
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHGrid(rows: rows, alignment: .top, spacing: 16) {
                                        ForEach(Array(charts.topTracks.enumerated()), id: \.element.id) { idx, track in
                                            Button {
                                                dismiss()
                                                store.playQueue(charts.topTracks, startIndex: idx)
                                            } label: {
                                                HStack(spacing: 12) {
                                                    Text("\(idx + 1)")
                                                        .font(.system(size: 16, weight: .bold))
                                                        .foregroundColor(.white.opacity(0.8))
                                                        .frame(width: 24)
                                                    AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 6, fallbackURLString: track.youtubeThumbnailURL)
                                                        .frame(width: 52, height: 52)
                                                    VStack(alignment: .leading, spacing: 3) {
                                                        Text(track.title)
                                                            .font(.system(size: 15, weight: .semibold))
                                                            .foregroundColor(.white)
                                                            .lineLimit(1)
                                                        Text(track.artist)
                                                            .font(.system(size: 13))
                                                            .foregroundColor(AppColors.textSecondary)
                                                            .lineLimit(1)
                                                    }
                                                    Spacer(minLength: 4)
                                                }
                                                .frame(width: colWidth, alignment: .leading)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(TactileCardButtonStyle())
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .refreshable { await loadCharts() }
        }
        .background(Color(hex: 0x070709).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task(id: selectedCountry) {
            await loadCharts()
        }
        .sheet(isPresented: $showingCountryPicker) {
            countryPickerSheet
        }
        .confirmationDialog(
            menuArtist?.card.title ?? "",
            isPresented: Binding(get: { menuArtist != nil }, set: { if !$0 { menuArtist = nil } }),
            titleVisibility: .visible
        ) {
            if let artist = menuArtist {
                Button("Xem trang nghệ sĩ") {
                    dismiss()
                    store.openCard(artist.card)
                }
                Button("Tìm bài hát của \(artist.card.title)") {
                    dismiss()
                    store.submitSearch(artist.card.title)
                }
            }
            Button("Hủy", role: .cancel) {}
        }
    }

    private func chartArtistRow(_ artist: YtmChartArtist) -> some View {
        HStack(spacing: 12) {
            VStack(spacing: 4) {
                Text("\(artist.rank)")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
                switch artist.trend {
                case .up:
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(AppColors.spotifyGreen)
                case .down:
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(AppColors.ytmAccent)
                case .neutral:
                    Circle()
                        .fill(Color.white.opacity(0.45))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: 26)

            AsyncArtworkView(urlString: artist.card.thumb, cornerRadius: 27, fallbackIcon: "person.fill")
                .frame(width: 54, height: 54)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(artist.card.title)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(2)
                if !artist.card.subtitle.isEmpty {
                    Text(artist.card.subtitle)
                        .font(.system(size: 13))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button { menuArtist = artist } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            dismiss()
            store.openCard(artist.card)
        }
    }

    private var countryPickerSheet: some View {
        let pinned = countries.filter(\.isPinned)
        let others = countries.filter { !$0.isPinned }
        return VStack(spacing: 0) {
            HStack {
                Text("Chọn quốc gia")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button { showingCountryPicker = false } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đóng")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()
                .background(Color.white.opacity(0.12))

            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(pinned) { c in
                        countryPickerRow(c)
                    }
                    if !pinned.isEmpty && !others.isEmpty {
                        Divider()
                            .background(Color.white.opacity(0.12))
                            .padding(.vertical, 6)
                            .padding(.horizontal, 16)
                    }
                    ForEach(others) { c in
                        countryPickerRow(c)
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .background(Color(hex: 0x1A1A1D).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .presentationDetents([.large, .fraction(0.82)])
        .presentationDragIndicator(.hidden)
    }

    private func countryPickerRow(_ c: YtmChartCountry) -> some View {
        let isSelected = c.code == selectedCountry
        return Button {
            showingCountryPicker = false
            if selectedCountry != c.code {
                selectedCountry = c.code
            }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 24)
                Text(c.name)
                    .font(.system(size: 16.5, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(.white)
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func loadCharts() async {
        let target = selectedCountry
        if let cached = cache[target] {
            errorMessage = nil
            loading = false
            switchingCountry = false
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                data = cached
            }
            return
        }
        if data == nil {
            loading = true
        } else {
            switchingCountry = true
        }
        errorMessage = nil
        do {
            let fetched = try await store.fetchYtmCharts(countryCode: target)
            guard !Task.isCancelled, selectedCountry == target else { return }
            cache[target] = fetched
            if !fetched.countries.isEmpty && countries.count <= 2 {
                countries = fetched.countries
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
                data = fetched
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "Không tải được bảng xếp hạng. Vui lòng thử lại."
        }
        loading = false
        switchingCountry = false
    }
}

// MARK: - Bản phát hành mới (YouTube Music New Releases UI)

struct YtmNewReleasesView: View {
    let store: PlayerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var data: YtmNewReleasesData?
    @State private var loading = true
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quay lại")

                Text("Bản phát hành mới")
                    .font(.headline.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Bản\nphát hành mới")
                        .font(.largeTitle.bold())
                        .foregroundColor(.white)
                        .lineSpacing(2)
                        .padding(.horizontal, 16)

                    if loading && data == nil {
                        VStack(spacing: 12) {
                            ProgressView().tint(.white)
                            Text("Đang tải bản phát hành mới…")
                                .font(.subheadline)
                                .foregroundColor(AppColors.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 56)
                    } else if let errorMessage, data == nil {
                        ErrorBannerView(message: errorMessage) {
                            Task { await loadNewReleases() }
                        }
                        .padding(.horizontal, 16)
                    } else if let releases = data {
                        // Section 1: Đĩa nhạc và đĩa đơn (2-row horizontal grid matching YTM)
                        if !releases.albums.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("Đĩa nhạc và đĩa đơn")
                                        .font(.system(size: 18, weight: .bold))
                                        .foregroundColor(.white)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                                .padding(.horizontal, 16)

                                let rows = releases.albums.count >= 4
                                    ? [GridItem(.fixed(236), spacing: 16), GridItem(.fixed(236), spacing: 16)]
                                    : [GridItem(.fixed(236), spacing: 16)]
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHGrid(rows: rows, alignment: .top, spacing: 14) {
                                        ForEach(releases.albums, id: \.uniqueKey) { card in
                                            Button {
                                                dismiss()
                                                store.openCard(card)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 8) {
                                                    AsyncArtworkView(urlString: card.thumb, cornerRadius: 8)
                                                        .frame(width: 168, height: 168)
                                                    Text(card.title)
                                                        .font(.system(size: 14, weight: .semibold))
                                                        .foregroundColor(.white)
                                                        .lineLimit(1)
                                                    Text(card.subtitle.isEmpty ? "Đĩa đơn" : card.subtitle)
                                                        .font(.system(size: 12.5))
                                                        .foregroundColor(AppColors.textSecondary)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                }
                                                .frame(width: 168, alignment: .leading)
                                            }
                                            .buttonStyle(TactileCardButtonStyle())
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }

                        // Section 2: Video nhạc (large 16:9 widescreen cards matching YTM)
                        if !releases.videos.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("Video nhạc")
                                        .font(.system(size: 18, weight: .bold))
                                        .foregroundColor(.white)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                                .padding(.horizontal, 16)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) {
                                        ForEach(Array(releases.videos.enumerated()), id: \.element.id) { idx, video in
                                            Button {
                                                dismiss()
                                                store.playQueue(releases.videos, startIndex: idx)
                                            } label: {
                                                VStack(alignment: .leading, spacing: 8) {
                                                    ZStack(alignment: .bottomTrailing) {
                                                        AsyncArtworkView(urlString: video.artworkURL, cornerRadius: 10, fallbackURLString: video.youtubeThumbnailURL)
                                                            .frame(width: 300, height: 168)
                                                        Image(systemName: "chart.bar.fill")
                                                            .font(.system(size: 14, weight: .bold))
                                                            .foregroundColor(.white)
                                                            .padding(8)
                                                            .background(Color.black.opacity(0.45), in: Circle())
                                                            .padding(10)
                                                    }
                                                    Text(video.title)
                                                        .font(.system(size: 14, weight: .semibold))
                                                        .foregroundColor(.white)
                                                        .lineLimit(1)
                                                    Text(video.artist)
                                                        .font(.system(size: 13))
                                                        .foregroundColor(AppColors.textSecondary)
                                                        .lineLimit(1)
                                                }
                                                .frame(width: 300, alignment: .leading)
                                            }
                                            .buttonStyle(TactileCardButtonStyle())
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .refreshable { await loadNewReleases() }
        }
        .background(Color(hex: 0x070709).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            await loadNewReleases()
        }
    }

    private func loadNewReleases() async {
        loading = true
        errorMessage = nil
        do {
            let fetched = try await store.fetchYtmNewReleases()
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                data = fetched
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = "Không tải được bản phát hành mới. Vui lòng thử lại."
        }
        loading = false
    }
}


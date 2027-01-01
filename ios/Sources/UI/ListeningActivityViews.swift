import SwiftUI

/// Lightweight tactile press feedback (GPU-only scale & opacity, zero layout thrash)
struct TactileCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: configuration.isPressed)
    }
}

// MARK: - Số liệu hoạt động nghe (Spotify Sound Capsule Style)

struct ListeningStatsView: View {
    let store: PlayerStore
    @ObservedObject private var activity: ListeningActivityStore
    var onNavigateToMain: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedWeek: WeeklyListeningSummary?
    @State private var showTopTracks = false
    @State private var showTopArtists = false
    @State private var showInfoAlert = false
    @State private var appeared = false

    init(store: PlayerStore, onNavigateToMain: (() -> Void)? = nil) {
        self.store = store
        self.onNavigateToMain = onNavigateToMain
        self._activity = ObservedObject(wrappedValue: store.listeningActivity)
    }

    var body: some View {
        let weeks = activity.cachedWeeklySummaries
        let activeWeek = selectedWeek ?? weeks.first
        let previousWeeks = Array(weeks.dropFirst())

        NavigationStack {
            VStack(spacing: 0) {
                // Header
                HStack {
                    Button {
                        if selectedWeek != nil {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                                selectedWeek = nil
                            }
                        } else {
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.white.opacity(0.09), in: Circle())
                    }
                    .buttonStyle(TactileCardButtonStyle())
                    .accessibilityLabel("Quay lại")

                    Spacer()

                    Text("Số liệu hoạt động nghe")
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundColor(.white)

                    Spacer()

                    if let w = activeWeek, w.hasData {
                        ShareLink(item: shareSummary(for: w)) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.white.opacity(0.09), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Chia sẻ số liệu")
                    } else {
                        Color.clear.frame(width: 40, height: 40)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        if let week = activeWeek {
                            // Week heading
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(week.isCurrentWeek ? "Tuần này" : week.dateRangeLabel)
                                        .font(.system(size: 24, weight: .bold))
                                        .foregroundColor(.white)
                                    Button { showInfoAlert = true } label: {
                                        Image(systemName: "questionmark.circle")
                                            .font(.system(size: 17))
                                            .foregroundColor(AppColors.textSecondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                if week.isCurrentWeek {
                                    Text(week.dateRangeLabel)
                                        .font(.system(size: 13.5))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                            }

                            if activity.isSyncingRemote && !week.hasData {
                                HStack(spacing: 10) {
                                    ProgressView().tint(.white)
                                    Text("Đang tổng hợp dữ liệu Spotify & YouTube Music…")
                                        .font(.system(size: 13.5))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                                .padding(.vertical, 12)
                            }

                            // 2-Column Spotify Bento Grid
                            HStack(alignment: .top, spacing: 12) {
                                // Left Column: Minutes + Top Track
                                VStack(spacing: 12) {
                                    // Minutes Listened Card
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("Số phút đã nghe")
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundColor(AppColors.textSecondary)
                                        Text("\(week.totalMinutes)")
                                            .font(.system(size: 40, weight: .heavy))
                                            .foregroundColor(.white)
                                            .minimumScaleFactor(0.6)
                                            .lineLimit(1)
                                            .contentTransition(.numericText())
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.07))
                                    )

                                    // Top Track Card
                                    Button {
                                        if !week.topTracks.isEmpty { showTopTracks = true }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 10) {
                                            HStack {
                                                Text("Bài hát hàng đầu")
                                                    .font(.system(size: 13, weight: .medium))
                                                    .foregroundColor(AppColors.textSecondary)
                                                Spacer()
                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundColor(AppColors.textSecondary)
                                            }
                                            Text(week.topTrack?.title ?? "Chưa có dữ liệu")
                                                .font(.system(size: 17, weight: .bold))
                                                .foregroundColor(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            if let top = week.topTrack {
                                                AsyncArtworkView(urlString: top.artworkUrl, cornerRadius: 10)
                                                    .aspectRatio(1, contentMode: .fill)
                                                    .frame(maxWidth: .infinity)
                                                    .clipped()
                                                    .cornerRadius(10)
                                            } else {
                                                RoundedRectangle(cornerRadius: 10)
                                                    .fill(Color.white.opacity(0.06))
                                                    .aspectRatio(1, contentMode: .fit)
                                                    .overlay(
                                                        Image(systemName: "music.note")
                                                            .font(.system(size: 28))
                                                            .foregroundColor(AppColors.textMuted)
                                                    )
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(14)
                                        .background(
                                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                .fill(Color.white.opacity(0.07))
                                        )
                                    }
                                    .buttonStyle(TactileCardButtonStyle())
                                }

                                // Right Column: Tall Top Artist Card
                                Button {
                                    if !week.topArtists.isEmpty { showTopArtists = true }
                                } label: {
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text("Nghệ sĩ hàng đầu")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundColor(AppColors.textSecondary)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundColor(AppColors.textSecondary)
                                        }
                                        Text(week.topArtist?.name ?? "Chưa có dữ liệu")
                                            .font(.system(size: 17, weight: .bold))
                                            .foregroundColor(.white)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)

                                        Spacer(minLength: 6)

                                        if let artist = week.topArtist {
                                            AsyncArtworkView(
                                                urlString: artist.artworkUrl,
                                                cornerRadius: 999,
                                                fallbackIcon: "person.fill"
                                            )
                                            .aspectRatio(1, contentMode: .fill)
                                            .frame(maxWidth: .infinity)
                                            .clipShape(Circle())
                                        } else {
                                            Circle()
                                                .fill(Color.white.opacity(0.06))
                                                .aspectRatio(1, contentMode: .fit)
                                                .overlay(
                                                    Image(systemName: "person.fill")
                                                        .font(.system(size: 32))
                                                        .foregroundColor(AppColors.textMuted)
                                                )
                                        }

                                        Spacer(minLength: 6)
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .padding(14)
                                    .background(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .fill(Color.white.opacity(0.07))
                                    )
                                }
                                .buttonStyle(TactileCardButtonStyle())
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .opacity(appeared || reduceMotion ? 1 : 0)
                            .offset(y: appeared || reduceMotion ? 0 : 12)
                            .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: appeared)
                        }

                        // Previous Weeks
                        if selectedWeek == nil && !previousWeeks.isEmpty {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                Text("Những tuần trước")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.top, 4)

                                ForEach(previousWeeks) { week in
                                    previousWeekRow(week)
                                }
                            }
                            .opacity(appeared || reduceMotion ? 1 : 0)
                            .offset(y: appeared || reduceMotion ? 0 : 14)
                            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.88).delay(0.05), value: appeared)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 32)
                }
                .refreshable {
                    await store.syncUnifiedListeningActivity(force: true)
                    activity.refreshWeeklyStats()
                }
            }
            .background(Color(hex: 0x0E1014).ignoresSafeArea())
            .navigationDestination(isPresented: $showTopTracks) {
                if let week = activeWeek {
                    WeeklyTopTracksView(store: store, week: week)
                }
            }
            .navigationDestination(isPresented: $showTopArtists) {
                if let week = activeWeek {
                    WeeklyTopArtistsView(store: store, week: week) {
                        showTopArtists = false
                        dismiss()
                        onNavigateToMain?()
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .onAppear { appeared = true }
        .task {
            activity.refreshWeeklyStats()
            await store.syncUnifiedListeningActivity()
        }
        .alert("Số liệu hoạt động nghe", isPresented: $showInfoAlert) {
            Button("Đã hiểu", role: .cancel) {}
        } message: {
            Text("Tổng hợp trực tiếp trên thiết bị từ các bài hát và podcast bạn nghe trên cả Spotify và YouTube Music, tự động khử trùng giữa hai nguồn.")
        }
    }

    @ViewBuilder
    private func previousWeekRow(_ week: WeeklyListeningSummary) -> some View {
        if week.hasData {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                    selectedWeek = week
                }
            } label: {
                HStack(spacing: 14) {
                    if let artist = week.topArtist {
                        AsyncArtworkView(urlString: artist.artworkUrl, cornerRadius: 24, fallbackIcon: "person.fill")
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                    } else if let track = week.topTrack {
                        AsyncArtworkView(urlString: track.artworkUrl, cornerRadius: 8)
                            .frame(width: 48, height: 48)
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 48, height: 48)
                            .overlay(Image(systemName: "music.note").foregroundColor(AppColors.textMuted))
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(week.dateRangeLabel)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                        if let artist = week.topArtist {
                            Text(artist.name)
                                .font(.system(size: 13.5))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                            Text("Nghệ sĩ hàng đầu · \(week.totalMinutes) phút")
                                .font(.system(size: 12.5))
                                .foregroundColor(AppColors.textMuted)
                        } else if let track = week.topTrack {
                            Text(track.title)
                                .font(.system(size: 13.5))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                            Text("\(track.playCount) lượt phát")
                                .font(.system(size: 12.5))
                                .foregroundColor(AppColors.textMuted)
                        }
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                )
            }
            .buttonStyle(TactileCardButtonStyle())
        } else {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(0.05))
                    .frame(width: 48, height: 48)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 18))
                            .foregroundColor(AppColors.textMuted.opacity(0.6))
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(week.dateRangeLabel)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(AppColors.textSecondary.opacity(0.75))
                    Text("Không có số liệu hoạt động nghe cho tuần này")
                        .font(.system(size: 12.5))
                        .foregroundColor(AppColors.textMuted.opacity(0.7))
                        .lineLimit(2)
                }
                Spacer()
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.035))
            )
        }
    }

    private func shareSummary(for week: WeeklyListeningSummary) -> String {
        var lines = ["Số liệu hoạt động nghe (\(week.dateRangeLabel)):"]
        lines.append("• \(week.totalMinutes) phút đã nghe · \(week.uniqueTrackCount) bài hát")
        if let topArtist = week.topArtist {
            lines.append("• Nghệ sĩ hàng đầu: \(topArtist.name)")
        }
        if let topTrack = week.topTrack {
            lines.append("• Bài hát hàng đầu: \(topTrack.title) – \(topTrack.artist)")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Bài hát hàng đầu (Weekly Top Tracks)

struct WeeklyTopTracksView: View {
    let store: PlayerStore
    let week: WeeklyListeningSummary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var actionTrack: TrackItem?
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)

                Spacer()

                Text("Bài hát hàng đầu")
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundColor(.white)

                Spacer()

                ShareLink(item: "Tuần \(week.dateRangeLabel): Mình đã nghe \(week.uniqueTrackCount) bài hát (\(week.totalMinutes) phút). Top 1: \(week.topTrack?.title ?? "—").") {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(week.dateRangeLabel)
                        .font(.system(size: 13.5))
                        .foregroundColor(AppColors.textSecondary)

                    (
                        Text("Bạn đã nghe ")
                            .foregroundColor(.white)
                        + Text("\(week.uniqueTrackCount) bài hát")
                            .foregroundColor(Color(hex: 0x90CAF9))
                        + Text(week.isCurrentWeek ? " trong tuần này" : " trong tuần đó")
                            .foregroundColor(.white)
                    )
                    .font(.system(size: 27, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Color.white.opacity(0.12))

                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(week.topTracks) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 12) {
                                    VStack(spacing: 3) {
                                        Text("\(item.rank)")
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundColor(.white)
                                        if let delta = item.rankDelta, delta != 0 {
                                            Image(systemName: delta > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                                                .font(.system(size: 8))
                                                .foregroundColor(delta > 0 ? AppColors.spotifyGreen : AppColors.ytmAccent)
                                        }
                                    }
                                    .frame(width: 24)

                                    AsyncArtworkView(urlString: item.artworkUrl, cornerRadius: 8)
                                        .frame(width: 58, height: 58)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Text(item.artist)
                                            .font(.system(size: 13.5))
                                            .foregroundColor(AppColors.textSecondary)
                                            .lineLimit(1)
                                        Text("\(item.playCount) lượt phát")
                                            .font(.system(size: 12.5))
                                            .foregroundColor(AppColors.textMuted)
                                    }

                                    Spacer(minLength: 4)

                                    if let track = item.track {
                                        Button { actionTrack = track } label: {
                                            Image(systemName: "ellipsis")
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundColor(AppColors.textSecondary)
                                                .frame(width: 36, height: 36)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if let track = item.track {
                                        store.playTrack(track)
                                    }
                                }

                                if item.weeksInTop10 > 0 {
                                    Text("\(item.weeksInTop10) tuần trong top 10")
                                        .font(.system(size: 12.5))
                                        .foregroundColor(AppColors.textSecondary)
                                        .padding(.leading, 36)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
        }
        .background(Color(hex: 0x0E1014).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { appeared = true }
        .sheet(item: $actionTrack) { track in
            TrackActionsSheet(store: store, track: track)
        }
    }
}

// MARK: - Nghệ sĩ hàng đầu (Weekly Top Artists)

struct WeeklyTopArtistsView: View {
    let store: PlayerStore
    let week: WeeklyListeningSummary
    var onNavigateToMain: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var menuArtist: RankedArtistStat?
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quay lại")

                Spacer()

                Text("Nghệ sĩ hàng đầu")
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundColor(.white)

                Spacer()

                ShareLink(item: "Tuần \(week.dateRangeLabel): Mình đã nghe \(week.topArtists.count) nghệ sĩ. Top 1: \(week.topArtist?.name ?? "—").") {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Chia sẻ nghệ sĩ hàng đầu")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(week.dateRangeLabel)
                        .font(.system(size: 13.5))
                        .foregroundColor(AppColors.textSecondary)

                    (
                        Text("Bạn đã nghe ")
                            .foregroundColor(.white)
                        + Text("\(week.topArtists.count) nghệ sĩ")
                            .foregroundColor(Color(hex: 0x90CAF9))
                        + Text(week.isCurrentWeek ? " trong tuần này" : " trong tuần đó")
                            .foregroundColor(.white)
                    )
                    .font(.system(size: 27, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)

                    Divider().overlay(Color.white.opacity(0.12))

                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(week.topArtists) { artist in
                            HStack(spacing: 14) {
                                VStack(spacing: 3) {
                                    Text("\(artist.rank)")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundColor(.white)
                                    if let delta = artist.rankDelta, delta != 0 {
                                        Image(systemName: delta > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                                            .font(.system(size: 8))
                                            .foregroundColor(delta > 0 ? AppColors.spotifyGreen : AppColors.ytmAccent)
                                    }
                                }
                                .frame(width: 24)

                                AsyncArtworkView(urlString: artist.artworkUrl, cornerRadius: 39, fallbackIcon: "person.fill")
                                    .frame(width: 78, height: 78)
                                    .clipShape(Circle())

                                Text(artist.name)
                                    .font(.system(size: 16.5, weight: .medium))
                                    .foregroundColor(.white)
                                    .lineLimit(2)

                                Spacer(minLength: 8)

                                Button { menuArtist = artist } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(AppColors.textSecondary)
                                        .frame(width: 36, height: 36)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Tùy chọn nghệ sĩ")
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                openArtist(artist)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
        }
        .background(Color(hex: 0x0E1014).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .confirmationDialog(
            menuArtist?.name ?? "",
            isPresented: Binding(
                get: { menuArtist != nil },
                set: { if !$0 { menuArtist = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let artist = menuArtist {
                Button("Xem trang nghệ sĩ") { openArtist(artist) }
                Button("Tìm bài hát của \(artist.name)") {
                    store.selectTab(.SEARCH)
                    store.submitSearch(artist.name)
                    onNavigateToMain?()
                }
            }
            Button("Hủy", role: .cancel) {}
        }
    }

    private func openArtist(_ artist: RankedArtistStat) {
        if store.platform != artist.platform {
            store.switchPlatform(to: artist.platform)
        }
        store.openCard(CardItem(
            title: artist.name,
            subtitle: "Nghệ sĩ",
            thumb: artist.artworkUrl,
            kind: "artist",
            id: artist.artistId ?? ""
        ))
        onNavigateToMain?()
    }
}

// MARK: - Gần đây (Unified Spotify + YouTube Music History)

struct UnifiedRecentActivityView: View {
    let store: PlayerStore
    @ObservedObject private var activity: ListeningActivityStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var mediaFilter: RecentMediaFilter = .all
    @State private var platformFilter: RecentPlatformFilter = .all
    @State private var expandedClusters: Set<String> = []

    init(store: PlayerStore) {
        self.store = store
        self._activity = ObservedObject(wrappedValue: store.listeningActivity)
    }

    var body: some View {
        let days = activity.groupedRecentDays(mediaFilter: mediaFilter, platformFilter: platformFilter)

        VStack(spacing: 0) {
            // Header
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Quay lại")

                Spacer()

                Text("Gần đây")
                    .font(.system(size: 16.5, weight: .bold))
                    .foregroundColor(.white)

                Spacer()

                if activity.isSyncingRemote {
                    ProgressView()
                        .tint(.white)
                        .frame(width: 40, height: 40)
                } else {
                    Color.clear.frame(width: 40, height: 40)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 10)

            // Filter Chips (Nhạc, Podcast + Spotify / YouTube Music)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if mediaFilter != .all || platformFilter != .all {
                        Button {
                            mediaFilter = .all
                            platformFilter = .all
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    filterChip("Nhạc", selected: mediaFilter == .music) {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                            mediaFilter = mediaFilter == .music ? .all : .music
                        }
                    }
                    filterChip("Podcast", selected: mediaFilter == .podcast) {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                            mediaFilter = mediaFilter == .podcast ? .all : .podcast
                        }
                    }
                    filterChip("Spotify", selected: platformFilter == .spotify, activeColor: AppColors.spotifyGreen, activeText: .black) {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                            platformFilter = platformFilter == .spotify ? .all : .spotify
                        }
                    }
                    filterChip("YouTube Music", selected: platformFilter == .youtube, activeColor: AppColors.ytmAccent, activeText: .white) {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                            platformFilter = platformFilter == .youtube ? .all : .youtube
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 14)

            // Day-grouped activity feed
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if days.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 36))
                                .foregroundColor(AppColors.textMuted)
                            Text("Chưa có lịch sử nghe gần đây")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                            Text("Các bài hát & podcast bạn nghe trên Spotify và YouTube Music sẽ xuất hiện tại đây.")
                                .font(.system(size: 13.5))
                                .foregroundColor(AppColors.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                        .padding(.horizontal, 24)
                    } else {
                        ForEach(days) { day in
                            VStack(alignment: .leading, spacing: 14) {
                                Text(day.heading)
                                    .font(.system(size: 21, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.top, 2)

                                ForEach(day.clusters) { cluster in
                                    clusterView(cluster)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
            .refreshable {
                await store.syncUnifiedListeningActivity(force: true)
            }
        }
        .background(Color(hex: 0x0E1014).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            await store.syncUnifiedListeningActivity()
        }
    }

    private func filterChip(
        _ title: String,
        selected: Bool,
        activeColor: Color = AppColors.spotifyGreen,
        activeText: Color = .black,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(selected ? activeText : .white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(selected ? activeColor : Color.white.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func clusterView(_ cluster: RecentActivityCluster) -> some View {
        let isExpanded = expandedClusters.contains(cluster.id)

        VStack(alignment: .leading, spacing: 10) {
            switch cluster.kind {
            case .playlist(let title, let platform):
                let count = cluster.distinctTrackCount
                let src = platform == .SPOTIFY ? "Spotify" : "YouTube Music"
                expandableHeader(
                    id: cluster.id,
                    isExpanded: isExpanded,
                    artwork: {
                        AsyncArtworkView(urlString: cluster.primaryArtwork, cornerRadius: 8)
                            .frame(width: 54, height: 54)
                    },
                    title: title,
                    subtitle: "Đã phát \(count) bài hát · Danh sách phát · \(src)"
                )

            case .artist(let name, _, _):
                let count = cluster.distinctTrackCount
                expandableHeader(
                    id: cluster.id,
                    isExpanded: isExpanded,
                    artwork: {
                        AsyncArtworkView(urlString: cluster.primaryArtwork, cornerRadius: 27, fallbackIcon: "person.fill")
                            .frame(width: 54, height: 54)
                            .clipShape(Circle())
                    },
                    title: name,
                    subtitle: "Nghệ sĩ · Đã phát \(count) bài hát"
                )

            case .standaloneTracks:
                let count = cluster.distinctTrackCount
                expandableHeader(
                    id: cluster.id,
                    isExpanded: isExpanded,
                    artwork: {
                        stackedArtwork(primary: cluster.primaryArtwork, secondary: cluster.secondaryArtworks.dropFirst().first)
                    },
                    title: "Đã phát \(count) bài hát",
                    subtitle: cluster.events.first.map { "\($0.title) · \($0.artist)" }
                )

            case .podcastEpisode(let epTitle, let showTitle, let remainingSec, let durationSec):
                HStack(spacing: 12) {
                    AsyncArtworkView(urlString: cluster.primaryArtwork, cornerRadius: 8, fallbackIcon: "mic.fill")
                        .frame(width: 54, height: 54)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(epTitle)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text("Tập · \(showTitle)")
                            .font(.system(size: 13))
                            .foregroundColor(AppColors.textSecondary)
                            .lineLimit(1)
                        if let rem = remainingSec, rem > 0 {
                            let mins = max(1, rem / 60)
                            let progress: CGFloat = durationSec > 0
                                ? min(1, max(0.06, 1 - CGFloat(rem) / CGFloat(durationSec)))
                                : 0.15
                            HStack(spacing: 8) {
                                Text("Còn \(mins) phút")
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textSecondary)
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.white.opacity(0.18))
                                        Capsule().fill(AppColors.spotifyGreen)
                                            .frame(width: geo.size.width * progress)
                                    }
                                }
                                .frame(width: 74, height: 4)
                            }
                        }
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                }

            case .libraryAdded(let title, let isLiked, let count, let isPodcast):
                HStack(spacing: 12) {
                    ZStack(alignment: .bottomLeading) {
                        AsyncArtworkView(urlString: cluster.primaryArtwork, cornerRadius: 8)
                            .frame(width: 54, height: 54)
                        if isLiked {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(LinearGradient(colors: [Color(hex: 0x5B3FF6), Color(hex: 0xB8C7F9)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 22, height: 22)
                                .overlay(Image(systemName: "heart.fill").font(.system(size: 10)).foregroundColor(.white))
                                .offset(x: -3, y: 3)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(AppColors.spotifyGreen)
                            Text("Đã thêm \(count) \(isPodcast ? "tập" : "bài hát")")
                                .font(.system(size: 13))
                                .foregroundColor(AppColors.textSecondary)
                        }
                    }

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            toggleExpanded(cluster.id)
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(AppColors.textSecondary)
                            .frame(width: 26, height: 26)
                            .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.2))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Expanded track items
            if isExpanded {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(cluster.events) { ev in
                        HStack(spacing: 10) {
                            AsyncArtworkView(urlString: ev.artworkUrl, cornerRadius: 6)
                                .frame(width: 40, height: 40)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(ev.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(ev.platform == .SPOTIFY ? AppColors.spotifyGreen : AppColors.ytmAccent)
                                        .frame(width: 6, height: 6)
                                    Text(ev.artist)
                                        .font(.system(size: 12.5))
                                        .foregroundColor(AppColors.textSecondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if ev.track != nil {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(AppColors.textSecondary)
                            }
                        }
                        .padding(.leading, 12)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let track = ev.track {
                                store.playTrack(track)
                            }
                        }
                    }
                }
                .padding(.top, 2)
                .clipped()
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func expandableHeader<Art: View>(
        id: String,
        isExpanded: Bool,
        @ViewBuilder artwork: () -> Art,
        title: String,
        subtitle: String?
    ) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86)) {
                toggleExpanded(id)
            }
        } label: {
            HStack(spacing: 12) {
                artwork()
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 13))
                            .foregroundColor(AppColors.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(AppColors.textSecondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .frame(width: 26, height: 26)
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1.2))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileCardButtonStyle())
    }

    private func stackedArtwork(primary: String, secondary: String?) -> some View {
        ZStack(alignment: .leading) {
            if let secondary, !secondary.isEmpty {
                AsyncArtworkView(urlString: secondary, cornerRadius: 7)
                    .frame(width: 46, height: 46)
                    .opacity(0.55)
                    .offset(x: 8)
            }
            AsyncArtworkView(urlString: primary, cornerRadius: 8)
                .frame(width: 50, height: 50)
        }
        .frame(width: 54, height: 54, alignment: .leading)
    }

    private func toggleExpanded(_ id: String) {
        if expandedClusters.contains(id) {
            expandedClusters.remove(id)
        } else {
            expandedClusters.insert(id)
        }
    }
}


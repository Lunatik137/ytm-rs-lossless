import SwiftUI
import WebKit

private struct SettingsCategory: Identifiable {
    let id: String
    let group: String
    let title: String
    let subtitle: String
    let keywords: String
    let systemIcon: String
}

private let SETTINGS_CATEGORIES: [SettingsCategory] = {
    let categories = [
        SettingsCategory(id: "playback", group: "Nghe nhạc", title: "Phát nhạc & Chất lượng", subtitle: "Auto Lossless FLAC, tốc độ phát, tự động phát, hẹn giờ", keywords: "lossless quality speed autoplay sleep ab loop", systemIcon: "play.circle.fill"),
        SettingsCategory(id: "sound", group: "Nghe nhạc", title: "Âm thanh & Equalizer", subtitle: "EQ 5 băng tần, Bass Boost, chuẩn hoá âm lượng", keywords: "sound eq equalizer bass normalize volume", systemIcon: "waveform.path"),
        SettingsCategory(id: "lyrics", group: "Nghe nhạc", title: "Lời bài hát (Karaoke)", subtitle: "Cỡ chữ, word-sync, glow, mờ chiều sâu, độ trễ, dịch tự động", keywords: "lyrics karaoke glow blur wave translation offset font", systemIcon: "text.bubble.fill"),
        SettingsCategory(id: "themes", group: "Giao diện", title: "Chủ đề & Đổi màu động", subtitle: "Đổi màu theo ảnh bìa, nền Mesh Kawarp, 6 preset", keywords: "theme color dynamic kawarp amoled mesh", systemIcon: "paintpalette.fill"),
        SettingsCategory(id: "appearance", group: "Giao diện", title: "Hiển thị & Biểu tượng", subtitle: "Badge chất lượng, giữ sáng màn hình, icon Warp", keywords: "appearance keep screen icon warp badge", systemIcon: "slider.horizontal.3"),
        SettingsCategory(id: "accounts", group: "Nguồn nhạc", title: "Nguồn nhạc", subtitle: "Qobuz 24-bit, Monochrome, NetEase, QQ Music, JioSaavn", keywords: "source lossless qobuz monochrome netease qq jiosaavn", systemIcon: "antenna.radiowaves.left.and.right"),
        SettingsCategory(id: "myspoti", group: "Nguồn nhạc", title: "Kho MySpoti", subtitle: "NCT Flow, thêm kho và quản lý tiện ích nguồn phát", keywords: "myspoti extension plugin repo nct nhaccuatui lossless", systemIcon: "puzzlepiece.extension"),
        SettingsCategory(id: "app", group: "Ứng dụng", title: "Tải xuống, Bộ nhớ & Thông tin", subtitle: "Nhạc offline, xoá cache, lịch sử, phiên bản 0.4.6", keywords: "downloads storage cache history clear about version", systemIcon: "internaldrive.fill")
    ]
#if DEBUG
    return categories + [SettingsCategory(
        id: "podcast-audit", group: "Debug", title: "Kiểm tra lời podcast",
        subtitle: "Rà soát từng tập và xuất CSV", keywords: "debug transcript podcast preview csv",
        systemIcon: "text.magnifyingglass"
    )]
#else
    return categories
#endif
}()

struct SettingsScreen: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
#if DEBUG
    @StateObject private var podcastAudit = PodcastAuditViewModel()
#endif

    var body: some View {
        ZStack {
            content
                .id(store.settingsSection)
                .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: 10)))
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: store.settingsSection)
    }

    @ViewBuilder
    private var content: some View {
        if let sec = store.settingsSection {
#if DEBUG
            if sec == "podcast-audit" {
                PodcastAuditView(store: store, model: podcastAudit)
            } else {
                SettingsDetailView(section: sec, store: store)
            }
#else
            SettingsDetailView(section: sec, store: store)
#endif
        } else {
            let q = store.settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let filtered = q.isEmpty ? SETTINGS_CATEGORIES : SETTINGS_CATEGORIES.filter {
                $0.title.lowercased().contains(q)
                    || $0.subtitle.lowercased().contains(q)
                    || $0.keywords.lowercased().contains(q)
            }
            let baseGroups = ["Nghe nhạc", "Giao diện", "Nguồn nhạc", "Ứng dụng"]
#if DEBUG
            let groups = baseGroups + ["Debug"]
#else
            let groups = baseGroups
#endif

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Cài đặt")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.white)

                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundColor(AppColors.textSecondary)
                        TextField(
                            "",
                            text: Binding(
                                get: { store.settingsQuery },
                                set: { store.settingsQuery = $0 }
                            ),
                            prompt: Text("Tìm cài đặt (EQ, lời bài hát, theme, tải x...)").foregroundColor(AppColors.textSecondary)
                        )
                        .foregroundColor(.white)
                        .font(.system(size: 14.5))
                        if !store.settingsQuery.isEmpty {
                            Button { store.settingsQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(AppColors.textSecondary)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 42)
                    .background(RoundedRectangle(cornerRadius: 21).fill(Color.white.opacity(0.08)))

                    ForEach(groups, id: \.self) { groupName in
                        let items = filtered.filter { $0.group == groupName }
                        if !items.isEmpty {
                            Text(groupName.uppercased())
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(store.accentColor)
                                .padding(.top, 8)
                                .padding(.leading, 4)

                            ForEach(items) { cat in
                                Button {
                                    store.settingsSection = cat.id
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 10)
                                                .fill(store.accentColor.opacity(0.16))
                                                .frame(width: 38, height: 38)
                                            Image(systemName: cat.systemIcon)
                                                .foregroundColor(store.accentColor)
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(cat.title)
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundColor(.white)
                                            Text(cat.subtitle)
                                                .font(.system(size: 12))
                                                .foregroundColor(AppColors.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(AppColors.textSecondary)
                                    }
                                    .padding(14)
                                    .playerGlass(cornerRadius: 14)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
    }
}

private struct SettingsDetailView: View {
    let section: String
    @ObservedObject var store: PlayerStore
    @State private var showSourceOrder = false

    var body: some View {
        let s = store.settings
        let accent = store.accentColor
        let title = SETTINGS_CATEGORIES.first { $0.id == section }?.title ?? "Cài đặt"

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { store.settingsSection = nil } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(8)
                }
                Text(title)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    switch section {
                    case "myspoti":
                        MySpotiSettingsView()
                    case "playback":
                        sectionLabel("Chất lượng âm thanh")
                        choiceTile(
                            title: "Auto Lossless FLAC",
                            subtitle: "Tự động lấy FLAC 24-bit/16-bit -> HQ 320k -> YouTube Music",
                            selected: s.qualityMode == .AUTO_LOSSLESS,
                            accent: accent
                        ) { store.updateSettings { $0.qualityMode = .AUTO_LOSSLESS } }
                        choiceTile(
                            title: "YouTube Music Direct",
                            subtitle: "Phát thẳng AAC từ YouTube Music (tải nhanh nhất)",
                            selected: s.qualityMode == .YTM_ONLY,
                            accent: accent
                        ) { store.updateSettings { $0.qualityMode = .YTM_ONLY } }

                        toggleTile("Tự động phát bài tiếp theo", "Tự chuyển sang bài tiếp theo trong hàng chờ", isOn: s.autoplay, accent: accent) { v in
                            store.updateSettings { $0.autoplay = v }
                        }

                        sectionLabel("Chuyển bài (AutoMix / Crossfade)")
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                ForEach(TransitionMode.allCases) { mode in
                                    let selected = s.transitionMode == mode
                                    Button {
                                        store.setTransitionMode(mode)
                                    } label: {
                                        Text(mode.label)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(selected ? .black : .white)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 8)
                                            .background(Capsule().fill(selected ? accent : Color.white.opacity(0.09)))
                                    }
                                }
                            }
                            Text(
                                s.transitionMode == .OFF
                                    ? "Phát nối tiếp tiêu chuẩn, ưu tiên gapless."
                                    : s.transitionMode == .CROSSFADE
                                        ? "Mờ dần giữa bài trước và bài sau theo thời lượng bên dưới."
                                        : "Đồng bộ nhịp beat, giữ intro nhạc & chuyển mượt theo phong cách Apple Music."
                            )
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.textSecondary)

                            if s.transitionMode == .CROSSFADE {
                                HStack {
                                    Text("Thời lượng Crossfade").font(.system(size: 13, weight: .medium)).foregroundColor(.white)
                                    Spacer()
                                    Text("\(s.crossfadeDurationSec)s").font(.system(size: 13, weight: .bold)).foregroundColor(accent)
                                }
                                Slider(
                                    value: Binding(
                                        get: { Double(s.crossfadeDurationSec) },
                                        set: { v in store.updateSettings { $0.crossfadeDurationSec = Int(v.rounded()) } }
                                    ),
                                    in: 1...12,
                                    step: 1
                                ).tint(accent)
                            }
                        }
                        .padding(14)
                        .playerGlass(cornerRadius: 14)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Tốc độ phát").fontWeight(.semibold).foregroundColor(.white)
                                Spacer()
                                Text(String(format: "%.2fx", s.playbackSpeed)).fontWeight(.bold).foregroundColor(accent)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(s.playbackSpeed) },
                                    set: { v in store.updateSettings { $0.playbackSpeed = Float((v * 20).rounded() / 20) } }
                                ),
                                in: 0.75...2.0
                            ).tint(accent)
                        }
                        .padding(14)
                        .playerGlass(cornerRadius: 14)

                        sectionLabel("Hẹn giờ tắt nhạc")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach([(0, "Tắt"), (15, "15 phút"), (30, "30 phút"), (45, "45 phút"), (60, "60 phút")], id: \.0) { mins, lbl in
                                    let active = mins == 0 ? (store.sleepTimerRemainingMs == 0 && !store.sleepAfterCurrentTrack) : store.sleepTimerRemainingMs > 0
                                    Button { store.setSleepTimerMinutes(mins) } label: {
                                        Text(lbl)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(active ? .black : .white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Capsule().fill(active ? accent : Color.white.opacity(0.08)))
                                    }
                                }
                                Button { store.setSleepAfterCurrentTrack(!store.sleepAfterCurrentTrack) } label: {
                                    Text("Hết bài này")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(store.sleepAfterCurrentTrack ? .black : .white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Capsule().fill(store.sleepAfterCurrentTrack ? accent : Color.white.opacity(0.08)))
                                }
                            }
                        }

                    case "sound":
                        toggleTile("Chuẩn hoá âm lượng", "Giữ mức âm lượng đồng đều giữa các bài", isOn: s.normalizeVolume, accent: accent) { v in
                            store.updateSettings { $0.normalizeVolume = v }
                        }
                        toggleTile("Equalizer", "Điều chỉnh 5 băng tần khi phát từ tệp hoặc luồng trực tiếp. Luồng HLS bỏ qua EQ.", isOn: s.eqEnabled, accent: accent) { v in
                            store.updateSettings { $0.eqEnabled = v }
                        }
                        sectionLabel("Preset Equalizer")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(EqPreset.allCases) { preset in
                                    Button {
                                        store.updateSettings {
                                            $0.eqEnabled = true
                                            $0.eqPreset = preset
                                            $0.eqBandsMb = preset.bandMillibels
                                        }
                                    } label: {
                                        Text(preset.label)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundColor(s.eqPreset == preset ? .black : .white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(Capsule().fill(s.eqPreset == preset ? accent : Color.white.opacity(0.08)))
                                    }
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("5 Băng tần (60Hz · 230Hz · 910Hz · 3.6kHz · 14kHz)")
                                .font(.system(size: 12))
                                .foregroundColor(AppColors.textSecondary)
                            let labels = ["60 Hz", "230 Hz", "910 Hz", "3.6 kHz", "14 kHz"]
                            ForEach(0..<5, id: \.self) { idx in
                                let mb = idx < s.eqBandsMb.count ? s.eqBandsMb[idx] : 0
                                HStack {
                                    Text(labels[idx]).font(.system(size: 12)).foregroundColor(.white).frame(width: 56, alignment: .leading)
                                    Slider(
                                        value: Binding(
                                            get: { Double(mb) },
                                            set: { val in
                                                store.updateSettings { cur in
                                                    cur.eqEnabled = true
                                                    if cur.eqBandsMb.count == 5 { cur.eqBandsMb[idx] = Int(val) }
                                                }
                                            }
                                        ),
                                        in: -1200...1200
                                    ).tint(accent)
                                    Text("\(mb / 100) dB").font(.system(size: 11.5)).foregroundColor(accent).frame(width: 44, alignment: .trailing)
                                }
                            }
                        }
                        .padding(14)
                        .playerGlass(cornerRadius: 14)

                    case "lyrics":
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Cỡ chữ lời bài hát").fontWeight(.semibold).foregroundColor(.white)
                                Spacer()
                                Text(String(format: "%.1fx", s.lyricsTextScale)).fontWeight(.bold).foregroundColor(accent)
                            }
                            Slider(value: Binding(get: { Double(s.lyricsTextScale) }, set: { v in store.updateSettings { $0.lyricsTextScale = Float(v) } }), in: 0.7...1.6).tint(accent)

                            HStack {
                                Text("Độ trễ đồng bộ (Offset)").fontWeight(.semibold).foregroundColor(.white)
                                Spacer()
                                Text(String(format: "%.1fs", Double(s.lyricsOffsetMs) / 1000.0)).fontWeight(.bold).foregroundColor(accent)
                            }
                            Slider(value: Binding(get: { Double(s.lyricsOffsetMs) }, set: { v in store.updateSettings { $0.lyricsOffsetMs = (Int(v) / 100) * 100 } }), in: -2000...2000).tint(accent)
                        }
                        .padding(14)
                        .playerGlass(cornerRadius: 14)

                        toggleTile("Hiệu ứng phát sáng (Glow Karaoke)", "Toả sáng mượt trên dòng đang hát giống PC", isOn: s.lyricsGlow, accent: accent) { v in store.updateSettings { $0.lyricsGlow = v } }
                        toggleTile("Làm mờ chiều sâu dòng xa", "Lọc mờ quang học theo khoảng cách dòng", isOn: s.lyricsBlurDistant, accent: accent) { v in store.updateSettings { $0.lyricsBlurDistant = v } }
                        toggleTile("Hiệu ứng sóng từ (Word Wave)", "Từng từ nhô nhẹ & quét sáng Karaoke", isOn: s.lyricsWordWave, accent: accent) { v in store.updateSettings { $0.lyricsWordWave = v } }
                        toggleTile("Làm mờ các dòng ở xa", "Tạo chiều sâu tập trung câu hiện tại", isOn: s.lyricsDimDistant, accent: accent) { v in store.updateSettings { $0.lyricsDimDistant = v } }
                        toggleTile("Chữ in đậm", "Tăng độ tương phản cho lời bài hát", isOn: s.lyricsBold, accent: accent) { v in store.updateSettings { $0.lyricsBold = v } }
                        toggleTile("Căn giữa lời bài hát", "Căn giữa màn hình thay vì căn trái", isOn: s.lyricsCentered, accent: accent) { v in store.updateSettings { $0.lyricsCentered = v } }

                        sectionLabel("Tự động dịch lời")
                        HStack(spacing: 8) {
                            ForEach([("off", "Tắt"), ("vi", "Tiếng Việt"), ("en", "English")], id: \.0) { code, lbl in
                                Button { store.updateSettings { $0.lyricsTranslateLang = code } } label: {
                                    Text(lbl)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(s.lyricsTranslateLang == code ? .black : .white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Capsule().fill(s.lyricsTranslateLang == code ? accent : Color.white.opacity(0.08)))
                                }
                            }
                        }

                    case "themes":
                        toggleTile("Đổi màu động theo ảnh bìa", "Tự rút trích bảng màu từ bìa album đang phát", isOn: s.dynamicColor, accent: accent) { v in
                            store.updateSettings { $0.dynamicColor = v }
                        }
                        toggleTile("Nền Mesh động Kawarp", "Hiệu ứng chuyển sắc luân chuyển mượt ở màn hình phát", isOn: s.kawarpMesh, accent: accent) { v in
                            store.updateSettings { $0.kawarpMesh = v }
                        }
                        sectionLabel("Theme Preset")
                        ForEach(ThemePreset.allCases) { preset in
                            choiceTile(
                                title: preset.label,
                                subtitle: preset == .AMOLED ? "Đen tuyệt đối tiết kiệm pin OLED" : "Bảng màu \(preset.label)",
                                selected: s.themePreset == preset,
                                accent: accent
                            ) { store.updateSettings { $0.themePreset = preset } }
                        }

                    case "appearance":
                        toggleTile(
                            "Liquid Glass",
                            "Áp dụng cho các thành phần giao diện trong Spotube",
                            isOn: s.liquidGlass,
                            accent: accent
                        ) { enabled in
                            store.updateSettings { $0.liquidGlass = enabled }
                        }
                        toggleTile("Hiện badge chất lượng trên Mini-Player", "Hiển thị FLAC 24b / HQ 320k / AAC", isOn: s.showQualityBadge, accent: accent) { v in
                            store.updateSettings { $0.showQualityBadge = v }
                        }
                        toggleTile("Giữ màn hình sáng khi xem Lời", "Không tắt màn hình lúc mở tab Lời bài hát", isOn: s.keepScreenOnLyrics, accent: accent) { v in
                            store.updateSettings { $0.keepScreenOnLyrics = v }
                        }

                    case "accounts":
                        sectionLabel("Nguồn phát Lossless / HQ")
                        toggleTile("Qobuz Hi-Res (24-bit / 96kHz FLAC)", "Nguồn Hi-Res khi NCT không có FLAC", isOn: s.sourceQobuzHiRes, accent: accent) { v in store.updateSettings { $0.sourceQobuzHiRes = v } }
                        toggleTile("Monochrome FLAC (24-bit / 16-bit)", "Nguồn Tidal FLAC ưu tiên tiếp theo", isOn: s.sourceMonochrome, accent: accent) { v in store.updateSettings { $0.sourceMonochrome = v } }
                        toggleTile("NetEase FLAC / MP3 320k", "Nguồn lossless & 320kbps đa vùng", isOn: s.sourceNetease, accent: accent) { v in store.updateSettings { $0.sourceNetease = v } }
                        toggleTile("QQ Music (FLAC / 320k)", "Nguồn FLAC 16-bit & 320k từ QQ Music", isOn: s.sourceQqMusic, accent: accent) { v in store.updateSettings { $0.sourceQqMusic = v } }
                        toggleTile("JioSaavn HQ 320k AAC", "Dự phòng 320k tốc độ cao", isOn: s.sourceJiosaavn, accent: accent) { v in store.updateSettings { $0.sourceJiosaavn = v } }

                        Button { showSourceOrder = true } label: {
                            Label("Thứ tự ưu tiên nguồn phát", systemImage: "list.number")
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .playerGlass(cornerRadius: 16, interactive: true)
                        }
                        .buttonStyle(.plain)

                    case "app":
                        Button {
                            store.settingsSection = nil
                            store.selectTab(.LIBRARY)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "arrow.down.circle.fill").foregroundColor(AppColors.providerAccent(store.platform))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.downloadedPodcasts.isEmpty ? "Nhạc đã tải offline" : "Nội dung đã tải offline")
                                        .fontWeight(.semibold).foregroundColor(.white)
                                    let subtitle = store.downloadedPodcasts.isEmpty
                                        ? "\(store.downloadedTracks.count) bài đã lưu trong máy"
                                        : "\(store.downloadedTracks.count) bài · \(store.downloadedPodcasts.count) tập podcast đã lưu trong máy"
                                    Text(subtitle)
                                        .font(.system(size: 12)).foregroundColor(AppColors.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundColor(AppColors.textSecondary)
                            }
                            .padding(14)
                            .playerGlass(cornerRadius: 14)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 10) {
                            Button { store.clearSearchHistory() } label: {
                                Text("Xoá lịch sử tìm")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.24)))
                            }
                            Button { store.clearAppCache() } label: {
                                Text("Làm mới cache")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.24)))
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Spotube iOS v0.4.6").fontWeight(.bold).foregroundColor(.white)
                            Text("Bản độc lập trên iOS · Không cần kết nối PC.").font(.system(size: 12.5)).foregroundColor(AppColors.textSecondary)
                            Text("InnerTube + Spotify Pathfinder + Qobuz/Monochrome/NetEase/JioSaavn FLAC + Unison/NetEase/LRCLIB Karaoke")
                                .font(.system(size: 11.5)).foregroundColor(AppColors.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.05)))

                    default:
                        EmptyView()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .sheet(isPresented: $showSourceOrder) {
            NavigationStack {
                List {
                    Section {
                        ForEach(store.settings.orderedSources) { source in
                            HStack {
                                Text(source.label)
                                Spacer()
                                if !store.settings.isSourceEnabled(source) {
                                    Text("Đã tắt").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onMove { indices, destination in
                            store.updateSettings {
                                var order = $0.orderedSources
                                order.move(fromOffsets: indices, toOffset: destination)
                                $0.preferredSourceOrder = order
                            }
                        }
                    } footer: {
                        Text("Kéo để đổi thứ tự. YouTube Music Direct là nguồn dự phòng cuối cùng.")
                    }
                    Button("Khôi phục chọn chất lượng tự động") {
                        store.updateSettings { $0.preferredSourceOrder = [] }
                    }
                    .disabled(store.settings.preferredSourceOrder.isEmpty)
                }
                .environment(\.editMode, .constant(.active))
                .navigationTitle("Thứ tự nguồn phát")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Xong") { showSourceOrder = false }
                    }
                }
            }
            .appSheetBackground()
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: .bold))
            .foregroundColor(store.accentColor)
            .padding(.top, 4)
    }

    private func toggleTile(_ title: String, _ subtitle: String, isOn: Bool, accent: Color, onChange: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: onChange)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundColor(.white)
                Text(subtitle).font(.system(size: 12)).foregroundColor(AppColors.textSecondary)
            }
        }
        .tint(accent)
        .padding(14)
        .playerGlass(cornerRadius: 14)
    }

    private func choiceTile(title: String, subtitle: String, selected: Bool, accent: Color, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundColor(.white)
                    Text(subtitle).font(.system(size: 12)).foregroundColor(AppColors.textSecondary)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(selected ? accent : AppColors.textMuted)
                    .font(.system(size: 20))
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(selected ? accent.opacity(0.14) : Color.white.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(selected ? accent.opacity(0.5) : Color.clear, lineWidth: 1))
            )
        }
        .buttonStyle(.plain)
    }
}

struct LoginWebSheet: View {
    let platform: PlatformMode
    let onComplete: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var failure: String?
    @State private var retry = 0

    var body: some View {
        let isSpotify = platform == .SPOTIFY
        let url = isSpotify
            ? URL(string: "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F")!
            : URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F")!

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                PlaylistIconButton(icon: "xmark", title: "Đóng") { dismiss() }
                Text(isSpotify ? "Đăng nhập Spotify" : "Đăng nhập YouTube Music")
                    .font(.headline).lineLimit(1)
                Spacer()
                if loading { ProgressView().accessibilityLabel("Đang tải trang đăng nhập") }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if let failure {
                ErrorBannerView(message: failure) {
                    loading = true
                    self.failure = nil
                    retry += 1
                }
                .padding(.horizontal, 12)
            }

            LoginWKWebView(url: url, platform: platform, retry: retry, onTokenFound: onComplete) {
                loading = $0
                failure = $1
            }
        }
        .background(Color(hex: 0x0A0B0E).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

private struct LoginWKWebView: UIViewRepresentable {
    let url: URL
    let platform: PlatformMode
    let retry: Int
    let onTokenFound: (String) -> Void
    let onStatus: (Bool, String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(platform: platform, onTokenFound: onTokenFound, onStatus: onStatus)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.isOpaque = false
        context.coordinator.observe(view.configuration.websiteDataStore.httpCookieStore)
        view.load(URLRequest(url: url, timeoutInterval: 15))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.lastRetry != retry else { return }
        context.coordinator.lastRetry = retry
        view.load(URLRequest(url: url, timeoutInterval: 15))
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
        let platform: PlatformMode
        let onTokenFound: (String) -> Void
        let onStatus: (Bool, String?) -> Void
        var lastRetry = 0
        private var store: WKHTTPCookieStore?
        private var checking = false
        private var checkAgain = false
        private var delivered = false

        init(platform: PlatformMode, onTokenFound: @escaping (String) -> Void,
             onStatus: @escaping (Bool, String?) -> Void) {
            self.platform = platform
            self.onTokenFound = onTokenFound
            self.onStatus = onStatus
        }

        func observe(_ store: WKHTTPCookieStore) {
            self.store = store
            store.add(self)
        }

        func stop() {
            store?.remove(self)
            store = nil
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { readSession() }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            readSession()
            guard !delivered else {
                decisionHandler(.cancel)
                return
            }
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
                // Chặn mở app ngoài (spotify://, youtubemusic://, youtube://, itms-apps://, intent://...)
                decisionHandler(.cancel)
                return
            }
            // _WKNavigationActionPolicyAllowWithoutTryingAppLink (rawValue = 3):
            // Cho phép tải trong WKWebView nhưng chặn iOS Universal Links tự đẩy sang app Spotify / YouTube Music.
            let allowInWebViewOnly = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow
            decisionHandler(allowInWebViewOnly)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            if !delivered { onStatus(true, nil) }
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            readSession()
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            readSession()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !delivered { onStatus(false, nil) }
            readSession()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            if navigationAction.targetFrame == nil, scheme == "https" || scheme == "http" {
                webView.load(navigationAction.request)
            }
            return nil
        }

        private func report(_ error: Error) {
            let failure = error as NSError
            let ignoredCancel = (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled)
                || (failure.domain == "WebKitErrorDomain" && failure.code == 102)
            guard !delivered, !ignoredCancel else { return }
            onStatus(false, "Không tải được trang đăng nhập. Vui lòng thử lại.")
        }

        private func readSession() {
            guard !delivered, let store else { return }
            if checking {
                checkAgain = true
                return
            }
            checking = true
            store.getAllCookies { [weak self] cookies in
                guard let self, self.store != nil, !self.delivered else { return }
                self.checking = false
                if let credential = self.credential(in: cookies) {
                    self.delivered = true
                    self.stop()
                    self.onTokenFound(credential)
                } else if self.checkAgain {
                    self.checkAgain = false
                    self.readSession()
                }
            }
        }

        private func credential(in cookies: [HTTPCookie]) -> String? {
            let available = cookies.filter { $0.expiresDate.map { $0 > .now } ?? true }
            func belongs(_ cookie: HTTPCookie, to domain: String) -> Bool {
                let host = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
            if platform == .SPOTIFY {
                return available.first { $0.name == "sp_dc" && belongs($0, to: "spotify.com") && !$0.value.isEmpty }?.value
            }
            let google = available.filter { belongs($0, to: "youtube.com") || belongs($0, to: "google.com") }
            guard google.contains(where: { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" }) else { return nil }
            return google.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
    }
}

struct NctLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var connected: Bool
    @State private var account = ""
    @State private var password = ""
    @State private var busy = false
    @State private var failed = false
    private let gold = Color(red: 0.95, green: 0.81, blue: 0.53)
    @State private var phone = true
    @State private var consent = false
    @State private var showRegister = false
    private let cream = Color(red: 0.98, green: 0.91, blue: 0.72)
    private let muted = Color(red: 0.8, green: 0.75, blue: 0.68)
    private let ink = Color(red: 0.11, green: 0.1, blue: 0.09)

    private var username: String {
        if !phone { return account.trimmingCharacters(in: .whitespacesAndNewlines) }
        var number = account.filter { !$0.isWhitespace && !"-().".contains($0) }
        if number.hasPrefix("+84") { number.removeFirst(3) }
        else if number.count >= 11 && number.hasPrefix("84") { number.removeFirst(2) }
        if number.count == 10 && number.hasPrefix("0") { number.removeFirst() }
        guard number.count == 9, number.utf8.allSatisfy({ (48...57).contains($0) }) else { return "" }
        return "+84" + number
    }

    private var valid: Bool { consent && !username.isEmpty && !password.isEmpty && !busy }

    private func tab(_ title: String, isPhone: Bool) -> some View {
        Button {
            phone = isPhone
            failed = false
        } label: {
            Text(title).font(.subheadline.weight(.semibold)).minimumScaleFactor(0.8).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 42)
                .foregroundStyle(phone == isPhone ? ink : muted)
                .background(phone == isPhone ? cream : Color.clear, in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(phone == isPhone ? .isSelected : [])
    }

    private func field<Content: View>(_ symbol: String, prefix: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(muted).frame(width: 18)
            if prefix { Text("+84").fontWeight(.semibold) }
            Rectangle().fill(gold.opacity(0.35)).frame(width: 1, height: 22)
            content()
        }
        .padding(.horizontal, 18).frame(minHeight: 56)
        .background(ink, in: RoundedRectangle(cornerRadius: 17))
        .overlay(RoundedRectangle(cornerRadius: 17).stroke(gold.opacity(0.18)))
    }

    private func submit() {
        guard valid else { return }
        let id = username
        busy = true
        failed = false
        Task {
            defer { password = ""; busy = false }
            do {
                connected = try await MySpoti.nctLogin(account: id, password: password)
                if connected { dismiss() } else { failed = true }
            } catch { failed = true }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 18) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left").font(.title3.bold()).frame(width: 32, height: 44)
                    }.accessibilityLabel("Quay lại")
                    Text("Đăng nhập bằng mật khẩu").font(.title2.bold()).minimumScaleFactor(0.8)
                }
                Text("Spotube dùng tiện ích NCT Flow để đăng nhập bằng số điện thoại, email hoặc tên đăng nhập NhacCuaTui.")
                    .font(.subheadline).foregroundStyle(muted)
                HStack(spacing: 0) {
                    tab("SĐT", isPhone: true)
                    tab("Email / tên đăng nhập", isPhone: false)
                }
                .padding(3).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(gold.opacity(0.3)))
                field("person.fill", prefix: phone) {
                    TextField(phone ? "Số điện thoại" : "Email hoặc tên đăng nhập", text: $account)
                        .keyboardType(phone ? .phonePad : .emailAddress)
                        .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .id(phone)
                }
                field("lock.fill") {
                    SecureField("Mật khẩu NCT", text: $password).textContentType(.password)
                        .submitLabel(.go).onSubmit(submit)
                }
                if phone && !account.isEmpty && username.isEmpty {
                    Text("Nhập 9 chữ số sau +84.").font(.footnote).foregroundStyle(muted)
                } else if failed {
                    Text("Kiểm tra tài khoản, kết nối và phiên bản NCT Flow.").font(.footnote).foregroundStyle(.orange)
                }
                Button(action: submit) {
                    Text(busy ? "Đang kết nối…" : "Đăng nhập").bold()
                        .frame(maxWidth: .infinity, minHeight: 56).foregroundStyle(ink)
                        .background(LinearGradient(colors: [cream, Color(red: 0.78, green: 0.6, blue: 0.25)],
                            startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                }.disabled(!valid).opacity(valid ? 1 : 0.62)
                HStack {
                    Button { showRegister = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "person.badge.plus")
                                .font(.subheadline.weight(.semibold))
                            Text("Đăng ký tài khoản NCT")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(gold)
                        .frame(minHeight: 36)
                    }
                    Spacer()
                    Link("Quên mật khẩu", destination: URL(string: "https://mid.nhaccuatui.com/quen-mat-khau")!)
                        .font(.subheadline).foregroundStyle(muted)
                }
                HStack(spacing: 10) {
                    Button { consent.toggle() } label: {
                        Image(systemName: consent ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(gold).frame(width: 32, height: 44)
                    }.accessibilityLabel("Đồng ý với các chính sách của NCT")
                        .accessibilityValue(consent ? "Đã chọn" : "Chưa chọn")
                    Text("Tôi đã đọc, hiểu rõ và tự nguyện đồng ý với các điều khoản về việc thu thập, xử lý dữ liệu cá nhân, quyền và nghĩa vụ được quy định trong [Chính sách quyền riêng tư](https://www.nhaccuatui.com/privacy-policy) và [Điều khoản sử dụng](https://www.nhaccuatui.com/terms-of-use), cũng như các chính sách khác do NCT ban hành")
                        .font(.footnote).foregroundStyle(muted)
                }
            }
            .buttonStyle(.plain).padding(24).disabled(busy)
        }
        .tint(gold).preferredColorScheme(.dark).interactiveDismissDisabled(busy)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.135, blue: 0.12), Color(white: 0.07)],
            startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .sheet(isPresented: $showRegister) {
            NctRegisterSheet()
        }
    }
}

/// In-app NhacCuaTui registration sheet styled with NCT's warm espresso-gold palette
private struct NctRegisterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var failure: String?
    @State private var retry = 0

    private let gold = Color(red: 0.95, green: 0.81, blue: 0.53)
    private let registerURL = URL(string: "https://mid.nhaccuatui.com/dang-ky")!

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đóng")

                NctLogoBadge(size: 26)

                Text("Đăng ký tài khoản NCT")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer()

                if loading {
                    ProgressView()
                        .tint(gold)
                        .accessibilityLabel("Đang tải trang đăng ký")
                } else {
                    Button {
                        loading = true
                        failure = nil
                        retry += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(gold)
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tải lại")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if let failure {
                ErrorBannerView(message: failure) {
                    loading = true
                    self.failure = nil
                    retry += 1
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            NctRegisterWKWebView(url: registerURL, retry: retry) { isLoading, err in
                loading = isLoading
                failure = err
            }
        }
        .background(
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.135, blue: 0.12), Color(white: 0.07)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .preferredColorScheme(.dark)
        .presentationDragIndicator(.visible)
    }
}

private struct NctRegisterWKWebView: UIViewRepresentable {
    let url: URL
    let retry: Int
    let onStatus: (Bool, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onStatus: onStatus) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.load(URLRequest(url: url, timeoutInterval: 20))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.lastRetry != retry else { return }
        context.coordinator.lastRetry = retry
        view.load(URLRequest(url: url, timeoutInterval: 20))
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onStatus: (Bool, String?) -> Void
        var lastRetry = 0

        init(onStatus: @escaping (Bool, String?) -> Void) {
            self.onStatus = onStatus
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
                decisionHandler(.cancel)
                return
            }
            let allowInWebViewOnly = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow
            decisionHandler(allowInWebViewOnly)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            onStatus(true, nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onStatus(false, nil)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            if navigationAction.targetFrame == nil, scheme == "https" || scheme == "http" {
                webView.load(navigationAction.request)
            }
            return nil
        }

        private func report(_ error: Error) {
            let failure = error as NSError
            let ignored = (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled)
                || (failure.domain == "WebKitErrorDomain" && failure.code == 102)
            guard !ignored else { return }
            onStatus(false, "Không tải được trang đăng ký NCT. Vui lòng thử lại.")
        }
    }
}

private struct AccountLoginTarget: Identifiable {
    let mode: PlatformMode
    var id: String { mode.rawValue }
}

/// Full-screen Account Hub page (YouTube Music full-page layout + Spotify button styling + 3 brand login buttons)
struct AccountHubView: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var loginTarget: AccountLoginTarget?
    @State private var showNctLogin = false
    @State private var nctConnected = false
    @State private var nctBusy = false
    @State private var nctError = false
    @State private var showListeningStats = false
    @State private var showUnifiedRecent = false
    @State private var appeared = false

    private var connectedCount: Int {
        (store.spotifySignedIn ? 1 : 0)
            + (store.ytmSignedIn ? 1 : 0)
            + (nctConnected ? 1 : 0)
    }

    var body: some View {
        let accent = store.platform == .SPOTIFY ? AppColors.spotifyGreen : AppColors.ytmAccent

        VStack(spacing: 0) {
            // YouTube Music style top bar: X close button + "Tài khoản"
            HStack(spacing: 14) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đóng")

                Text("Tài khoản")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundColor(.white)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 10)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    // Spotify-style profile summary card
                    VStack(spacing: 0) {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(accent)
                                    .frame(width: 50, height: 50)
                                Image(systemName: "person.fill")
                                    .font(.system(size: 22, weight: .bold))
                                    .foregroundColor(store.platform == .SPOTIFY ? .black : .white)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Tài khoản của bạn")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundColor(.white)
                                Text("Đã kết nối \(connectedCount)/3 dịch vụ nhạc")
                                    .font(.system(size: 13))
                                    .foregroundColor(AppColors.textSecondary)
                            }
                            Spacer()
                        }
                        .padding(16)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
                    .opacity(appeared || reduceMotion ? 1 : 0)
                    .offset(y: appeared || reduceMotion ? 0 : 10)
                    .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: appeared)

                    // 3 Brand-styled service login / status buttons
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Dịch vụ liên kết")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(AppColors.textSecondary)
                            .padding(.leading, 4)

                        serviceButton(
                            name: "Spotify",
                            loginTitle: "Đăng nhập Spotify",
                            connectedSubtitle: "Đã đồng bộ thư viện & playlist",
                            brandColor: AppColors.spotifyGreen,
                            foregroundOnBrand: .black,
                            signedIn: store.spotifySignedIn,
                            logo: { PlatformLogoBadge(platform: .SPOTIFY, size: 32) },
                            onSignIn: { loginTarget = AccountLoginTarget(mode: .SPOTIFY) },
                            onSignOut: { store.signOutSpotify() }
                        )

                        serviceButton(
                            name: "YouTube Music",
                            loginTitle: "Đăng nhập YouTube Music",
                            connectedSubtitle: "Đã đồng bộ Trang chủ & Thư viện",
                            brandColor: AppColors.ytmAccent,
                            foregroundOnBrand: .white,
                            signedIn: store.ytmSignedIn,
                            logo: { PlatformLogoBadge(platform: .YOUTUBE, size: 32) },
                            onSignIn: { loginTarget = AccountLoginTarget(mode: .YOUTUBE) },
                            onSignOut: { store.signOutGoogle() }
                        )

                        serviceButton(
                            name: "NCT Flow",
                            loginTitle: "Đăng nhập NCT",
                            connectedSubtitle: "Đã đăng nhập · NhacCuaTui",
                            brandColor: AppColors.nctGold,
                            brandGradient: LinearGradient(
                                colors: [AppColors.nctCream, AppColors.nctBronze],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            foregroundOnBrand: AppColors.nctInk,
                            signedIn: nctConnected,
                            busy: nctBusy,
                            logo: { NctLogoBadge(size: 32) },
                            onSignIn: {
                                nctError = false
                                showNctLogin = true
                            },
                            onSignOut: {
                                nctBusy = true
                                Task {
                                    defer { nctBusy = false }
                                    do {
                                        try await MySpoti.nctLogout()
                                        nctConnected = false
                                        nctError = false
                                    } catch {
                                        nctError = true
                                    }
                                }
                            }
                        )

                        if nctError {
                            Text("Không thể đăng xuất NCT. Vui lòng thử lại.")
                                .font(.system(size: 12.5))
                                .foregroundColor(.red)
                                .padding(.leading, 4)
                        }
                    }
                    .opacity(appeared || reduceMotion ? 1 : 0)
                    .offset(y: appeared || reduceMotion ? 0 : 12)
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86).delay(0.04), value: appeared)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: store.spotifySignedIn)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: store.ytmSignedIn)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: nctConnected)

                    Divider()
                        .overlay(Color.white.opacity(0.10))
                        .padding(.vertical, 2)

                    // Spotify-style menu rows (Số liệu hoạt động nghe & Gần đây)
                    VStack(spacing: 4) {
                        spotifyMenuRow(
                            icon: "chart.line.uptrend.xyaxis",
                            title: "Số liệu hoạt động nghe"
                        ) {
                            showListeningStats = true
                        }

                        spotifyMenuRow(
                            icon: "clock.arrow.circlepath",
                            title: "Gần đây"
                        ) {
                            showUnifiedRecent = true
                        }
                    }
                    .opacity(appeared || reduceMotion ? 1 : 0)
                    .offset(y: appeared || reduceMotion ? 0 : 14)
                    .animation(reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.88).delay(0.08), value: appeared)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
        }
        .background(Color(hex: 0x0E1014).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { appeared = true }
        .task {
            nctConnected = (try? await MySpoti.nctStatus()) ?? false
            await store.syncUnifiedListeningActivity()
        }
        .fullScreenCover(isPresented: $showListeningStats) {
            ListeningStatsView(store: store) {
                showListeningStats = false
                dismiss()
            }
        }
        .fullScreenCover(isPresented: $showUnifiedRecent) {
            UnifiedRecentActivityView(store: store)
        }
        .sheet(item: $loginTarget) { target in
            LoginWebSheet(platform: target.mode) { token in
                if target.mode == .SPOTIFY {
                    store.onSpotifySignedIn(spDc: token)
                } else {
                    store.onGoogleSignedIn(cookie: token)
                }
                loginTarget = nil
            }
        }
        .sheet(isPresented: $showNctLogin) {
            NctLoginSheet(connected: $nctConnected)
                .presentationDetents([.fraction(0.74), .large])
                .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func serviceButton<Logo: View>(
        name: String,
        loginTitle: String,
        connectedSubtitle: String,
        brandColor: Color,
        brandGradient: LinearGradient? = nil,
        foregroundOnBrand: Color,
        signedIn: Bool,
        busy: Bool = false,
        @ViewBuilder logo: () -> Logo,
        onSignIn: @escaping () -> Void,
        onSignOut: @escaping () -> Void
    ) -> some View {
        if signedIn {
            HStack(spacing: 12) {
                logo()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(name)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                        Text("Đã kết nối")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(brandColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(brandColor.opacity(0.18)))
                    }
                    Text(connectedSubtitle)
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(action: onSignOut) {
                    Text(busy ? "…" : "Đăng xuất")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(brandColor.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(brandColor.opacity(0.35), lineWidth: 1)
                    )
            )
        } else {
            Button(action: onSignIn) {
                HStack(spacing: 12) {
                    logo()
                        .overlay(
                            Circle().stroke(Color.white.opacity(0.28), lineWidth: 1)
                        )
                    Text(loginTitle)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(foregroundOnBrand)
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(foregroundOnBrand.opacity(0.85))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .background {
                    if let brandGradient {
                        Capsule(style: .continuous).fill(brandGradient)
                    } else {
                        Capsule(style: .continuous).fill(brandColor)
                    }
                }
            }
            .buttonStyle(TactileCardButtonStyle())
            .disabled(busy)
        }
    }

    private func spotifyMenuRow(
        icon: String,
        title: String,
        badge: String? = nil,
        trailingIcon: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundColor(.white)
                    .frame(width: 28, alignment: .center)
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white)
                Spacer()
                if let badge {
                    Text(badge)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                if let trailingIcon {
                    Image(systemName: trailingIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                }
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileCardButtonStyle())
    }
}

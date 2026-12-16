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

private let SETTINGS_CATEGORIES: [SettingsCategory] = [
    SettingsCategory(id: "playback", group: "Nghe nhạc", title: "Phát nhạc & Chất lượng", subtitle: "Auto Lossless FLAC, tốc độ phát, tự động phát, hẹn giờ", keywords: "lossless quality speed autoplay sleep ab loop", systemIcon: "play.circle.fill"),
    SettingsCategory(id: "sound", group: "Nghe nhạc", title: "Âm thanh & Equalizer", subtitle: "EQ 5 băng tần, Bass Boost, chuẩn hoá âm lượng", keywords: "sound eq equalizer bass normalize volume", systemIcon: "waveform.path"),
    SettingsCategory(id: "lyrics", group: "Nghe nhạc", title: "Lời bài hát (Karaoke)", subtitle: "Cỡ chữ, word-sync, glow, mờ chiều sâu, độ trễ, dịch tự động", keywords: "lyrics karaoke glow blur wave translation offset font", systemIcon: "text.bubble.fill"),
    SettingsCategory(id: "themes", group: "Giao diện", title: "Chủ đề & Đổi màu động", subtitle: "Đổi màu theo ảnh bìa, nền Mesh Kawarp, 6 preset", keywords: "theme color dynamic kawarp amoled mesh", systemIcon: "paintpalette.fill"),
    SettingsCategory(id: "appearance", group: "Giao diện", title: "Hiển thị & Biểu tượng", subtitle: "Badge chất lượng, giữ sáng màn hình, icon Warp", keywords: "appearance keep screen icon warp badge", systemIcon: "slider.horizontal.3"),
    SettingsCategory(id: "accounts", group: "Tài khoản & Nguồn", title: "Tài khoản & Nguồn nhạc", subtitle: "Google YT Music, Spotify, Qobuz 24-bit, Monochrome, NetEase", keywords: "account login google spotify qobuz monochrome netease jiosaavn", systemIcon: "person.crop.circle.fill"),
    SettingsCategory(id: "myspoti", group: "Tài khoản & Nguồn", title: "Kho MySpoti", subtitle: "Thêm kho và quản lý extension nguồn phát", keywords: "myspoti extension plugin repo", systemIcon: "puzzlepiece.extension"),
    SettingsCategory(id: "app", group: "Ứng dụng", title: "Tải xuống, Bộ nhớ & Thông tin", subtitle: "Nhạc offline, xoá cache, lịch sử, phiên bản 0.4.5", keywords: "downloads storage cache history clear about version", systemIcon: "internaldrive.fill")
]

struct SettingsScreen: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
            SettingsDetailView(section: sec, store: store)
        } else {
            let q = store.settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let filtered = q.isEmpty ? SETTINGS_CATEGORIES : SETTINGS_CATEGORIES.filter {
                $0.title.lowercased().contains(q)
                    || $0.subtitle.lowercased().contains(q)
                    || $0.keywords.lowercased().contains(q)
            }
            let groups = ["Nghe nhạc", "Giao diện", "Tài khoản & Nguồn", "Ứng dụng"]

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
                                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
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
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))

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
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))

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
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))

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
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))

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
                        if #available(iOS 26, *) {
                            toggleTile(
                                "Liquid Glass cho thanh điều hướng",
                                "Áp dụng cho thanh điều hướng và trình phát thu gọn",
                                isOn: s.navigationLiquidGlass,
                                accent: accent
                            ) { enabled in
                                store.updateSettings { $0.navigationLiquidGlass = enabled }
                            }
                        }
                        toggleTile("Hiện badge chất lượng trên Mini-Player", "Hiển thị FLAC 24b / HQ 320k / AAC", isOn: s.showQualityBadge, accent: accent) { v in
                            store.updateSettings { $0.showQualityBadge = v }
                        }
                        toggleTile("Giữ màn hình sáng khi xem Lời", "Không tắt màn hình lúc mở tab Lời bài hát", isOn: s.keepScreenOnLyrics, accent: accent) { v in
                            store.updateSettings { $0.keepScreenOnLyrics = v }
                        }

                    case "accounts":
                        sectionLabel("Tài khoản đồng bộ (Không bắt buộc)")
                        accountTile(
                            name: "YouTube Music",
                            subtitle: store.ytmSignedIn ? "Đã đăng nhập — đồng bộ Trang chủ & Thư viện" : "Đang dùng chế độ Khách (vẫn nghe nhạc bình thường)",
                            signedIn: store.ytmSignedIn,
                            accent: AppColors.ytmAccent,
                            onSignIn: { store.openLogin(.YOUTUBE) },
                            onSignOut: { store.signOutGoogle() }
                        )
                        accountTile(
                            name: "Spotify",
                            subtitle: store.spotifySignedIn ? "Đã đăng nhập — đồng bộ Playlist & Bài hát đã thích" : "Đang dùng chế độ Khách (vẫn nghe nhạc bình thường)",
                            signedIn: store.spotifySignedIn,
                            accent: AppColors.spotifyGreen,
                            onSignIn: { store.openLogin(.SPOTIFY) },
                            onSignOut: { store.signOutSpotify() }
                        )

                        sectionLabel("Nguồn phát Lossless / HQ")
                        toggleTile("Qobuz Hi-Res (24-bit / 96kHz FLAC)", "Nguồn Hi-Res ưu tiên hàng đầu như PC", isOn: s.sourceQobuzHiRes, accent: accent) { v in store.updateSettings { $0.sourceQobuzHiRes = v } }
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
                                Image(systemName: "arrow.down.circle.fill").foregroundColor(AppColors.spotifyGreen)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Nhạc đã tải offline").fontWeight(.semibold).foregroundColor(.white)
                                    Text("\(store.downloadedTracks.count) bài đã lưu trong máy")
                                        .font(.system(size: 12)).foregroundColor(AppColors.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundColor(AppColors.textSecondary)
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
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
                            Text("Spotube iOS v0.4.5").fontWeight(.bold).foregroundColor(.white)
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
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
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

    private func accountTile(name: String, subtitle: String, signedIn: Bool, accent: Color, onSignIn: @escaping () -> Void, onSignOut: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                Text(subtitle).font(.system(size: 12)).foregroundColor(AppColors.textSecondary)
            }
            Spacer()
            Button(signedIn ? "Đăng xuất" : "Đăng nhập") {
                if signedIn { onSignOut() } else { onSignIn() }
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(signedIn ? .white : .black)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Capsule().fill(signedIn ? Color.white.opacity(0.16) : accent))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
    }
}

struct LoginWebSheet: View {
    let platform: PlatformMode
    let onComplete: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var showManualBar: Bool = false
    @State private var manualText: String = ""
    @State private var pollTrigger: Int = 0

    var body: some View {
        let isSp = platform == .SPOTIFY
        let accent = isSp ? AppColors.spotifyGreen : AppColors.ytmAccent
        let startUrl = isSp
            ? URL(string: "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F")!
            : URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F")!

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(isSp ? "Đăng nhập Spotify" : "Đăng nhập YouTube Music")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text("Cookie chỉ lưu cục bộ trên iPhone của bạn")
                        .font(.system(size: 11.5))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Cookie") { showManualBar.toggle() }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                Button("Xong") { pollTrigger += 1 }
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(accent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(hex: 0x13151B))

            if showManualBar {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $manualText,
                        prompt: Text(isSp ? "Dán giá trị sp_dc..." : "Dán chuỗi cookie Google...").foregroundColor(AppColors.textMuted)
                    )
                    .font(.system(size: 13))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0x1E222D)))

                    Button("Lưu") {
                        let raw = manualText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let token = isSp
                            ? raw.replacingOccurrences(of: "sp_dc=", with: "").components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            : raw
                        if !token.isEmpty {
                            onComplete(token)
                            dismiss()
                        }
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(isSp ? .black : .white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10).fill(accent))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(hex: 0x151820))
            }

            LoginWKWebView(
                url: startUrl,
                platform: platform,
                pollTrigger: pollTrigger
            ) { token in
                onComplete(token)
                dismiss()
            }
        }
        .background(Color(hex: 0x0A0B0E).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

private struct LoginWKWebView: UIViewRepresentable {
    let url: URL
    let platform: PlatformMode
    let pollTrigger: Int
    let onTokenFound: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(platform: platform, onTokenFound: onTokenFound)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
        wv.navigationDelegate = context.coordinator
        wv.isOpaque = false
        wv.backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0)
        wv.load(URLRequest(url: url))
        context.coordinator.startPolling(webView: wv)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastPollTrigger != pollTrigger {
            context.coordinator.lastPollTrigger = pollTrigger
            context.coordinator.checkCookies(on: uiView)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let platform: PlatformMode
        let onTokenFound: (String) -> Void
        var lastPollTrigger: Int = 0
        private var timer: Timer?
        private var delivered = false

        init(platform: PlatformMode, onTokenFound: @escaping (String) -> Void) {
            self.platform = platform
            self.onTokenFound = onTokenFound
        }

        func startPolling(webView: WKWebView) {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak webView] _ in
                guard let self, let wv = webView else { return }
                self.checkCookies(on: wv)
            }
        }

        func stopPolling() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies(on: webView)
        }

        func checkCookies(on webView: WKWebView) {
            guard !delivered else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.delivered else { return }
                if self.platform == .SPOTIFY {
                    if let spDc = cookies.first(where: { $0.name == "sp_dc" && $0.domain.contains("spotify") && $0.value.count > 10 })?.value {
                        self.delivered = true
                        self.stopPolling()
                        DispatchQueue.main.async { self.onTokenFound(spDc) }
                    }
                } else {
                    let ytCookies = cookies.filter { $0.domain.contains("youtube") || $0.domain.contains("google") }
                    let hasAuth = ytCookies.contains { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" }
                    if hasAuth {
                        let header = ytCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                        self.delivered = true
                        self.stopPolling()
                        DispatchQueue.main.async { self.onTokenFound(header) }
                    }
                }
            }
        }
    }
}

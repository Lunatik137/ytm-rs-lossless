import SwiftUI
import UIKit

struct NowPlayingView: View {
    @ObservedObject var store: PlayerStore
    let onDismissDrag: (CGFloat?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var navigationSelection
    @State private var innerTab: NowPlayingInnerTab = .PLAYER
    @State private var draggingFraction: Double? = nil
    @State private var showSleepSheet: Bool = false
    @State private var playerScrollAtTop = true
    @GestureState private var swipeActive = false
    @State private var swipeAxis: PlayerDragAxis?
    @State private var pageDragOffset: CGFloat = 0

    var body: some View {
        let track = store.currentTrack
        let s = store.settings
        let mixP = store.isMixing ? store.mixProgress.map { min(max($0, 0), 1) } : nil
        let activePalette = blendedPalette(from: store.previousTrackPalette, to: store.artworkPalette, progress: mixP)
        let accent = activePalette.accent

        ZStack {
            if s.themePreset == .AMOLED && !s.kawarpMesh {
                Color.black.ignoresSafeArea()
            } else {
                KawarpMeshBackground(palette: activePalette, animate: s.kawarpMesh && !reduceMotion)
            }

            VStack(spacing: 0) {
                headerBar(track: track, accent: accent)
                    .contentShape(Rectangle())
                    .simultaneousGesture(playerSwipe())

                playerPages(track: track, palette: activePalette)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        bottomTabs(palette: activePalette)
                    }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: swipeActive) { active in
            if !active {
                Task { @MainActor in
                    if !swipeActive && swipeAxis != nil { finishSwipe() }
                }
            }
        }
        .onChange(of: innerTab) { newTab in
            UIApplication.shared.isIdleTimerDisabled = (newTab == .LYRICS && store.settings.keepScreenOnLyrics)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(isPresented: $store.sourceSheetOpen) {
            SourceSwitcherSheet(store: store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSleepSheet) {
            sleepTimerSheet(accent: accent)
                .presentationDetents([.height(340)])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $store.detailTrack) { dTrack in
            TrackDetailSheet(store: store, track: dTrack)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func playerPages(track: TrackItem?, palette: ArtworkPalette) -> some View {
        GeometryReader { bounds in
            let tabs = NowPlayingInnerTab.allCases
            let selected = tabs.firstIndex(of: innerTab) ?? 0
            ZStack {
                ForEach(tabs.indices, id: \.self) { index in
                    let visible = index == selected
                    playerPage(tabs[index], track: track, palette: palette)
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .offset(x: reduceMotion ? 0 : CGFloat(index - selected) * bounds.size.width + pageDragOffset)
                        .opacity(reduceMotion && !visible ? 0 : 1)
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                }
            }
            .clipped()
        }
    }

    @ViewBuilder
    private func playerPage(_ tab: NowPlayingInnerTab, track: TrackItem?, palette: ArtworkPalette) -> some View {
        switch tab {
        case .PLAYER: playerBody(track: track, palette: palette)
        case .UP_NEXT: upNextBody(accent: palette.accent)
        case .LYRICS: KaraokeLyricsView(store: store, followsPlayback: innerTab == .LYRICS)
        }
    }

    private func playerSwipe(fromArtwork: Bool = false) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .named("playerPresentation"))
            .updating($swipeActive) { _, active, _ in active = true }
            .onChanged { swipe in
                let drag = swipe.translation
                if swipeAxis == nil {
                    guard !fromArtwork || (playerScrollAtTop && (drag.height > 0 || abs(drag.width) > abs(drag.height))) else {
                        return
                    }
                    swipeAxis = PlayerDragAxis(drag)
                }
                switch swipeAxis {
                case .vertical:
                    onDismissDrag(max(drag.height, 0))
                case .horizontal:
                    let atEnd = (innerTab == .PLAYER && drag.width > 0)
                        || (innerTab == .LYRICS && drag.width < 0)
                    let distance = drag.width * (atEnd ? 0.18 : 0.75)
                    pageDragOffset = min(max(distance, -160), 160)
                case nil:
                    break
                }
            }
            .onEnded { swipe in
                defer { finishSwipe() }
                let drag = swipe.translation
                if swipeAxis == .vertical {
                    if drag.height > 100 || (drag.height > 25 && swipe.predictedEndTranslation.height > 145) {
                        store.nowPlayingOpen = false
                    }
                    return
                }
                let pages = NowPlayingInnerTab.allCases
                guard swipeAxis == .horizontal, abs(drag.width) > 48,
                      let current = pages.firstIndex(of: innerTab) else { return }
                let next = current + (drag.width < 0 ? 1 : -1)
                if pages.indices.contains(next) { openPlayerTab(pages[next]) }
            }
    }

    private func finishSwipe() {
        if swipeAxis == .vertical && store.nowPlayingOpen { onDismissDrag(nil) }
        swipeAxis = nil
        if pageDragOffset != 0 {
            withAnimation(reduceMotion ? nil : .spring(response: 0.29, dampingFraction: 0.95)) {
                pageDragOffset = 0
            }
        }
    }

    private func headerBar(track: TrackItem?, accent: Color) -> some View {
        HStack(spacing: 8) {
            Button {
                store.nowPlayingOpen = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
            }

            Spacer()

            Button {
                store.probeCurrentTrackSources(force: false)
                store.sourceSheetOpen = true
            } label: {
                HStack(spacing: 6) {
                    Text(pillLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .foregroundColor(.white)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.14)))
            }

            Spacer()

            if let t = track {
                HStack(spacing: 4) {
                    Button {
                        store.probeCurrentTrackSources(force: false)
                        store.detailTrack = t
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 19))
                            .foregroundColor(.white.opacity(0.9))
                            .frame(width: 34, height: 34)
                    }
                    CircularDownloadButton(
                        isDownloaded: store.downloadedTracks.contains { $0.id == t.id },
                        progress: store.downloadProgress[t.id],
                        accent: accent,
                        size: 36
                    ) {
                        store.downloadTrack(t)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var pillLabel: String {
        if store.isResolving { return "Đang dò nguồn..." }
        if !store.qualityBadge.isEmpty && !store.sourceLabel.isEmpty {
            return "\(store.qualityBadge) · \(store.sourceLabel)"
        }
        if !store.qualityBadge.isEmpty { return store.qualityBadge }
        return "Chọn nguồn phát"
    }

    @ViewBuilder
    private func playerBody(track: TrackItem?, palette: ArtworkPalette) -> some View {
        let accent = palette.accent
        let mixP = store.isMixing ? store.mixProgress.map { min(max($0, 0), 1) } : nil
        ScrollView(showsIndicators: false) {
            VStack(spacing: 18) {
                ZStack {
                    AsyncArtworkView(urlString: track?.artworkURL, cornerRadius: 20, fallbackURLString: track?.youtubeThumbnailURL)
                    if let p = mixP, let prevThumb = store.previousTrackThumb, !prevThumb.isEmpty {
                        let fadeOut = Double(max(min(cos(p * Float.pi / 2.0), 1.0), 0.0))
                        if fadeOut > 0.01 {
                            AsyncArtworkView(urlString: prevThumb, cornerRadius: 20, fallbackIcon: "music.note")
                                .opacity(fadeOut)
                        }
                    }
                }
                .frame(maxWidth: 330)
                .aspectRatio(1, contentMode: .fit)
                .contentShape(Rectangle())
                .simultaneousGesture(playerSwipe(fromArtwork: true))
                .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                .padding(.top, 14)
                .padding(.horizontal, 28)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: PlayerScrollTopKey.self,
                                               value: geometry.frame(in: .named("playerScroll")).minY >= -4)
                    }
                }

                if let t = track {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t.title)
                                .font(.system(size: 22, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(2)
                            Text(t.artist)
                                .font(.system(size: 15))
                                .foregroundColor(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            store.toggleLike(t)
                        } label: {
                            let liked = store.likedIds.contains(t.id)
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: 22))
                                .foregroundColor(liked ? accent : .white.opacity(0.85))
                                .frame(width: 40, height: 40)
                        }
                    }
                    .padding(.horizontal, 24)
                }

                // Scrubber + Time labels
                VStack(spacing: 6) {
                    let dur = max(store.durationMs, 1)
                    let liveFrac = Double(store.positionMs) / Double(dur)
                    let shownFrac = draggingFraction ?? min(max(liveFrac, 0), 1)
                    Slider(
                        value: Binding(
                            get: { shownFrac },
                            set: { draggingFraction = $0 }
                        ),
                        in: 0...1,
                        onEditingChanged: { editing in
                            if !editing, let val = draggingFraction {
                                store.seekToFraction(Float(val))
                                draggingFraction = nil
                            }
                        }
                    )
                    .tint(mixP != nil ? accent : .white)
                    .disabled(store.durationMs <= 0 || store.isResolving)

                    HStack {
                        let shownMs = draggingFraction.map { Int64($0 * Double(store.durationMs)) } ?? store.positionMs
                        Text(formatTimeMs(shownMs))
                        Spacer()
                        if let p = mixP {
                            MixingLiquidBadge(
                                progress: p,
                                bpm: store.mixBpm,
                                accent: accent,
                                reduceMotion: reduceMotion
                            )
                        } else if !store.qualityBadge.isEmpty {
                            Text(store.qualityBadge)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(formatTimeMs(store.durationMs))
                    }
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(.white.opacity(0.68))
                }
                .padding(.horizontal, 24)

                // Transport buttons
                HStack(spacing: 22) {
                    Button { store.toggleShuffle() } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(store.shuffleEnabled ? accent : .white.opacity(0.72))
                            .frame(width: 40, height: 40)
                    }
                    Button { store.prevTrack() } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    Button { store.togglePlayPause() } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 68, height: 68)
                            if store.isResolving || store.isBuffering {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 28))
                                    .foregroundColor(.black)
                                    .offset(x: store.isPlaying ? 0 : 2)
                            }
                        }
                    }
                    Button { store.nextTrack() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    Button { store.toggleRepeatOne() } label: {
                        Image(systemName: "repeat.1")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(store.repeatOne ? accent : .white.opacity(0.72))
                            .frame(width: 40, height: 40)
                    }
                }

                // Quick feature chips matching PC / Android
                HStack(spacing: 10) {
                    Button {
                        let nextSpeed: Float
                        switch store.settings.playbackSpeed {
                        case ..<0.9: nextSpeed = 1.0
                        case 0.9..<1.15: nextSpeed = 1.25
                        case 1.15..<1.4: nextSpeed = 1.5
                        default: nextSpeed = 0.85
                        }
                        store.updateSettings { $0.playbackSpeed = nextSpeed }
                    } label: {
                        Text(String(format: "%.2gx", store.settings.playbackSpeed))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }

                    Button { store.cycleAbLoop() } label: {
                        let active = store.abLoopStartMs != nil
                        let txt: String = {
                            if store.abLoopStartMs != nil && store.abLoopEndMs != nil { return "A-B Bật" }
                            if store.abLoopStartMs != nil { return "A -> ?" }
                            return "A-B"
                        }()
                        Text(txt)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(active ? accent.opacity(0.36) : Color.white.opacity(0.12)))
                    }

                    Button { showSleepSheet = true } label: {
                        let active = store.sleepTimerRemainingMs > 0 || store.sleepAfterCurrentTrack
                        let txt: String = {
                            if store.sleepAfterCurrentTrack { return "Hết bài" }
                            if store.sleepTimerRemainingMs > 0 {
                                return "\(max(1, store.sleepTimerRemainingMs / 60_000))p"
                            }
                            return "Hẹn giờ"
                        }()
                        Text(txt)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(active ? accent.opacity(0.36) : Color.white.opacity(0.12)))
                    }

                    Button {
                        store.nowPlayingOpen = false
                        store.selectTab(.SETTINGS)
                        store.settingsSection = "sound"
                    } label: {
                        Text("EQ")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                }

                if !store.lyrics.lines.isEmpty || !store.lyrics.plainPreviewLines.isEmpty {
                    lyricsPreview(palette: palette)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 16)
        }
        .coordinateSpace(name: "playerScroll")
        .onPreferenceChange(PlayerScrollTopKey.self) { playerScrollAtTop = $0 }
    }

    private func lyricsPreview(palette: ArtworkPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Xem trước lời bài hát", systemImage: "text.quote")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            KaraokeLyricsView(store: store, compact: true, followsPlayback: innerTab == .PLAYER)
                .id(store.currentTrack?.id)
                .allowsHitTesting(false)

            Button {
                openPlayerTab(.LYRICS)
            } label: {
                Label("Mở lời bài hát", systemImage: "arrow.up.right")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Color.white.opacity(0.16), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(
                    LinearGradient(
                        colors: [palette.primary, palette.secondary],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: palette)
    }

    private func openPlayerTab(_ tab: NowPlayingInnerTab) {
        guard innerTab != tab else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.98)) {
            innerTab = tab
            pageDragOffset = 0
        }
    }

    private func blendedPalette(from prev: ArtworkPalette?, to next: ArtworkPalette, progress: Float?) -> ArtworkPalette {
        guard let prev, let p = progress else { return next }
        let t = Double(min(max(p, 0), 1))
        return t >= 0.5 ? next : prev
    }

    private func upNextBody(accent: Color) -> some View {
        let autoMixEnabled = store.settings.transitionMode == .AUTOMIX

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Tiếp theo (\(store.queue.count))")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button { store.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(store.shuffleEnabled ? accent : .white.opacity(0.65))
                }
                Button { store.toggleRepeatOne() } label: {
                    Image(systemName: "repeat.1")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(store.repeatOne ? accent : .white.opacity(0.65))
                }
                Button { store.toggleAutoMixFromUpNext() } label: {
                    Text(autoMixEnabled ? "AutoMix · Bật" : "AutoMix · Tắt")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(autoMixEnabled ? .white : AppColors.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(autoMixEnabled ? accent.opacity(0.32) : Color.white.opacity(0.08), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.white.opacity(autoMixEnabled ? 0.72 : 0), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("AutoMix")
                .accessibilityValue(Text(autoMixEnabled ? "Đang bật" : "Đang tắt"))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            HStack {
                Menu {
                    Button("Tương tự") { store.remixQueue(.similar) }
                    Button("AI Mix") { store.remixQueue(.ai) }
                    Button("Nghệ sĩ") { store.remixQueue(.artist) }
                    Button("Album") { store.remixQueue(.album) }
                    Menu("Tâm trạng") {
                        ForEach(QueueMix.moods, id: \.self) { mood in
                            Button(mood) { store.remixQueue(.mood(mood)) }
                        }
                    }
                    Menu("Thể loại") {
                        ForEach(QueueMix.genres, id: \.self) { genre in
                            Button(genre) { store.remixQueue(.genre(genre)) }
                        }
                    }
                } label: {
                    Label(store.queueMix.title, systemImage: "line.3.horizontal.decrease")
                }
                Spacer()
                if store.loadingQueueMix {
                    ProgressView().tint(accent)
                }
                Button { store.remixQueue() } label: {
                    Label("Phối lại", systemImage: "arrow.clockwise")
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            .disabled(store.currentTrack == nil)

            if let message = store.queueMixMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(store.queue.enumerated()), id: \.offset) { idx, t in
                        TrackRowView(
                            track: t,
                            highlight: idx == store.queueIndex,
                            accent: accent,
                            isDownloaded: store.downloadedTracks.contains { $0.id == t.id },
                            downloadProgress: store.downloadProgress[t.id],
                            onDownload: { store.downloadTrack(t) },
                            onInfo: {
                                store.probeCurrentTrackSources(force: false)
                                store.detailTrack = t
                            }
                        ) {
                            store.playQueue(store.queue, startIndex: idx)
                        }
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }

    private func bottomTabs(palette: ArtworkPalette) -> some View {
        let glassEnabled = store.settings.navigationLiquidGlass

        return HStack(spacing: 0) {
            ForEach(NowPlayingInnerTab.allCases, id: \.self) { t in
                let selected = innerTab == t
                Button {
                    openPlayerTab(t)
                } label: {
                    VStack(spacing: 5) {
                        Text(t.rawValue)
                            .font(.system(size: 12, weight: selected ? .bold : .medium))
                            .foregroundColor(selected ? .white : AppColors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Capsule()
                            .fill(selected ? palette.accent : Color.clear)
                            .frame(width: 22, height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .navigationSelection(selected, glassEnabled: glassEnabled, accent: palette.accent, namespace: navigationSelection)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .navigationDock(base: palette.darkBase, glassEnabled: glassEnabled)
    }

    private func sleepTimerSheet(accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hẹn giờ tắt nhạc")
                .font(.system(size: 19, weight: .bold))
                .foregroundColor(.white)
            let presets: [(Int, String)] = [(0, "Tắt hẹn giờ"), (10, "10 phút"), (15, "15 phút"), (30, "30 phút"), (45, "45 phút"), (60, "60 phút")]
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(presets, id: \.0) { mins, label in
                    Button {
                        store.setSleepTimerMinutes(mins)
                        showSleepSheet = false
                    } label: {
                        Text(label)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.09)))
                    }
                }
            }
            Button {
                store.setSleepAfterCurrentTrack(!store.sleepAfterCurrentTrack)
                showSleepSheet = false
            } label: {
                Text(store.sleepAfterCurrentTrack ? "Đang chọn: Tắt sau khi hết bài này" : "Tắt sau khi hết bài này")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(RoundedRectangle(cornerRadius: 12).fill(store.sleepAfterCurrentTrack ? accent.opacity(0.35) : Color.white.opacity(0.09)))
            }
            Spacer()
        }
        .padding(20)
        .background(Color(hex: 0x101218).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

private struct PlayerScrollTopKey: PreferenceKey {
    static let defaultValue = true

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value && nextValue()
    }
}

private struct MixingLiquidBadge: View {
    let progress: Float
    let bpm: Float?
    let accent: Color
    let reduceMotion: Bool
    @State private var shimmerOn: Bool = false

    var body: some View {
        let label = (bpm != nil && bpm! >= 40 && bpm! <= 220)
            ? "Mixing · \(Int(bpm!.rounded())) BPM"
            : "Mixing"
        HStack(spacing: 5) {
            Circle()
                .fill(accent)
                .frame(width: 6, height: 6)
                .opacity(reduceMotion ? 1.0 : (shimmerOn ? 1.0 : 0.45))
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [accent.opacity(0.65), .white.opacity(0.85), accent.opacity(0.65)],
                        startPoint: shimmerOn ? .trailing : .leading,
                        endPoint: shimmerOn ? .leading : .trailing
                    ),
                    lineWidth: 1
                )
        )
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: true)) {
                shimmerOn = true
            }
        }
    }
}

struct SourceSwitcherSheet: View {
    @ObservedObject var store: PlayerStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.probingSources {
                    HStack(spacing: 10) {
                        ProgressView().tint(store.accentColor)
                        Text("Đang kiểm tra các nguồn lossless...")
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .listRowBackground(Color.white.opacity(0.05))
                }

                Section("Tự động") {
                    Button {
                        store.switchActiveSource(.AUTO)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Tự động (Lossless ưu tiên)")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.white)
                                Text("Qobuz Hi-Res -> Monochrome -> NetEase -> QQ Music -> JioSaavn -> YouTube")
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textSecondary)
                            }
                            Spacer()
                            if store.activeSourceOverride == .AUTO {
                                Image(systemName: "checkmark").foregroundColor(store.accentColor)
                            }
                        }
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }

                Section("Nguồn khả dụng") {
                    let allSources: [AudioSourceId] = [.QOBUZ_HIRES, .MONOCHROME, .NETEASE, .QQ_MUSIC, .JIOSAAVN, .YOUTUBE]
                    ForEach(allSources) { sid in
                        let cand = store.availableSources.first { $0.sourceId == sid }
                        let trace = store.resolveTrace.first { $0.sourceId == sid }
                        let isCurrent = store.activeAudio?.sourceId == sid
                        Button {
                            store.switchActiveSource(sid)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(sid.label)
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundColor(.white)
                                    if let c = cand {
                                        Text(c.qualityBadge())
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(c.lossless ? AppColors.spotifyGreen : store.accentColor)
                                    } else if let tr = trace {
                                        Text("\(tr.outcome) (\(tr.elapsedMs)ms)")
                                            .font(.system(size: 12))
                                            .foregroundColor(AppColors.textSecondary)
                                    } else {
                                        Text("Chạm để chuyển sang nguồn này")
                                            .font(.system(size: 12))
                                            .foregroundColor(AppColors.textSecondary)
                                    }
                                }
                                Spacer()
                                if isCurrent {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(store.accentColor)
                                }
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(hex: 0x0E1016))
            .navigationTitle("Chuyển nguồn phát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Quét lại") { store.probeCurrentTrackSources(force: true) }
                        .foregroundColor(store.accentColor)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct TrackDetailSheet: View {
    @ObservedObject var store: PlayerStore
    let track: TrackItem
    @Environment(\.dismiss) private var dismiss
    @State private var editingPlaylist = false

    var body: some View {
        let active = store.activeAudio
        let platform: PlatformMode = track.isSpotify ? .SPOTIFY : .YOUTUBE
        let signedIn = track.isSpotify ? store.spotifySignedIn : store.ytmSignedIn
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        AsyncArtworkView(urlString: track.artworkURL, cornerRadius: 12, fallbackURLString: track.youtubeThumbnailURL)
                            .frame(width: 68, height: 68)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title)
                                .font(.system(size: 17, weight: .bold))
                                .foregroundColor(.white)
                            Text(track.artist)
                                .font(.system(size: 13.5))
                                .foregroundColor(AppColors.textSecondary)
                            if let alb = track.album, !alb.isEmpty {
                                Text("Album: \(alb)")
                                    .font(.system(size: 12))
                                    .foregroundColor(AppColors.textMuted)
                            }
                        }
                    }
                }
                .listRowBackground(Color.white.opacity(0.05))

                Section {
                    Button {
                        editingPlaylist = true
                    } label: {
                        Label("Lưu vào playlist", systemImage: "text.badge.plus")
                    }
                    .disabled(!signedIn)
                    if !signedIn {
                        Text("Đăng nhập dịch vụ nhạc để lưu bài vào playlist.")
                            .foregroundStyle(.secondary)
                    }
                }
                .listRowBackground(Color.white.opacity(0.05))

                Section("Thông tin luồng phát") {
                    detailRow("Trạng thái", active != nil ? active!.qualityBadge() : "Chưa phát")
                    detailRow("Nguồn", active?.sourceLabel ?? track.sourceTag)
                    if let sr = active?.sampleRate, sr > 0 {
                        detailRow("Tần số / Bit", "\(active?.bitDepth ?? 16)-bit / \(sr) Hz")
                    }
                    if let sz = active?.sizeBytes, sz > 0 {
                        detailRow("Dung lượng", String(format: "%.2f MB", Double(sz) / 1_048_576.0))
                    }
                    if let host = active?.streamHost {
                        detailRow("Máy chủ", host)
                    }
                    detailRow("Mã định danh", track.id)
                    if let isrc = track.isrc { detailRow("ISRC", isrc) }
                    if store.resolveMs > 0 { detailRow("Thời gian dò", "\(store.resolveMs) ms") }
                }
                .listRowBackground(Color.white.opacity(0.05))

                if !store.resolveTrace.isEmpty {
                    Section("Nhật ký dò nguồn") {
                        ForEach(store.resolveTrace) { entry in
                            HStack {
                                Image(systemName: entry.matched ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundColor(entry.matched ? AppColors.spotifyGreen : AppColors.textMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.sourceName)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(.white)
                                    Text("\(entry.outcome) · \(entry.elapsedMs)ms")
                                        .font(.system(size: 12))
                                        .foregroundColor(AppColors.textSecondary)
                                }
                            }
                            .listRowBackground(Color.white.opacity(0.05))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(hex: 0x0E1016))
            .navigationTitle("Chi tiết bài hát")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $editingPlaylist) {
            PlaylistEditorSheet(store: store, platform: platform, track: track)
        }
    }

    private func detailRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundColor(AppColors.textSecondary)
            Spacer()
            Text(v).foregroundColor(.white).multilineTextAlignment(.trailing)
        }
        .font(.system(size: 13.5))
    }
}

private extension TrackItem {
    var sourceTag: String { isSpotify ? "Spotify" : "YouTube Music" }
}

func formatTimeMs(_ ms: Int64) -> String {
    let totalSec = max(Int(ms / 1000), 0)
    let m = totalSec / 60
    let s = totalSec % 60
    return String(format: "%d:%02d", m, s)
}

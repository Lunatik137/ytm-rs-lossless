import SwiftUI

struct WordFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 0
    var verticalSpacing: CGFloat = 2
    var centered: Bool = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxW, subviews: subviews)
        let totalHeight = rows.reduce(CGFloat(0)) { acc, row in
            acc + row.height + (acc > 0 ? verticalSpacing : 0)
        }
        let maxWidthUsed = rows.map { $0.width }.max() ?? 0
        return CGSize(width: maxW.isFinite ? maxW : maxWidthUsed, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = centered ? bounds.minX + max(0, (bounds.width - row.width) / 2) : bounds.minX
            for item in row.items {
                let sz = item.size
                item.subview.place(
                    at: CGPoint(x: x, y: y + (row.height - sz.height) / 2),
                    proposal: ProposedViewSize(sz)
                )
                x += sz.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let limit = maxWidth.isFinite ? maxWidth : CGFloat.greatestFiniteMagnitude
        for sv in subviews {
            let sz = sv.sizeThatFits(.unspecified)
            let extraSpace = current.items.isEmpty ? 0 : horizontalSpacing
            if !current.items.isEmpty && current.width + extraSpace + sz.width > limit {
                rows.append(current)
                current = Row(items: [RowItem(subview: sv, size: sz)], width: sz.width, height: sz.height)
            } else {
                current.items.append(RowItem(subview: sv, size: sz))
                current.width += extraSpace + sz.width
                current.height = max(current.height, sz.height)
            }
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

struct KaraokeLyricsView: View {
    @ObservedObject var store: PlayerStore
    struct Transcript {
        let lyrics: LyricsResponse
        let positionMs: Int64
        let accent: Color
        let seek: (Double) -> Void
        let offsetMs: Int
        let adjustOffset: (Int) -> Void
        let activeIndex: Int?
        var snapToLine: ((Int64) -> Void)? = nil
    }

    var transcript: Transcript?
    var compact = false
    var followsPlayback = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var userScrolledAway: Bool = false
    @State private var adjustingOffset = false

    private var accent: Color { transcript?.accent ?? store.accentColor }

    var body: some View {
        if let transcript {
            lyricsContent(positionMs: transcript.positionMs)
        } else {
            PlaybackTimeView(clock: store.playbackClock, active: followsPlayback && store.nowPlayingOpen) { time in
                lyricsContent(positionMs: time.positionMs)
            }
        }
    }

    private struct ManualLyricsScroll: ViewModifier {
        let enabled: Bool
        @Binding var scrolledAway: Bool

        func body(content: Content) -> some View {
            if #available(iOS 18.0, *) {
                // Observe the scroll view itself so horizontal paging has no competing drag.
                content.onScrollPhaseChange { _, phase in
                    if enabled && phase == .interacting { scrolledAway = true }
                }
            } else {
                content.simultaneousGesture(DragGesture().onChanged { swipe in
                    let drag = swipe.translation
                    if enabled && !scrolledAway && abs(drag.height) > abs(drag.width) * 1.2 {
                        scrolledAway = true
                    }
                })
            }
        }
    }

    private func lyricsContent(positionMs: Int64) -> some View {
        let lyrics = transcript?.lyrics ?? store.lyrics
        let settings = store.settings
        let effectivePosMs = max(positionMs + Int64((transcript?.offsetMs ?? settings.lyricsOffsetMs)), 0)

        return VStack(spacing: 0) {
            if !compact && transcript == nil {
                header(lyrics)
            }

            if lyrics.lines.isEmpty {
                plainLyrics(lyrics, settings: settings)
            } else {
                let activeIdx = transcript.map { $0.activeIndex ?? -1 } ?? (lyrics.liveActiveLineIndex(at: effectivePosMs) ?? -1)
                let focusIdx = activeIdx >= 0 ? activeIdx : (lyrics.activeLineIndex(at: effectivePosMs) ?? 0)
                let scrollAnchor = compact ? UnitPoint(x: 0.5, y: 0.12) : .center
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottom) {
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: settings.lyricsCentered ? .center : .leading, spacing: 14) {
                                Color.clear.frame(height: compact ? 4 : 56)
                                ForEach(lyrics.lines.indices, id: \.self) { idx in
                                    let line = lyrics.lines[idx]
                                    lyricLineView(
                                        line: line,
                                        idx: idx,
                                        activeIdx: activeIdx,
                                        focusIdx: focusIdx,
                                        effectivePosMs: effectivePosMs,
                                        isWordSynced: transcript == nil ? lyrics.isWordSynced : !line.words.isEmpty,
                                        settings: settings
                                    )
                                    .id(idx)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        userScrolledAway = false
                                        if let transcript { transcript.seek(Double(line.startMs) / 1_000) }
                                        else { store.seekToMs(line.startMs) }
                                    }
                                }
                                Color.clear.frame(height: compact ? 164 : 110)
                            }
                            .padding(.horizontal, compact ? 0 : 20)
                        }
                        .modifier(ManualLyricsScroll(enabled: followsPlayback, scrolledAway: $userScrolledAway))
                        .onChange(of: activeIdx) { newIdx in
                            guard scenePhase == .active, followsPlayback, !userScrolledAway, !adjustingOffset, newIdx >= 0 || compact else { return }
                            withAnimation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.88)) {
                                proxy.scrollTo(max(newIdx, 0), anchor: scrollAnchor)
                            }
                        }
                        .onChange(of: scenePhase) { phase in
                            guard phase == .active, followsPlayback, !userScrolledAway, !adjustingOffset, activeIdx >= 0 else { return }
                            proxy.scrollTo(activeIdx, anchor: scrollAnchor)
                        }
                        .onChange(of: adjustingOffset) { adjusting in
                            guard !adjusting, followsPlayback, !userScrolledAway, activeIdx >= 0 else { return }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                                proxy.scrollTo(activeIdx, anchor: scrollAnchor)
                            }
                        }
                        .onAppear {
                            if compact || transcript != nil { proxy.scrollTo(max(activeIdx, 0), anchor: scrollAnchor) }
                        }
                        .onChange(of: followsPlayback) { active in
                            if active && !userScrolledAway {
                                proxy.scrollTo(max(activeIdx, 0), anchor: scrollAnchor)
                            }
                        }
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: compact ? .black : .clear, location: 0.0),
                                    .init(color: .black, location: 0.08),
                                    .init(color: .black, location: 0.88),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        if !compact && userScrolledAway && activeIdx >= 0 {
                            Button {
                                userScrolledAway = false
                                withAnimation(reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.88)) {
                                    proxy.scrollTo(activeIdx, anchor: .center)
                                }
                            } label: {
                                Label("Đồng bộ lại", systemImage: "scope")
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(accent.opacity(0.94)))
                                    .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
                            }
                            .padding(.bottom, 12)
                        }
                    }
                }
                .frame(height: compact ? 164 : nil)
            }

            if !compact {
                lyricsControlStrip
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .task(id: (transcript?.offsetMs ?? settings.lyricsOffsetMs)) {
            guard adjustingOffset else { return }
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return }
            adjustingOffset = false
        }
    }

    private func header(_ lyrics: LyricsResponse) -> some View {
        HStack {
            Text(lyricsSourceTitle(lyrics))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .lineLimit(1)
            Spacer()
            if store.translatingLyrics {
                HStack(spacing: 6) {
                    ProgressView().tint(accent).scaleEffect(0.75)
                    Text("Đang dịch…")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func plainLyrics(_ lyrics: LyricsResponse, settings: AppSettings) -> some View {
        if compact {
            plainLyricText(lyrics.plainPreviewLines.joined(separator: "\n"), settings: settings)
        } else {
            ScrollView {
                if let plain = lyrics.plain, !plain.isEmpty {
                    plainLyricText(plain, settings: settings)
                        .padding(24)
                } else if store.lyricsLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(accent)
                        Text("Đang tải lời bài hát…")
                            .font(.system(size: 15))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "text.quote")
                            .font(.system(size: 40))
                            .foregroundColor(AppColors.textSecondary.opacity(0.6))
                        Text("Chưa có lời cho bài hát này")
                            .font(.system(size: 15))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                }
            }
        }
    }

    private func plainLyricText(_ text: String, settings: AppSettings) -> some View {
        let rows = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let align: HorizontalAlignment = settings.lyricsCentered ? .center : .leading
        let frameAlign: Alignment = settings.lyricsCentered ? .center : .leading
        return VStack(alignment: align, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let trimmed = row.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 10)
                } else {
                    Text(trimmed)
                        .font(.system(size: 18 * CGFloat(settings.lyricsTextScale), weight: settings.lyricsBold ? .semibold : .regular))
                        .lineSpacing(4)
                        .foregroundColor(.white.opacity(0.88))
                        .multilineTextAlignment(settings.lyricsCentered ? .center : .leading)
                        .frame(maxWidth: .infinity, alignment: frameAlign)
                }
            }
        }
    }

    @ViewBuilder
    private func lyricLineView(
        line: LyricLine,
        idx: Int,
        activeIdx: Int,
        focusIdx: Int,
        effectivePosMs: Int64,
        isWordSynced: Bool,
        settings: AppSettings
    ) -> some View {
        let isActive = idx == activeIdx
        let dist = abs(idx - focusIdx)

        if line.instrumental {
            if isActive {
                InstrumentalDotsRow(
                    posMs: effectivePosMs,
                    startMs: line.startMs,
                    endMs: line.endMs,
                    accent: accent,
                    centered: settings.lyricsCentered
                )
            } else {
                Text("• • •")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white.opacity(0.26))
                    .frame(maxWidth: .infinity, alignment: settings.lyricsCentered ? .center : .leading)
                    .padding(.vertical, 4)
            }
        } else {
            let lineOpacity: Double = {
                if isActive { return 1.0 }
                if !settings.lyricsDimDistant { return 0.78 }
                switch dist {
                case 0: return 0.78
                case 1: return 0.72
                case 2: return 0.56
                case 3: return 0.42
                case 4: return 0.30
                default: return 0.22
                }
            }()
            let blurRadius: CGFloat = {
                if isActive || !settings.lyricsBlurDistant || dist <= 1 { return 0 }
                return min(CGFloat(dist - 1) * 0.9, 3.2)
            }()
            let alignment: Alignment = settings.lyricsCentered ? .center : .leading
            let textAlign: TextAlignment = settings.lyricsCentered ? .center : .leading

            VStack(alignment: settings.lyricsCentered ? .center : .leading, spacing: 4) {
                if isActive {
                    ActiveKaraokeWordsView(
                        line: line,
                        effectivePosMs: effectivePosMs,
                        isActive: true,
                        isWordSynced: isWordSynced,
                        accent: accent,
                        settings: settings
                    )
                } else {
                    InactiveKaraokeWordsView(
                        line: line,
                        mainAlpha: focusIdx > idx ? 0.52 : 0.65,
                        textScale: settings.lyricsTextScale,
                        bold: settings.lyricsBold,
                        centered: settings.lyricsCentered
                    )
                    .equatable()
                }

                if settings.lyricsRomanized {
                    RomanizedLyric(text: line.text)
                        .equatable()
                        .font(.system(size: 13.5 * CGFloat(settings.lyricsTextScale)))
                        .foregroundColor(.white.opacity(isActive ? 0.78 : 0.45))
                        .multilineTextAlignment(textAlign)
                }
                if settings.lyricsTranslateLang != "off", let tr = line.translation, !tr.isEmpty {
                    Text(tr)
                        .font(.system(size: 13.5 * CGFloat(settings.lyricsTextScale)))
                        .foregroundColor(.white.opacity(isActive ? 0.78 : 0.45))
                        .multilineTextAlignment(textAlign)
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment)
            .scaleEffect(isActive ? 1.0 : 0.91, anchor: settings.lyricsCentered ? .center : .leading)
            .opacity(lineOpacity)
            .blur(radius: blurRadius)
            .animation(reduceMotion || adjustingOffset ? nil : .interpolatingSpring(stiffness: 190, damping: 24), value: focusIdx)
            .contextMenu {
                if let snap = transcript?.snapToLine {
                    Button {
                        snap(line.startMs)
                    } label: {
                        Label("Khớp lời tại đây", systemImage: "scope")
                    }
                }
            }
        }
    }

    private var lyricsControlStrip: some View {
        LyricsControlStrip(store: store, accent: accent,
                           offset: transcript?.offsetMs ?? store.settings.lyricsOffsetMs,
                           offsetLimit: transcript == nil ? 2000 : 120000) { step in
            adjustingOffset = true
            if let transcript { transcript.adjustOffset(step) }
            else { store.updateSettings { $0.lyricsOffsetMs = min(2000, max(-2000, $0.lyricsOffsetMs + step)) } }
        }
    }

    private func lyricsSourceTitle(_ lyr: LyricsResponse) -> String {
        "Lời bài hát"
    }

}

/// Both players edit the same persisted preferences. Untimed text may configure
/// visual effects, but has no timing or translated lines to adjust.
struct LyricsControlStrip: View {
    @ObservedObject var store: PlayerStore
    let accent: Color
    let offset: Int
    let offsetLimit: Int
    var timedControlsEnabled = true
    let adjustOffset: (Int) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(dense: false)
            controls(dense: true)
            ScrollView(.horizontal, showsIndicators: false) {
                controls(dense: true).fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func controls(dense: Bool) -> some View {
        let settings = store.settings
        let value = String(format: "%.2fs", Double(offset) / 1000)
        let translated = settings.lyricsTranslateLang == "vi"
        return HStack(spacing: dense ? 4 : 7) {
            Button {
                store.updateSettings { $0.lyricsRomanized.toggle() }
            } label: {
                Image(systemName: "character.book.closed")
                    .foregroundStyle(settings.lyricsRomanized ? accent : Color.white)
                    .frame(width: dense ? 28 : 34, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!timedControlsEnabled)
            .accessibilityLabel("Phiên âm")
            .accessibilityAddTraits(settings.lyricsRomanized ? .isSelected : [])
            option(translated && !dense ? "Dịch: VI" : "Dịch", active: translated, dense: dense) {
                store.updateSettings { $0.lyricsTranslateLang = translated ? "off" : "vi" }
            }
            .disabled(!timedControlsEnabled)
            option("Glow", active: settings.lyricsGlow, dense: dense) {
                store.updateSettings { $0.lyricsGlow.toggle() }
            }
            option("Mờ sâu", active: settings.lyricsBlurDistant, dense: dense) {
                store.updateSettings { $0.lyricsBlurDistant.toggle() }
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                offsetButton("minus", label: "Giảm độ lệch", step: -200, dense: dense)
                    .disabled(!timedControlsEnabled || offset <= -offsetLimit)
                ZStack {
                    Text("-2.00s").hidden().accessibilityHidden(true)
                    Text(value).accessibilityLabel("Độ lệch").accessibilityValue(value)
                }
                .font(.system(size: dense ? 12 : 13, weight: .semibold, design: .monospaced))
                .transaction { $0.animation = nil }
                offsetButton("plus", label: "Tăng độ lệch", step: 200, dense: dense)
                    .disabled(!timedControlsEnabled || offset >= offsetLimit)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.white)
            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }
        .lineLimit(1)
        .buttonStyle(.plain)
    }

    private func option(_ label: String, active: Bool, dense: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(active ? .white : AppColors.textSecondary)
                .padding(.horizontal, dense ? 6 : 9)
                .padding(.vertical, 6)
                .background(Capsule().fill(active ? accent.opacity(0.32) : Color.white.opacity(0.08)))
                .frame(minHeight: 44)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func offsetButton(_ symbol: String, label: String, step: Int, dense: Bool) -> some View {
        Button {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                adjustOffset(step)
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: dense ? 32 : 40, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

struct PodcastTimedLineText: View {
    let line: LyricLine
    let active: Bool
    let accent: Color
    let settings: AppSettings

    var body: some View {
        Text(line.text)
            .font(.system(size: 21 * CGFloat(settings.lyricsTextScale), weight: settings.lyricsBold ? .bold : .semibold))
            .foregroundColor(.white.opacity(active ? 1 : 0.65))
            .shadow(color: active && settings.lyricsGlow ? accent.opacity(0.55) : .clear,
                    radius: active && settings.lyricsGlow ? 6 : 0)
    }
}

/// No nested scroll view or drag gesture: the outer player owns the scroll.
struct PodcastReadAlongLine: View {
    let line: LyricLine
    let positionMs: Int64
    let accent: Color
    let settings: AppSettings

    var body: some View {
        ActiveKaraokeWordsView(line: line, effectivePosMs: positionMs, isActive: true,
                               isWordSynced: !line.words.isEmpty, accent: accent, settings: settings)
    }
}

private struct RomanizedLyric: View, Equatable {
    let text: String

    var body: some View {
        if let romanized = text.applyingTransform(.toLatin, reverse: false), romanized != text {
            Text(romanized)
        }
    }
}

private func buildInlineDisplayWords(_ line: LyricLine) -> [(word: LyricWord, shown: String)] {
    let allWords = line.words.isEmpty
        ? LyricWord.estimated(text: line.text, startMs: line.startMs, endMs: line.endMs)
        : line.words
    let rawMain = allWords.filter { !$0.isBg }
    let mainWords = rawMain.isEmpty ? allWords : rawMain
    let bgWords = rawMain.count < allWords.count ? allWords.filter { $0.isBg } : []

    var out: [(word: LyricWord, shown: String)] = []
    out.reserveCapacity(mainWords.count + bgWords.count)

    let mainHasSpaces = mainWords.contains { $0.text.hasPrefix(" ") || $0.text.hasSuffix(" ") }
    let refText = line.text
    var searchStart = refText.startIndex
    for (idx, w) in mainWords.enumerated() {
        var needsSpace = false
        if idx < mainWords.count - 1 {
            let endsWs = w.text.last?.isWhitespace ?? false
            let nextStartsWs = mainWords[idx + 1].text.first?.isWhitespace ?? false
            if !endsWs && !nextStartsWs {
                let tok = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tok.isEmpty, let range = refText.range(of: tok, range: searchStart..<refText.endIndex) {
                    searchStart = range.upperBound
                    if range.upperBound < refText.endIndex, refText[range.upperBound].isWhitespace {
                        needsSpace = true
                    }
                } else if !mainHasSpaces {
                    needsSpace = true
                }
            }
        } else if !bgWords.isEmpty && !(w.text.last?.isWhitespace ?? false) {
            needsSpace = true
        }
        let shown = needsSpace ? "\(w.text) " : w.text
        out.append((w, shown))
    }

    if !bgWords.isEmpty {
        let bgHasSpaces = bgWords.contains { $0.text.hasPrefix(" ") || $0.text.hasSuffix(" ") }
        let alreadyOpen = bgWords.first!.text.trimmingCharacters(in: .whitespaces).hasPrefix("(")
        let alreadyClose = bgWords.last!.text.trimmingCharacters(in: .whitespaces).hasSuffix(")")
        for (idx, w) in bgWords.enumerated() {
            var tok = w.text
            if idx == 0 && !alreadyOpen { tok = "(\(tok)" }
            if idx == bgWords.count - 1 && !alreadyClose {
                let noTrail = tok.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
                let trail = String(tok.dropFirst(noTrail.count))
                tok = "\(noTrail))\(trail)"
            }
            if !bgHasSpaces && idx < bgWords.count - 1 {
                tok += " "
            }
            out.append((w, tok))
        }
    }
    return out
}

private struct ActiveKaraokeWordsView: View {
    let line: LyricLine
    let effectivePosMs: Int64
    let isActive: Bool
    let isWordSynced: Bool
    let accent: Color
    let settings: AppSettings

    var body: some View {
        let displayWords = buildInlineDisplayWords(line)

        WordFlowLayout(horizontalSpacing: 0, verticalSpacing: 2, centered: settings.lyricsCentered) {
            ForEach(Array(displayWords.enumerated()), id: \.offset) { wordIdx, entry in
                let w = entry.word
                let shownText = entry.shown
                let isBg = w.isBg
                let baseFontSize = (isBg ? 17.5 : 21.0) * CGFloat(settings.lyricsTextScale)
                let weight: Font.Weight = isBg ? .medium : (settings.lyricsBold ? .bold : .semibold)

                let nextStartMs: Int64? = (!isBg && wordIdx + 1 < displayWords.count && !displayWords[wordIdx + 1].word.isBg)
                    ? displayWords[wordIdx + 1].word.startMs : nil
                let rawDur = max(w.durMs, (isWordSynced ? 90 : 180))
                let effectiveDur: Int64 = {
                    guard let nextStartMs, nextStartMs > w.startMs else { return rawDur }
                    return min(rawDur, nextStartMs - w.startMs)
                }()
                let progress: Double = {
                    if let nextStartMs, nextStartMs > w.startMs, effectivePosMs >= nextStartMs { return 1 }
                    if effectivePosMs < w.startMs { return 0 }
                    if effectivePosMs >= w.startMs + effectiveDur { return 1 }
                    return Double(effectivePosMs - w.startMs) / Double(effectiveDur)
                }()
                let liftY: CGFloat = {
                    guard settings.lyricsWordWave, isActive, progress > 0 else { return 0 }
                    let p = min(progress, 1.0)
                    return -2.5 * CGFloat(sin(p * .pi * 0.78))
                }()
                let postFade: Double = (!isActive && effectivePosMs > line.endMs)
                    ? max(1.0 - Double(effectivePosMs - line.endMs) / 500.0, 0.0)
                    : 1.0
                let isLit = progress > 0.05

                ZStack(alignment: .leading) {
                    Text(shownText)
                        .font(.system(size: baseFontSize, weight: weight))
                        .foregroundColor(.white.opacity(isBg ? 0.28 : 0.40))

                    Text(shownText)
                        .font(.system(size: baseFontSize, weight: weight))
                        .foregroundColor(.white.opacity(isBg ? 0.78 : 1.0))
                        .mask(
                            GeometryReader { g in
                                Rectangle()
                                    .frame(width: g.size.width * CGFloat(progress))
                            }
                        )
                        .shadow(
                            color: (settings.lyricsGlow && isActive && isLit) ? accent.opacity(0.55 * postFade) : .clear,
                            radius: (settings.lyricsGlow && isActive && isLit) ? 6 : 0
                        )
                }
                .offset(y: liftY)
            }
        }
    }
}

private struct InactiveKaraokeWordsView: View, Equatable {
    let line: LyricLine
    let mainAlpha: Double
    let textScale: Float
    let bold: Bool
    let centered: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line.id == rhs.line.id &&
        lhs.line.text == rhs.line.text &&
        lhs.mainAlpha == rhs.mainAlpha &&
        lhs.textScale == rhs.textScale &&
        lhs.bold == rhs.bold &&
        lhs.centered == rhs.centered
    }

    var body: some View {
        let mainSize = 21.0 * CGFloat(textScale)
        let mainWeight: Font.Weight = bold ? .bold : .semibold
        let hasBg = line.words.contains { $0.isBg }

        Group {
            if !hasBg {
                Text(line.text)
                    .font(.system(size: mainSize, weight: mainWeight))
                    .foregroundColor(.white.opacity(mainAlpha))
            } else {
                let displayWords = buildInlineDisplayWords(line)
                let bgSize = 17.5 * CGFloat(textScale)
                displayWords.reduce(Text("")) { acc, entry in
                    let isBg = entry.word.isBg
                    let piece = Text(entry.shown)
                        .font(.system(size: isBg ? bgSize : mainSize, weight: isBg ? .medium : mainWeight))
                        .foregroundColor(.white.opacity(isBg ? mainAlpha * 0.72 : mainAlpha))
                    return acc + piece
                }
            }
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}

private struct InstrumentalDotsRow: View {
    let posMs: Int64
    let startMs: Int64
    let endMs: Int64
    let accent: Color
    let centered: Bool

    var body: some View {
        let span = Double(max(endMs - startMs, 1000))
        let p = min(max(Double(posMs - startMs) / span, 0), 1)
        HStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { i in
                let threshold = Double(i + 1) / 3.5
                let lit = p >= threshold
                Circle()
                    .fill(lit ? accent : Color.white.opacity(0.30))
                    .frame(width: lit ? 10 : 8, height: lit ? 10 : 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .padding(.vertical, 8)
    }
}

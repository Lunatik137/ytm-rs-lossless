import SwiftUI

private struct AppLiquidGlassKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var appLiquidGlass: Bool {
        get { self[AppLiquidGlassKey.self] }
        set { self[AppLiquidGlassKey.self] = newValue }
    }
}

private struct AppGlassSurface: ViewModifier {
    @Environment(\.appLiquidGlass) private var enabled
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool
    let solid: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if enabled {
            if #available(iOS 26, *) {
                let glass = tint.map { Glass.regular.tint($0) } ?? .regular
                content.glassEffect(interactive ? glass.interactive() : glass, in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
                    .background(tint ?? .clear, in: shape)
            }
        } else {
            content.background {
                shape.fill(solid ?? AppColors.opaqueSurface)
                if solid == nil, let tint { shape.fill(tint) }
            }
        }
    }
}

private struct AppSheetSurface: ViewModifier {
    @Environment(\.appLiquidGlass) private var enabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *), enabled {
            content
        } else if #available(iOS 16.4, *) {
            if enabled {
                content.presentationBackground(.regularMaterial)
            } else {
                content.presentationBackground(AppColors.opaqueSurface)
            }
        } else if enabled {
            content.background(.regularMaterial)
        } else {
            content.background(AppColors.opaqueSurface)
        }
    }
}

extension View {
    func appSheetBackground() -> some View {
        modifier(AppSheetSurface())
    }

    func playerGlass(cornerRadius: CGFloat, tint: Color? = nil, interactive: Bool = false, solid: Color? = nil) -> some View {
        modifier(AppGlassSurface(cornerRadius: cornerRadius, tint: tint, interactive: interactive, solid: solid))
    }

    func navigationDock(base: Color, glassEnabled: Bool) -> some View {
        Group {
            if #available(iOS 26, *), glassEnabled {
                GlassEffectContainer(spacing: 0) { self }
            } else {
                self
            }
        }
        .background {
            // Spotify-style high-contrast dark gradient scrim so icons & labels stay razor-sharp over bright covers
            ZStack {
                LinearGradient(
                    stops: [
                        .init(color: base.opacity(0), location: 0),
                        .init(color: base.opacity(0.65), location: 0.35),
                        .init(color: base.opacity(0.94), location: 0.72),
                        .init(color: base, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                LinearGradient(
                    stops: [
                        .init(color: Color.black.opacity(0), location: 0),
                        .init(color: Color.black.opacity(0.55), location: 0.28),
                        .init(color: Color.black.opacity(0.86), location: 0.56),
                        .init(color: Color.black.opacity(0.96), location: 0.80),
                        .init(color: Color.black.opacity(0.99), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .padding(.top, -42)
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    func navigationSelection(_ selected: Bool, glassEnabled: Bool, accent: Color, namespace: Namespace.ID) -> some View {
        if #available(iOS 26, *), glassEnabled, selected {
            glassEffect(.regular.tint(accent.opacity(0.16)).interactive(), in: Capsule())
                .glassEffectID("navigationSelection", in: namespace)
        } else {
            self
        }
    }
}
import UIKit

enum AppColors {
    static let ytmBg = Color(hex: 0x070709)
    static let ytmSurface = Color(hex: 0x151519)
    static let ytmAccent = Color(hex: 0xFF0033)
    static let spotifyBg = Color(hex: 0x0A0D0B)
    static let spotifySurface = Color(hex: 0x161E19)
    static let spotifyGreen = Color(hex: 0x1DB954)
    static let nctGold = Color(hex: 0xF2CE86)
    static let nctCream = Color(hex: 0xF9E8B9)
    static let nctBronze = Color(hex: 0xBF9343)
    static let nctInk = Color(hex: 0x1D1A17)
    static let textSecondary = Color(hex: 0xA8AEBC)
    static let textMuted = Color(hex: 0x6F7685)
    static let cardGlass = Color.white.opacity(0.06)
    static let opaqueSurface = Color(hex: 0x20242E)
    static let borderSubtle = Color.white.opacity(0.09)

    static func providerAccent(_ platform: PlatformMode) -> Color {
        platform == .SPOTIFY ? spotifyGreen : ytmAccent
    }
}

struct ArtworkPalette: Hashable {
    var primary: Color
    var secondary: Color
    var darkBase: Color
    var accent: Color

    static func base(platform: PlatformMode, preset: ThemePreset) -> ArtworkPalette {
        switch preset {
        case .AMOLED:
            let acc = platform == .SPOTIFY ? AppColors.spotifyGreen : AppColors.ytmAccent
            return ArtworkPalette(primary: Color(hex: 0x111116), secondary: Color(hex: 0x0B0B0F), darkBase: .black, accent: acc)
        case .SPOTIFY_DARK:
            return ArtworkPalette(primary: Color(hex: 0x143620), secondary: Color(hex: 0x0E1B13), darkBase: Color(hex: 0x080B09), accent: AppColors.spotifyGreen)
        case .OCEAN:
            return ArtworkPalette(primary: Color(hex: 0x0E3A5D), secondary: Color(hex: 0x0D1F3C), darkBase: Color(hex: 0x050912), accent: Color(hex: 0x38BDF8))
        case .SUNSET:
            return ArtworkPalette(primary: Color(hex: 0x611E2D), secondary: Color(hex: 0x4E2813), darkBase: Color(hex: 0x0B0709), accent: Color(hex: 0xFB923C))
        case .KAWARP:
            if platform == .SPOTIFY {
                return ArtworkPalette(primary: Color(hex: 0x174B2C), secondary: Color(hex: 0x1B2B49), darkBase: Color(hex: 0x080A0D), accent: AppColors.spotifyGreen)
            } else {
                return ArtworkPalette(primary: Color(hex: 0x561224), secondary: Color(hex: 0x26153C), darkBase: Color(hex: 0x08070B), accent: Color(hex: 0xFF2E54))
            }
        case .DEFAULT:
            if platform == .SPOTIFY {
                return ArtworkPalette(primary: Color(hex: 0x164026), secondary: Color(hex: 0x101814), darkBase: AppColors.spotifyBg, accent: AppColors.spotifyGreen)
            } else {
                return ArtworkPalette(primary: Color(hex: 0x47101C), secondary: Color(hex: 0x1A1120), darkBase: AppColors.ytmBg, accent: AppColors.ytmAccent)
            }
        }
    }

    static func extract(from image: UIImage) -> ArtworkPalette? {
        let size = CGSize(width: 24, height: 24)
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * Int(size.width)
        var raw = [UInt8](repeating: 0, count: Int(size.width * size.height) * bytesPerPixel)
        guard let cgImage = image.cgImage,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &raw,
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(origin: .zero, size: size))

        var rSum: Double = 0, gSum: Double = 0, bSum: Double = 0, count: Double = 0
        var bestR: Double = 255, bestG: Double = 0, bestB: Double = 80, bestSat: Double = -1
        var secR: Double = 90, secG: Double = 40, secB: Double = 140, secSat: Double = -1

        for i in stride(from: 0, to: raw.count, by: 4) {
            let a = Double(raw[i + 3])
            if a < 120 { continue }
            let r = Double(raw[i]) / 255.0
            let g = Double(raw[i + 1]) / 255.0
            let b = Double(raw[i + 2]) / 255.0
            rSum += r; gSum += g; bSum += b; count += 1

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let sat = maxC > 0 ? delta / maxC : 0
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            if lum > 0.14 && lum < 0.88 {
                if sat > bestSat {
                    secR = bestR; secG = bestG; secB = bestB; secSat = bestSat
                    bestR = r; bestG = g; bestB = b; bestSat = sat
                } else if sat > secSat && abs(r - bestR) + abs(g - bestG) + abs(b - bestB) > 0.35 {
                    secR = r; secG = g; secB = b; secSat = sat
                }
            }
        }
        guard count > 0 else { return nil }
        let avgR = rSum / count
        let avgG = gSum / count
        let avgB = bSum / count
        if bestSat < 0 { (bestR, bestG, bestB) = (avgR, avgG, avgB) }
        if secSat < 0 { (secR, secG, secB) = (avgR, avgG, avgB) }
        let primary = Color(red: min(bestR * 0.65 + avgR * 0.2, 0.72), green: min(bestG * 0.65 + avgG * 0.2, 0.72), blue: min(bestB * 0.65 + avgB * 0.2, 0.72))
        let secondary = Color(red: min(secR * 0.55 + 0.06, 0.55), green: min(secG * 0.55 + 0.06, 0.55), blue: min(secB * 0.55 + 0.08, 0.62))
        let accent = Color(red: min(max(bestR, 0.28), 1.0), green: min(max(bestG, 0.24), 1.0), blue: min(max(bestB, 0.28), 1.0))
        return ArtworkPalette(primary: primary, secondary: secondary, darkBase: Color(hex: 0x07070A), accent: accent)
    }
}

struct KawarpMeshBackground: View {
    let palette: ArtworkPalette
    let animate: Bool
    var isVisible = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let moving = animate && isVisible && scenePhase == .active
        ZStack {
            palette.darkBase.ignoresSafeArea()
            KawarpGlow(palette: palette, vivid: animate, moving: moving)
                .drawingGroup()
                .id(moving)
                .transition(.identity)
                .ignoresSafeArea()
            LinearGradient(
                colors: [Color.black.opacity(0.18), Color.black.opacity(0.45), palette.darkBase.opacity(0.92)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }
}

private struct KawarpGlow: View {
    let palette: ArtworkPalette
    let vivid: Bool
    let moving: Bool
    @State private var phase = false

    private func glowOrb(color: Color, peakOpacity: Double, diameter: CGFloat) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    stops: [
                        .init(color: color.opacity(peakOpacity), location: 0.0),
                        .init(color: color.opacity(peakOpacity * 0.55), location: 0.38),
                        .init(color: color.opacity(peakOpacity * 0.16), location: 0.72),
                        .init(color: color.opacity(0.0), location: 1.0)
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: diameter * 0.5
                )
            )
            .frame(width: diameter, height: diameter)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                glowOrb(color: palette.primary, peakOpacity: vivid ? 0.58 : 0.38, diameter: w * 1.45)
                    .offset(x: moving ? (phase ? -w * 0.22 : -w * 0.08) : -w * 0.16,
                            y: moving ? (phase ? -h * 0.22 : -h * 0.14) : -h * 0.18)

                glowOrb(color: palette.secondary, peakOpacity: vivid ? 0.52 : 0.34, diameter: w * 1.40)
                    .offset(x: moving ? (phase ? w * 0.24 : w * 0.10) : w * 0.18,
                            y: moving ? (phase ? h * 0.10 : -h * 0.02) : h * 0.05)

                glowOrb(color: palette.accent, peakOpacity: vivid ? 0.28 : 0.15, diameter: w * 1.25)
                    .offset(x: moving ? (phase ? -w * 0.05 : w * 0.14) : 0,
                            y: moving ? (phase ? h * 0.32 : h * 0.22) : h * 0.28)
            }
            .frame(width: w, height: h)
        }
        .onAppear {
            if moving {
                withAnimation(.easeInOut(duration: 7.0).repeatForever(autoreverses: true)) {
                    phase = true
                }
            }
        }
    }
}

/// Icon-only aligned YTMusic / Spotify circular mark matching desktop & Android
struct PlatformLogoBadge: View {
    let platform: PlatformMode
    var size: CGFloat = 28

    var body: some View {
        Group {
            if platform == .YOUTUBE {
                ZStack {
                    Circle()
                        .fill(AppColors.ytmAccent)
                    Circle()
                        .stroke(Color.white.opacity(0.88), lineWidth: size * 0.055)
                        .padding(size * 0.20)
                    Image(systemName: "play.fill")
                        .font(.system(size: size * 0.34, weight: .bold))
                        .foregroundColor(.white)
                        .offset(x: size * 0.02)
                }
            } else {
                ZStack {
                    Circle()
                        .fill(AppColors.spotifyGreen)
                    Canvas { ctx, sz in
                        let w = sz.width
                        let h = sz.height
                        func drawArc(yFrac: CGFloat, span: CGFloat, curve: CGFloat, lineW: CGFloat) {
                            var p = Path()
                            let left = CGPoint(x: w * (0.5 - span), y: h * yFrac)
                            let right = CGPoint(x: w * (0.5 + span), y: h * (yFrac + 0.03))
                            let ctrl = CGPoint(x: w * 0.5, y: h * (yFrac - curve))
                            p.move(to: left)
                            p.addQuadCurve(to: right, control: ctrl)
                            ctx.stroke(p, with: .color(.black), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                        }
                        drawArc(yFrac: 0.39, span: 0.25, curve: 0.09, lineW: w * 0.095)
                        drawArc(yFrac: 0.54, span: 0.21, curve: 0.075, lineW: w * 0.082)
                        drawArc(yFrac: 0.68, span: 0.16, curve: 0.06, lineW: w * 0.070)
                    }
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// NhacCuaTui (NCT Flow) circular brand mark matching Android's luxury warm-gold NCT palette
struct NctLogoBadge: View {
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color(hex: 0x28221E), AppColors.nctInk],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Circle()
                .stroke(
                    LinearGradient(
                        colors: [AppColors.nctCream, AppColors.nctBronze],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: max(1.4, size * 0.06)
                )
                .padding(size * 0.05)
            Text("NCT")
                .font(.system(size: size * 0.31, weight: .black, design: .rounded))
                .tracking(-0.4)
                .foregroundStyle(
                    LinearGradient(
                        colors: [AppColors.nctCream, AppColors.nctGold],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .frame(width: size, height: size)
    }
}

struct CircularDownloadButton: View {
    let isDownloaded: Bool
    let progress: Float? // nil = idle, <0 = resolving, 0..1 = progress
    let accent: Color
    var size: CGFloat = 34
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isDownloaded {
                    Circle()
                        .fill(AppColors.spotifyGreen.opacity(0.18))
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: size * 0.56))
                        .foregroundColor(AppColors.spotifyGreen)
                } else if let p = progress {
                    Circle()
                        .fill(accent.opacity(0.14))
                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: 2.5)
                        .padding(3)
                    if p >= 0 {
                        Circle()
                            .trim(from: 0, to: CGFloat(min(max(p, 0.04), 1.0)))
                            .stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .padding(3)
                        Text("\(Int(p * 100))%")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundColor(.white)
                    } else {
                        ProgressView()
                            .tint(accent)
                            .scaleEffect(0.65)
                    }
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: size * 0.58))
                        .foregroundColor(AppColors.textSecondary)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

struct AsyncArtworkView: View {
    let urlString: String?
    var cornerRadius: CGFloat = 10
    var fallbackIcon: String = "music.note"
    var fallbackURLString: String? = nil
    var fallbackTint: Color? = nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.artworkRefreshGeneration) private var refreshGeneration
    @State private var loaded: LoadedArtwork?

    var body: some View {
        GeometryReader { bounds in
            let urls = ArtworkURL.candidates(primary: urlString, fallback: fallbackURLString)
            let displayedPixels = max(bounds.size.width, bounds.size.height) * displayScale
            let largeSpotify = displayedPixels >= 544 && urls.first?.host == "i.scdn.co"
            let maximumPixels = largeSpotify ? 1500 : ([160, 320, 640, 1024].first { CGFloat($0) >= displayedPixels } ?? 1024)
            let request = ArtworkRequest(urls: urls, maximumPixels: maximumPixels,
                                         isActive: scenePhase == .active, refreshGeneration: refreshGeneration)
            Group {
                if let loaded, loaded.urls == urls {
                    Image(uiImage: loaded.image).resizable().scaledToFill()
                } else {
                    placeholder(size: min(bounds.size.width, bounds.size.height))
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .task(id: request) {
                guard request.isActive, !urls.isEmpty else { return }
                if let loaded, loaded.urls == urls, loaded.maximumPixels >= maximumPixels { return }
                guard let image = await ArtworkLoader.shared.image(from: urls, maximumPixels: maximumPixels),
                      !Task.isCancelled else { return }
                loaded = LoadedArtwork(urls: urls, maximumPixels: maximumPixels, image: image)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }

    private func placeholder(size: CGFloat) -> some View {
        ZStack {
            Color.white.opacity(0.08)
            if let fallbackTint {
                Image(systemName: fallbackIcon)
                    .font(.system(size: max(1, size * 0.36), weight: .medium))
                    .foregroundStyle(fallbackTint)
            } else {
                Image(systemName: fallbackIcon)
                    .foregroundColor(AppColors.textSecondary)
            }
        }
    }

    private struct ArtworkRequest: Equatable {
        let urls: [URL]
        let maximumPixels: Int
        let isActive: Bool
        let refreshGeneration: UInt
    }

    private struct LoadedArtwork {
        let urls: [URL]
        let maximumPixels: Int
        let image: UIImage
    }
}

private struct ArtworkRefreshKey: EnvironmentKey {
    static let defaultValue: UInt = 0
}

extension EnvironmentValues {
    var artworkRefreshGeneration: UInt {
        get { self[ArtworkRefreshKey.self] }
        set { self[ArtworkRefreshKey.self] = newValue }
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

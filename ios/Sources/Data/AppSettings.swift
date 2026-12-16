import Foundation

enum TransitionMode: String, Codable, CaseIterable, Hashable, Identifiable {
    case OFF
    case CROSSFADE
    case AUTOMIX

    var id: String { rawValue }

    var label: String {
        switch self {
        case .OFF: return "Tắt"
        case .CROSSFADE: return "Crossfade"
        case .AUTOMIX: return "AutoMix"
        }
    }
}

enum ThemePreset: String, Codable, CaseIterable, Hashable, Identifiable {
    case DEFAULT
    case KAWARP
    case SPOTIFY_DARK
    case AMOLED
    case OCEAN
    case SUNSET

    var id: String { rawValue }

    var label: String {
        switch self {
        case .DEFAULT: return "Mặc định"
        case .KAWARP: return "Kawarp Glow"
        case .SPOTIFY_DARK: return "Spotify Dark"
        case .AMOLED: return "AMOLED Đen tuyệt đối"
        case .OCEAN: return "Ocean Blue"
        case .SUNSET: return "Sunset Warm"
        }
    }
}

enum EqPreset: String, Codable, CaseIterable, Hashable, Identifiable {
    case FLAT
    case BASS_BOOST
    case VOCAL
    case ROCK
    case POP
    case JAZZ
    case ELECTRONIC

    var id: String { rawValue }

    var label: String {
        switch self {
        case .FLAT: return "Mặc định (Flat)"
        case .BASS_BOOST: return "Tăng Bass"
        case .VOCAL: return "Giọng hát (Vocal)"
        case .ROCK: return "Rock"
        case .POP: return "Pop"
        case .JAZZ: return "Jazz"
        case .ELECTRONIC: return "Electronic"
        }
    }

    var bandMillibels: [Int] {
        switch self {
        case .FLAT: return [0, 0, 0, 0, 0]
        case .BASS_BOOST: return [550, 350, 0, 100, 200]
        case .VOCAL: return [-150, 100, 450, 350, 100]
        case .ROCK: return [400, 200, -100, 300, 450]
        case .POP: return [-100, 250, 400, 200, -100]
        case .JAZZ: return [300, 150, -150, 200, 350]
        case .ELECTRONIC: return [450, 300, 0, 250, 450]
        }
    }
}

struct AppSettings: Codable, Hashable {
    // 1. Listening - Playback
    var qualityMode: AudioQualityMode = .AUTO_LOSSLESS
    var autoplay: Bool = true
    var playbackSpeed: Float = 1.0
    var transitionMode: TransitionMode = .AUTOMIX
    var crossfadeDurationSec: Int = 5

    // 2. Listening - Sound & EQ
    var normalizeVolume: Bool = true
    var eqEnabled: Bool = false
    var eqPreset: EqPreset = .FLAT
    var eqBandsMb: [Int] = [0, 0, 0, 0, 0]
    var bassBoostStrength: Int = 0

    // 3. Listening - Lyrics
    var lyricsTextScale: Float = 1.0
    var lyricsBold: Bool = true
    var lyricsCentered: Bool = false
    var lyricsGlow: Bool = true
    var lyricsDimDistant: Bool = true
    var lyricsBlurDistant: Bool = true
    var lyricsWordWave: Bool = true
    var lyricsOffsetMs: Int = 0
    var lyricsTranslateLang: String = "off"
    var lyricsRomanized = false

    // 4. Look & Feel - Themes & Appearance
    var dynamicColor: Bool = true
    var kawarpMesh: Bool = true
    var themePreset: ThemePreset = .KAWARP
    var navigationLiquidGlass: Bool = true
    var showQualityBadge: Bool = true
    var keepScreenOnLyrics: Bool = true

    // 5. Sources
    var sourceQobuzHiRes: Bool = true
    var sourceMonochrome: Bool = true
    var sourceNetease: Bool = true
    var sourceQqMusic: Bool = true
    var sourceJiosaavn: Bool = true
    var preferredSourceOrder: [AudioSourceId] = []

    static let builtInSources: [AudioSourceId] = [.QOBUZ_HIRES, .MONOCHROME, .NETEASE, .QQ_MUSIC, .JIOSAAVN]

    var orderedSources: [AudioSourceId] {
        var seen = Set<AudioSourceId>()
        return (preferredSourceOrder + Self.builtInSources).filter {
            Self.builtInSources.contains($0) && seen.insert($0).inserted
        }
    }

    func isSourceEnabled(_ source: AudioSourceId) -> Bool {
        switch source {
        case .QOBUZ_HIRES: return sourceQobuzHiRes
        case .MONOCHROME: return sourceMonochrome
        case .NETEASE: return sourceNetease
        case .QQ_MUSIC: return sourceQqMusic
        case .JIOSAAVN: return sourceJiosaavn
        default: return true
        }
    }

    enum CodingKeys: String, CodingKey {
        case qualityMode, autoplay, playbackSpeed, transitionMode, crossfadeDurationSec
        case normalizeVolume, eqEnabled, eqPreset, eqBandsMb, bassBoostStrength
        case lyricsTextScale, lyricsBold, lyricsCentered, lyricsGlow, lyricsDimDistant
        case lyricsBlurDistant, lyricsWordWave, lyricsOffsetMs, lyricsTranslateLang, lyricsRomanized
        case dynamicColor, kawarpMesh, themePreset, navigationLiquidGlass, showQualityBadge, keepScreenOnLyrics
        case sourceQobuzHiRes, sourceMonochrome, sourceNetease, sourceQqMusic, sourceJiosaavn, preferredSourceOrder
    }

    func clamped() -> AppSettings {
        var copy = self
        copy.playbackSpeed = min(max(playbackSpeed, 0.75), 2.0)
        copy.crossfadeDurationSec = min(max(crossfadeDurationSec, 1), 12)
        copy.bassBoostStrength = min(max(bassBoostStrength, 0), 1000)
        copy.lyricsTextScale = min(max(lyricsTextScale, 0.7), 1.6)
        copy.lyricsOffsetMs = min(max(lyricsOffsetMs, -2000), 2000)
        if eqBandsMb.count == 5 {
            copy.eqBandsMb = eqBandsMb.map { min(max($0, -1200), 1200) }
        } else {
            copy.eqBandsMb = [0, 0, 0, 0, 0]
        }
        return copy
    }

    private static let key = "app_settings_v1"

    static func load(defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded.clamped()
    }

    static func save(_ settings: AppSettings, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(settings.clamped()) {
            defaults.set(data, forKey: key)
        }
    }
}

extension AppSettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qualityMode = try c.decodeIfPresent(AudioQualityMode.self, forKey: .qualityMode) ?? .AUTO_LOSSLESS
        autoplay = try c.decodeIfPresent(Bool.self, forKey: .autoplay) ?? true
        playbackSpeed = try c.decodeIfPresent(Float.self, forKey: .playbackSpeed) ?? 1.0
        transitionMode = try c.decodeIfPresent(TransitionMode.self, forKey: .transitionMode) ?? .AUTOMIX
        crossfadeDurationSec = try c.decodeIfPresent(Int.self, forKey: .crossfadeDurationSec) ?? 5
        normalizeVolume = try c.decodeIfPresent(Bool.self, forKey: .normalizeVolume) ?? true
        eqEnabled = try c.decodeIfPresent(Bool.self, forKey: .eqEnabled) ?? false
        eqPreset = try c.decodeIfPresent(EqPreset.self, forKey: .eqPreset) ?? .FLAT
        eqBandsMb = try c.decodeIfPresent([Int].self, forKey: .eqBandsMb) ?? [0, 0, 0, 0, 0]
        bassBoostStrength = try c.decodeIfPresent(Int.self, forKey: .bassBoostStrength) ?? 0
        lyricsTextScale = try c.decodeIfPresent(Float.self, forKey: .lyricsTextScale) ?? 1.0
        lyricsBold = try c.decodeIfPresent(Bool.self, forKey: .lyricsBold) ?? true
        lyricsCentered = try c.decodeIfPresent(Bool.self, forKey: .lyricsCentered) ?? false
        lyricsGlow = try c.decodeIfPresent(Bool.self, forKey: .lyricsGlow) ?? true
        lyricsDimDistant = try c.decodeIfPresent(Bool.self, forKey: .lyricsDimDistant) ?? true
        lyricsBlurDistant = try c.decodeIfPresent(Bool.self, forKey: .lyricsBlurDistant) ?? true
        lyricsWordWave = try c.decodeIfPresent(Bool.self, forKey: .lyricsWordWave) ?? true
        lyricsOffsetMs = try c.decodeIfPresent(Int.self, forKey: .lyricsOffsetMs) ?? 0
        lyricsTranslateLang = try c.decodeIfPresent(String.self, forKey: .lyricsTranslateLang) ?? "off"
        lyricsRomanized = try c.decodeIfPresent(Bool.self, forKey: .lyricsRomanized) ?? false
        dynamicColor = try c.decodeIfPresent(Bool.self, forKey: .dynamicColor) ?? true
        kawarpMesh = try c.decodeIfPresent(Bool.self, forKey: .kawarpMesh) ?? true
        themePreset = try c.decodeIfPresent(ThemePreset.self, forKey: .themePreset) ?? .KAWARP
        navigationLiquidGlass = try c.decodeIfPresent(Bool.self, forKey: .navigationLiquidGlass) ?? true
        showQualityBadge = try c.decodeIfPresent(Bool.self, forKey: .showQualityBadge) ?? true
        keepScreenOnLyrics = try c.decodeIfPresent(Bool.self, forKey: .keepScreenOnLyrics) ?? true
        sourceQobuzHiRes = try c.decodeIfPresent(Bool.self, forKey: .sourceQobuzHiRes) ?? true
        sourceMonochrome = try c.decodeIfPresent(Bool.self, forKey: .sourceMonochrome) ?? true
        sourceNetease = try c.decodeIfPresent(Bool.self, forKey: .sourceNetease) ?? true
        sourceQqMusic = try c.decodeIfPresent(Bool.self, forKey: .sourceQqMusic) ?? true
        sourceJiosaavn = try c.decodeIfPresent(Bool.self, forKey: .sourceJiosaavn) ?? true
        preferredSourceOrder = (try? c.decode([AudioSourceId].self, forKey: .preferredSourceOrder)) ?? []
    }
}

import Foundation

enum PlatformMode: String, Codable, CaseIterable, Hashable {
    case YOUTUBE
    case SPOTIFY
}

enum MainTab: String, CaseIterable, Hashable {
    case HOME
    case SEARCH
    case GENRES
    case LIBRARY
    case SETTINGS

    var title: String {
        switch self {
        case .HOME: return "Trang chủ"
        case .SEARCH: return "Tìm kiếm"
        case .GENRES: return "Thể loại"
        case .LIBRARY: return "Thư viện"
        case .SETTINGS: return "Cài đặt"
        }
    }

    var systemIcon: String {
        switch self {
        case .HOME: return "house.fill"
        case .SEARCH: return "magnifyingglass"
        case .GENRES: return "square.grid.2x2.fill"
        case .LIBRARY: return "books.vertical"
        case .SETTINGS: return "gearshape.fill"
        }
    }
}

enum AudioQualityMode: String, Codable, CaseIterable, Hashable {
    case AUTO_LOSSLESS
    case YTM_ONLY
}

enum AudioSourceId: String, Codable, CaseIterable, Hashable, Identifiable {
    case AUTO = "auto"
    case QOBUZ_HIRES = "qobuz_hires"
    case MONOCHROME = "monochrome"
    case NETEASE = "netease"
    case QQ_MUSIC = "qq_music"
    case JIOSAAVN = "jiosaavn"
    case YOUTUBE = "youtube"
    case OFFLINE = "offline"
    case NCT = "nct.flow.lossless"
    case MYSPOTI = "myspoti"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .NCT: return "NCT Flow · Lossless"
        case .MYSPOTI: return "MySpoti"
        case .AUTO: return "Tự động (Lossless ưu tiên)"
        case .QOBUZ_HIRES: return "Qobuz Hi-Res (24-bit FLAC)"
        case .MONOCHROME: return "Monochrome (Tidal FLAC)"
        case .NETEASE: return "NetEase (FLAC / 320k)"
        case .QQ_MUSIC: return "QQ Music (FLAC / 320k)"
        case .JIOSAAVN: return "JioSaavn (320k HQ)"
        case .YOUTUBE: return "YouTube Music Direct"
        case .OFFLINE: return "Offline (Đã tải)"
        }
    }
}

struct TrackItem: Codable, Hashable, Identifiable {
    var id: String = ""
    var title: String = ""
    var artist: String = ""
    var album: String? = nil
    var thumb: String? = nil
    var durationSec: Int? = nil
    var duration: Int? = nil
    var explicit: Bool = false
    var spotify: Bool = false
    var isrc: String? = nil
    var localPath: String? = nil
    var youtubeVideoOnly: Bool? = nil
    var playcount: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, artist, album, thumb
        case durationSec = "duration_sec"
        case duration, explicit, spotify, isrc
        case localPath = "local_path"
        case youtubeVideoOnly = "youtube_video_only"
        case playcount
    }

    var effectiveDurationSec: Int {
        durationSec ?? duration ?? 0
    }

    var isSpotify: Bool {
        spotify || id.hasPrefix("sp:")
    }

    var spotifyTrackId: String {
        id.hasPrefix("sp:") ? String(id.dropFirst(3)) : id
    }

    var youtubeVideoID: String? {
        let videoID = id.hasPrefix("yt:") ? String(id.dropFirst(3)) : id
        guard !isSpotify, videoID.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
        return videoID
    }

    var youtubeThumbnailURL: String? {
        youtubeVideoID.map { "https://i.ytimg.com/vi/\($0)/hqdefault.jpg" }
    }

    var requiresExactYouTubeVideo: Bool {
        guard youtubeVideoID != nil else { return false }
        return youtubeVideoOnly == true
            || title.range(of: #"\bparody\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    var artworkURL: String? {
        ArtworkURL.remote(thumb)?.absoluteString ?? youtubeThumbnailURL
    }
}

struct CardItem: Codable, Hashable, Identifiable {
    var title: String = ""
    var subtitle: String = ""
    var thumb: String? = nil
    var kind: String = ""
    var id: String = ""
    var round: Bool = false
    var track: TrackItem? = nil

    var spotifyOwnerID: String?

    var uniqueKey: String { "\(kind):\(id):\(title)" }
}

struct PlaybackSession: Codable {
    let queue: [TrackItem]
    let index: Int
    let positionMs: Int64
    let durationMs: Int64
}

struct ShelfItem: Codable, Hashable, Identifiable {
    var title: String = ""
    var cards: [CardItem] = []
    var tracks: [TrackItem] = []

    var id: String { title + ":" + String(cards.count) }
}

struct SuggestTerm: Codable, Hashable, Identifiable {
    var text: String = ""
    var forget: String? = nil

    var id: String { text }
}

struct SuggestResponse: Codable, Hashable {
    var catalog: SearchResponse? = nil
    var suggestions: [SuggestTerm] = []
    var hits: [CardItem] = []
    var spotifyHits: [SpotifySearchHit] = []

    var hasAnyContent: Bool {
        !suggestions.isEmpty || !hits.isEmpty || !spotifyHits.isEmpty
    }
}

struct RecentSearchEntry: Codable, Hashable, Identifiable {
    var query: String = ""
    var track: TrackItem? = nil

    var id: String {
        if let t = track { return "t:\(t.id)" }
        return "q:\(query.lowercased())"
    }
}

enum SpotifySearchHit: Codable, Hashable {
    case music(CardItem)
    case show(SpotifyPodcastShow)
    case episode(SpotifyPodcastEpisode)

    static func song(_ track: TrackItem) -> Self {
        .music(CardItem(title: track.title, subtitle: track.artist, thumb: track.thumb, kind: "song", id: track.id, track: track))
    }
}

struct SearchResponse: Codable, Hashable {
    var spotifyTop: [SpotifySearchHit]?
    var query: String = ""
    var tracks: [TrackItem] = []
    var videos: [TrackItem] = []
    var albums: [CardItem] = []
    var artists: [CardItem] = []
    var playlists: [CardItem] = []
    var community: [CardItem]?
    var podcasts: SpotifyPodcastMatches?

    var youtubeTop: SpotifySearchHit? {
        if let artist = artists.first, artist.title.lowercased() == query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return .music(artist)
        }
        return tracks.first.map { .song($0) }
    }

    var musicOnly: SearchResponse {
        var result = self
        result.spotifyTop = spotifyTop?.filter { hit in
            if case .music = hit { return true }
            return false
        }
        result.podcasts = nil
        return result
    }
}

extension SearchResponse {
    static func localSpotify(query: String, tracks: [[TrackItem]], cards: [CardItem],
                             shows: [SpotifyPodcastShow], episodes: [SpotifyPodcastEpisode]) -> SearchResponse {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return SearchResponse() }
        func matches(_ text: String) -> Bool {
            text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
        func select<S: Sequence>(_ values: S, id: (S.Element) -> String,
                                 text: (S.Element) -> String) -> [S.Element] {
            var seen = Set<String>()
            var hits: [S.Element] = []
            for item in values where matches(text(item)) && seen.insert(id(item)).inserted {
                hits.append(item)
                if hits.count == 50 { break }
            }
            return hits
        }
        func shelf(_ kind: String) -> [CardItem] {
            select(cards.lazy.filter { $0.kind == kind }, id: { $0.id }, text: { $0.title + " " + $0.subtitle })
        }
        let songs = select(tracks.joined(), id: { $0.id }, text: { $0.title + " " + $0.artist })
        let programs = select(shows + episodes.compactMap(\.show), id: { $0.id }, text: { $0.title + " " + $0.publisher })
        let clips = select(episodes, id: { $0.id }, text: { $0.title + " " + ($0.show?.title ?? "") })
        return SearchResponse(query: term, tracks: songs, albums: shelf("album"), artists: shelf("artist"),
                              playlists: shelf("playlist"), podcasts: SpotifyPodcastMatches(shows: programs, episodes: clips))
    }
}

struct ArtistSearchPage {
    let artists: [CardItem]
    let continuation: String?

    static func name(_ name: String, startsWith query: String) -> Bool {
        name.range(of: query, options: [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    static func ranked(_ artists: [CardItem], for query: String) -> [CardItem] {
        var seen = Set<String>()
        let unique = artists.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
        guard !query.isEmpty else { return unique }
        let (prefix, other) = unique.reduce(into: ([CardItem](), [CardItem]())) { groups, artist in
            if name(artist.title, startsWith: query) {
                groups.0.append(artist)
            } else {
                groups.1.append(artist)
            }
        }
        return prefix + other
    }
}

struct YtmHomeResponse: Codable, Hashable {
    var quickPicks: [TrackItem] = []
    var shelves: [ShelfItem] = []

    enum CodingKeys: String, CodingKey {
        case quickPicks = "quick_picks"
        case shelves
    }
}

struct SpotifyHomeResponse: Codable, Hashable {
    var greeting: String = ""
    var recommendedTracks: [TrackItem] = []
    var recentlyPlayed: [TrackItem] = []
    var shelves: [ShelfItem] = []

    enum CodingKeys: String, CodingKey {
        case greeting
        case recommendedTracks = "recommended_tracks"
        case recentlyPlayed = "recently_played"
        case shelves
    }
}

struct SpotifyLibraryResponse: Codable, Hashable {
    var likedTotal: Int = 0
    var likedTracks: [TrackItem] = []
    var playlists: [CardItem] = []

    enum CodingKeys: String, CodingKey {
        case likedTotal = "liked_total"
        case likedTracks = "liked_tracks"
        case playlists
    }
}

struct YtmLibraryResponse: Codable, Hashable {
    var liked: [TrackItem] = []
    var playlists: [CardItem] = []
}

struct ArtistReleaseItem: Codable, Hashable, Identifiable {
    var id: String = ""
    var title: String = ""
    var releaseType: String = "Album"
    var year: Int? = nil
    var thumb: String? = nil
    var trackCount: Int? = nil

    var localizedType: String {
        switch releaseType.uppercased() {
        case "SINGLE": return "Đĩa đơn"
        case "EP": return "EP"
        case "COMPILATION": return "Tuyển tập"
        default: return "Album"
        }
    }

    var subtitleText: String {
        if let year, year > 0 {
            return "\(localizedType) · \(year)"
        }
        return localizedType
    }

    var asCard: CardItem {
        CardItem(title: title, subtitle: subtitleText, thumb: thumb, kind: "album", id: id)
    }
}

struct ArtistSocialLink: Codable, Hashable, Identifiable {
    var name: String = ""
    var url: String = ""

    var id: String { "\(name):\(url)" }
}

struct ArtistProfileDetail: Codable, Hashable {
    var headerImage: String? = nil
    var avatarImage: String? = nil
    var galleryImages: [String] = []
    var verified: Bool = false
    var monthlyListeners: Int64? = nil
    var followers: Int64? = nil
    var isFollowed: Bool = false
    var biography: String = ""
    var popularReleases: [ArtistReleaseItem] = []
    var albums: [ArtistReleaseItem] = []
    var singles: [ArtistReleaseItem] = []
    var compilations: [ArtistReleaseItem] = []
    var featuring: [CardItem] = []
    var relatedArtists: [CardItem] = []
    var externalLinks: [ArtistSocialLink] = []

    var allReleases: [ArtistReleaseItem] {
        var seen = Set<String>()
        var result: [ArtistReleaseItem] = []
        for item in (popularReleases + albums + singles + compilations) {
            if !item.id.isEmpty && seen.insert(item.id).inserted {
                result.append(item)
            }
        }
        return result
    }

    var earliestReleaseYear: Int? {
        allReleases.compactMap(\.year).filter { $0 > 1900 }.min()
    }
}

struct CollectionDetail: Codable, Hashable, Identifiable {
    var id: String = ""
    var kind: String = ""
    var title: String = ""
    var subtitle: String = ""
    var thumb: String? = nil
    var tracks: [TrackItem] = []
    var platform: PlatformMode = .YOUTUBE
    var playlistDescription: String? = nil
    var playlistPublic: Bool?
    var playlistEpisodes: [SpotifyPodcastEpisode]?
    var playlistOrder: [String]?
    var spotifyOwnerID: String?
    var artistProfile: ArtistProfileDetail? = nil

    var playlistCard: CardItem {
        CardItem(title: title, subtitle: subtitle, thumb: thumb, kind: kind, id: id, spotifyOwnerID: spotifyOwnerID)
    }

    var artistShareURL: URL? {
        guard kind == "artist", platform == .SPOTIFY else { return nil }
        let clean = id.hasPrefix("spotify:artist:") ? String(id.dropFirst("spotify:artist:".count)) : id
        guard clean.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://open.spotify.com/artist/\(clean)")
    }

    var playlistShareURL: URL? {
        guard kind == "playlist" else { return nil }
        if platform == .SPOTIFY {
            let playlistID = id.hasPrefix("spotify:playlist:") ? String(id.dropFirst("spotify:playlist:".count)) : id
            guard playlistID.range(of: #"^[A-Za-z0-9]{22}$"#, options: .regularExpression) != nil else { return nil }
            return URL(string: "https://open.spotify.com/playlist/\(playlistID)")
        }
        let playlistID = id.hasPrefix("VL") ? String(id.dropFirst(2)) : id
        guard playlistID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              playlistID != "LM" else { return nil }
        return URL(string: "https://music.youtube.com/playlist?list=\(playlistID)")
    }
}

struct LyricWord: Codable, Hashable, Identifiable {
    var startMs: Int64 = 0
    var durMs: Int64 = 0
    var text: String = ""
    var isBg: Bool = false

    var id: String { "\(startMs):\(isBg ? 1 : 0):\(text)" }

    static func estimated(text: String, startMs: Int64, endMs: Int64) -> [Self] {
        let parts = text.split(whereSeparator: { $0.isWhitespace })
        let total = parts.reduce(0) { $0 + $1.count }
        guard total > 0, endMs > startMs else { return [] }
        let span = endMs - startMs
        var consumed = 0
        var cursor = startMs
        return parts.map { part in
            consumed += part.count
            let next = consumed == total ? endMs : startMs + Int64(Double(span) * (Double(consumed) / Double(total)))
            defer { cursor = next }
            return Self(startMs: cursor, durMs: max(next - cursor, 1), text: String(part))
        }
    }

    enum CodingKeys: String, CodingKey {
        case startMs = "start_ms"
        case durMs = "dur_ms"
        case text
        case isBg = "is_bg"
    }
}

struct LyricLine: Codable, Hashable, Identifiable {
    var startMs: Int64 = 0
    var endMs: Int64 = 0
    var text: String = ""
    var translation: String? = nil
    var words: [LyricWord] = []
    var instrumental: Bool = false
    var agent: String? = nil

    var id: String { "\(startMs):\(endMs):\(instrumental ? 1 : 0):\(text)" }

    enum CodingKeys: String, CodingKey {
        case startMs = "start_ms"
        case endMs = "end_ms"
        case text, translation, words, instrumental, agent
    }
}

struct LyricsResponse: Codable, Hashable {
    var lines: [LyricLine] = []
    var plain: String? = nil
    var source: String? = nil
    var isWordSynced: Bool = false
    var badgeTag: String? = nil
    var reportedDurationMs: Int64? = nil
    /// True when `lines` were evenly synthesized from plain text (eligible for background AI forced-alignment).
    var isSynthesizedPlain: Bool = false

    enum CodingKeys: String, CodingKey {
        case lines, plain, source
        case isWordSynced = "is_word_synced"
        case badgeTag = "badge_tag"
    }

    func activeLineIndex(at positionMs: Int64) -> Int? {
        lines.lastIndex { $0.startMs <= positionMs }
    }

    /// Returns the currently singing line index, or `nil` once a vocal line has finished (`endMs + 650ms`)
    /// during an instrumental gap/outro so the UI never stays stuck lit on a finished lyric line.
    func liveActiveLineIndex(at positionMs: Int64) -> Int? {
        guard let idx = activeLineIndex(at: positionMs) else { return nil }
        let line = lines[idx]
        if !line.instrumental && line.endMs > line.startMs && positionMs > line.endMs + 650 {
            return nil
        }
        return idx
    }

    var plainPreviewLines: [String] {
        let plainLines = (plain ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(plainLines.prefix(4))
    }
}

struct ResolvedAudio: Hashable, Identifiable {
    var url: String = ""
    var codec: String = ""
    var lossless: Bool = false
    var bitDepth: Int? = nil
    var sampleRate: Int? = nil
    var bitrateKbps: Int? = nil
    var sourceLabel: String = ""
    var sourceId: AudioSourceId = .YOUTUBE
    var durationMs: Int64 = 0
    var isHls: Bool = false
    var isLocal: Bool = false
    var sizeBytes: Int64? = nil
    var channels: Int? = 2
    var streamHost: String? = nil
    var resolveMs: Int64 = 0
    var httpHeaders: [String: String] = [:]
    /// Resolved YouTube video ID when playback matched a YouTube Music stream (shared with LyricsEngine for AI alignment).
    var resolvedVideoId: String? = nil

    var id: String { "\(sourceId.rawValue):\(url)" }

    func qualityBadge() -> String {
        if isLocal && !lossless {
            return codec.isEmpty ? "Offline" : codec
        }
        var out = ""
        if lossless {
            out += codec.isEmpty ? "FLAC" : codec
            if let b = bitDepth, let sr = sampleRate, sr > 0 {
                out += String(format: " %db/%.1fk", b, Double(sr) / 1000.0)
            }
        } else {
            out += codec.isEmpty ? "HQ" : codec
            if let br = bitrateKbps, br > 0 {
                out += " \(br)k"
            }
        }
        if isLocal {
            out += " · Offline"
        }
        return out
    }
}

struct ResolveTraceEntry: Hashable, Identifiable {
    var sourceId: AudioSourceId
    var sourceName: String
    var elapsedMs: Int64
    var matched: Bool
    var outcome: String

    var id: String { sourceId.rawValue }
}

struct ResolveResult: Hashable {
    var selected: ResolvedAudio
    var candidates: [ResolvedAudio] = []
    var trace: [ResolveTraceEntry] = []
    var totalMs: Int64 = 0
}

enum NowPlayingInnerTab: String, CaseIterable, Hashable {
    case PLAYER = "TRÌNH PHÁT"
    case UP_NEXT = "TIẾP THEO"
    case LYRICS = "LỜI BÀI HÁT"
}

struct SpotifyRecentDay<Item>: Identifiable {
    let id: Date?
    let items: [Item]

    static func grouped(_ items: [Item], calendar: Calendar = .current,
                        date: (Item) -> Date?) -> [Self] {
        let ordered = items.sorted { (date($0) ?? .distantPast) > (date($1) ?? .distantPast) }
        let groups = Dictionary(grouping: ordered) { date($0).map { calendar.startOfDay(for: $0) } }
        return groups.keys.sorted { ($0 ?? .distantPast) > ($1 ?? .distantPast) }
            .map { Self(id: $0, items: groups[$0] ?? []) }
    }
}

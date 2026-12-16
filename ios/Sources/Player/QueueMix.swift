import Foundation

enum QueueMix: Hashable {
    case similar, ai, artist, album, mood(String), genre(String)

    static let moods = ["Chill", "Energy", "Focus", "Late Night", "Melancholic", "Workout", "Romance", "Party"]
    static let genres = ["Pop", "V-Pop", "Ballad", "Indie", "R&B", "Hip-Hop", "EDM", "Lo-Fi", "Rock", "Jazz"]

    var title: String {
        switch self {
        case .similar: return "Tương tự"
        case .ai: return "AI Mix"
        case .artist: return "Nghệ sĩ"
        case .album: return "Album"
        case .mood(let value), .genre(let value): return value
        }
    }

    func query(for seed: TrackItem) -> String {
        switch self {
        case .similar, .ai: return seed.artist.isEmpty ? seed.title : seed.artist
        case .artist: return seed.artist
        case .album: return [seed.album, seed.artist].compactMap { $0 }.joined(separator: " ")
        case .mood(let value), .genre(let value): return value
        }
    }

    func candidates(_ tracks: [TrackItem], seed: TrackItem, excluding: [TrackItem]) -> [TrackItem] {
        let artist = Self.key(seed.artist)
        let album = seed.album.map(Self.key)
        var seen = Set(excluding.map(\.id))
        seen.insert(seed.id)
        let eligible = tracks.filter { track in
            guard !track.id.isEmpty, track.isSpotify == seed.isSpotify else { return false }
            switch self {
            case .artist:
                guard !artist.isEmpty, Self.key(track.artist) == artist else { return false }
            case .album:
                guard let album, !album.isEmpty, track.album.map(Self.key) == album else { return false }
            default:
                break
            }
            return seen.insert(track.id).inserted
        }
        guard self == .ai else { return Array(eligible.prefix(30)) }

        let byArtist = Dictionary(grouping: eligible) { Self.key($0.artist) }
        var artistOrder: [String] = []
        var seenArtists = Set<String>()
        for track in eligible where seenArtists.insert(Self.key(track.artist)).inserted {
            artistOrder.append(Self.key(track.artist))
        }
        var diversified: [TrackItem] = []
        let rounds = byArtist.values.map(\.count).max() ?? 0
        for round in 0..<rounds {
            for name in artistOrder {
                if let matches = byArtist[name], round < matches.count {
                    diversified.append(matches[round])
                    if diversified.count == 30 { return diversified }
                }
            }
        }
        return diversified
    }

    private static func key(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

import Foundation

enum PlaylistSuggestions {
    static func candidates(_ sources: [TrackItem], excluding tracks: [TrackItem], mode: PlatformMode) -> [TrackItem] {
        var seen = Set(tracks.map(\.libraryKey))
        return sources.filter {
            $0.libraryPlatform == mode && !$0.id.isEmpty && !$0.title.isEmpty && seen.insert($0.libraryKey).inserted
        }
    }

    static func page(_ candidates: [TrackItem], offset: Int) -> [TrackItem] {
        guard !candidates.isEmpty else { return [] }
        return (0..<min(5, candidates.count)).map { candidates[(offset + $0) % candidates.count] }
    }
}

enum PlaylistEditError: LocalizedError {
    case changed, ambiguous, partial

    var errorDescription: String? {
        switch self {
        case .changed: return "Danh sách đã thay đổi hoặc chưa tải đủ. Hãy tải lại trước khi chỉnh sửa."
        case .ambiguous: return "Không thể xác định riêng từng bản trùng lặp. Hãy kiểm tra lại các mục đã chọn."
        case .partial: return "Chưa thể xác nhận toàn bộ thay đổi. Hãy tải lại danh sách để kiểm tra trước khi sửa tiếp."
        }
    }
}

struct PlaylistEditPlan {
    struct Move: Equatable {
        let from: Int
        let before: Int
    }

    let removed: [String]
    let moves: [Move]

    init(original: [String], desired: [String]) throws {
        let counts = Dictionary(grouping: original, by: { $0 }).mapValues(\.count)
        let remaining = Dictionary(grouping: desired, by: { $0 }).mapValues(\.count)
        for (id, count) in remaining {
            guard counts[id] == count else { throw PlaylistEditError.ambiguous }
        }
        var seen = Set<String>()
        removed = original.filter { remaining[$0] == nil && seen.insert($0).inserted }
        var current = original.filter { remaining[$0] != nil }
        var steps: [Move] = []
        for i in desired.indices where current[i] != desired[i] {
            guard let j = current[i...].firstIndex(of: desired[i]) else { throw PlaylistEditError.changed }
            if let destination = desired[i...].firstIndex(of: current[i]), destination > i + 1,
               current[(i + 1)...destination].elementsEqual(desired[i..<destination]) {
                steps.append(Move(from: i, before: destination + 1))
                current.insert(current.remove(at: i), at: destination)
            } else {
                steps.append(Move(from: j, before: i))
                current.insert(current.remove(at: j), at: i)
            }
        }
        moves = steps
    }
}

struct PlaylistDraftItem: Identifiable {
    let id: Int
    let track: TrackItem?
    let episode: SpotifyPodcastEpisode?

    var uri: String {
        if let track { return track.isSpotify ? "spotify:track:\(track.spotifyTrackId)" : track.id }
        return "spotify:episode:\(episode?.id ?? "")"
    }

    static func items(tracks: [TrackItem], episodes: [SpotifyPodcastEpisode], order: [String]? = nil) -> [Self] {
        let rows = tracks.enumerated().map { Self(id: $0.offset, track: $0.element, episode: nil) }
            + episodes.enumerated().map { Self(id: tracks.count + $0.offset, track: nil, episode: $0.element) }
        guard let order, order.count == rows.count else { return rows }
        var groups = Dictionary(grouping: rows.reversed(), by: \.uri)
        let sorted = order.compactMap { groups[$0]?.popLast() }
        return sorted.count == rows.count ? sorted : rows
    }
}

// Keep the identity of later rows when an earlier item is removed, including repeated tracks.
struct PlaylistRowIndex: Identifiable {
    struct ID: Hashable {
        let key: String
        let occurrence: Int
    }

    let id: ID
    let index: Int

    static func rows<Item>(_ items: [Item], by key: KeyPath<Item, String>) -> [Self] {
        var counts: [String: Int] = [:]
        return items.enumerated().map { index, item in
            let value = item[keyPath: key]
            let occurrence = counts[value, default: 0]
            counts[value] = occurrence + 1
            return Self(id: ID(key: value, occurrence: occurrence), index: index)
        }
    }
}

enum PlaylistDeleteSwipe {
    static let width: CGFloat = 82

    static func distance(wasOpen: Bool, translation: CGFloat, rowWidth: CGFloat) -> CGFloat {
        min(max(0, rowWidth), max(0, (wasOpen ? width : 0) - translation))
    }

    static func commits(wasOpen: Bool, translation: CGFloat, rowWidth: CGFloat) -> Bool {
        guard rowWidth > width, translation < 0 else { return false }
        let drag = distance(wasOpen: wasOpen, translation: translation, rowWidth: rowWidth)
        return drag >= max(width + 32, rowWidth * 0.62)
    }

    static func opens(wasOpen: Bool, translation: CGFloat, projected: CGFloat) -> Bool {
        let movement = translation < 0 ? min(translation, projected) : max(translation, projected)
        if wasOpen { return translation < 12 || movement < width / 2 }
        return translation <= -12 && movement <= -width / 2
    }
}

struct MixedPlaylistQueue {
    private(set) var rows: [PlaylistDraftItem]
    private(set) var index: Int
    private var original: [PlaylistDraftItem]
    var current: PlaylistDraftItem { rows[index] }

    init?(_ items: [PlaylistDraftItem], startingAt id: Int? = nil, shuffle: Bool = false) {
        guard items.contains(where: { $0.track != nil }), items.contains(where: { $0.episode != nil }),
              let first = id ?? items.first?.id, let position = items.firstIndex(where: { $0.id == first }) else { return nil }
        original = items
        rows = items
        index = position
        if shuffle {
            if id == nil { rows.shuffle() }
            else { setShuffle(true) }
        }
    }

    mutating func setShuffle(_ enabled: Bool) {
        if enabled {
            rows[(index + 1)...].shuffle()
        } else {
            let id = current.id
            rows = original
            index = rows.firstIndex { $0.id == id } ?? 0
        }
    }

    mutating func select(_ position: Int) -> Bool {
        guard rows.indices.contains(position) else { return false }
        index = position
        return true
    }

    mutating func append(_ track: TrackItem) {
        let row = PlaylistDraftItem(id: original.count, track: track, episode: nil)
        original.append(row)
        rows.append(row)
    }
}

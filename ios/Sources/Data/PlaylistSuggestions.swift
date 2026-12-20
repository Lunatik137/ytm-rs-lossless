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

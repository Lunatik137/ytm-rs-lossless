import Foundation

struct PodcastClipRange: Codable, Equatable {
    private(set) var start: Int
    private(set) var end: Int

    init(position: Int, duration: Int) {
        let duration = max(duration, 1)
        start = min(max(position, 0), max(0, duration - 15))
        end = min(start + 15, duration)
    }

    mutating func trimStart(to time: Int) {
        start = min(max(time, 0), end - 1)
    }

    mutating func trimEnd(to time: Int, duration: Int) {
        end = max(start + 1, min(time, duration))
    }
}

struct SavedPodcastClip: Codable, Identifiable, Equatable {
    var id = UUID()
    let episodeID: String
    let isPreview: Bool
    let range: PodcastClipRange
}

struct PodcastPlaybackQueue {
    let startsInAudioMode: Bool
    private(set) var upcoming: [SpotifyPodcastEpisode] = []
    private var current: SpotifyPodcastEpisode?
    private var previous: [SpotifyPodcastEpisode] = []
    private var excluded: Set<String> = []

    init(current: SpotifyPodcastEpisode? = nil, playlist: [SpotifyPodcastEpisode]? = nil) {
        startsInAudioMode = playlist != nil
        self.current = current
        guard let current else { return }
        excluded.insert(current.id)
        guard let playlist else { return }
        let start = playlist.firstIndex { $0.id == current.id }.map { $0 + 1 } ?? 0
        append(Array(playlist.dropFirst(start) + playlist.prefix(start)), videoSession: false)
    }

    func relatedShorts(currentID: String, recommendations: [SpotifyPodcastEpisode]) -> [SpotifyPodcastEpisode] {
        let videos = upcoming.filter(\.hasVideo)
        let ordered = Array(videos.prefix(3)) + recommendations + Array(videos.dropFirst(3))
        var seen: Set<String> = [currentID]
        return Array(ordered.filter { $0.hasVideo && seen.insert($0.id).inserted }.prefix(8))
    }

    mutating func append(_ episodes: [SpotifyPodcastEpisode], videoSession: Bool) {
        for episode in episodes where !videoSession || episode.hasVideo || episode.videoAvailable == nil {
            if excluded.insert(episode.id).inserted { upcoming.append(episode) }
        }
    }

    mutating func enqueue(_ episode: SpotifyPodcastEpisode) {
        if let existing = upcoming.firstIndex(where: { $0.id == episode.id }) {
            upcoming.remove(at: existing)
        }
        excluded.insert(episode.id)
        upcoming.append(episode)
    }

    mutating func move(from source: Int, to destination: Int) {
        guard source != destination, upcoming.indices.contains(source), upcoming.indices.contains(destination) else { return }
        let episode = upcoming.remove(at: source)
        upcoming.insert(episode, at: destination)
    }

    mutating func take(id: String) -> SpotifyPodcastEpisode? {
        guard let index = upcoming.firstIndex(where: { $0.id == id }) else { return nil }
        if let current { previous.append(current) }
        current = upcoming.remove(at: index)
        return current
    }

    mutating func goBack() -> SpotifyPodcastEpisode? {
        guard let prior = previous.popLast() else { return nil }
        if let current { upcoming.insert(current, at: 0) }
        current = prior
        return prior
    }
}

import Combine
import Foundation

@MainActor
final class SpotifyPodcastStore: ObservableObject {
    private let engine: SpotifyEngine
    private var followingRevision = 0
    private var episodeRevision = 0
    @Published private(set) var sessionID = UUID()
    @Published private(set) var signedIn = false
    @Published private(set) var feed: SpotifyPodcastFeed?
    @Published private(set) var followed: [SpotifyPodcastShow]?
    @Published private(set) var latest: [SpotifyPodcastEpisode] = []
    @Published private(set) var savedEpisodeIDs: Set<String> = []
    @Published private(set) var writingEpisodeIDs: Set<String> = []
    @Published private(set) var loadingFeed = false
    @Published private(set) var loadingFollowing = false
    @Published private(set) var saving = false
    @Published private(set) var feedFailed = false
    @Published private(set) var followingFailed = false

    init(engine: SpotifyEngine) {
        self.engine = engine
    }

    func reset(signedIn: Bool) {
        self.signedIn = signedIn
        feed = nil
        followed = nil
        latest = []
        savedEpisodeIDs = []
        writingEpisodeIDs = []
        feedFailed = false
        followingFailed = false
        loadingFeed = false
        loadingFollowing = false
        saving = false
        sessionID = UUID()
    }

    func refreshFeed() async {
        guard !loadingFeed else { return }
        let session = sessionID
        loadingFeed = true
        defer { if session == sessionID { loadingFeed = false } }
        do {
            let result = try await engine.podcastDiscovery()
            guard session == sessionID, !Task.isCancelled else { return }
            feed = result
            feedFailed = false
        } catch {
            guard session == sessionID, !Task.isCancelled else { return }
            feedFailed = true
        }
    }

    func refreshFollowing() async {
        guard signedIn, !loadingFollowing, !saving else { return }
        let session = sessionID
        let revision = followingRevision
        loadingFollowing = true
        defer { if session == sessionID && revision == followingRevision { loadingFollowing = false } }
        do {
            let shows = try await engine.followedPodcasts()
            guard session == sessionID, revision == followingRevision, !Task.isCancelled else { return }
            followed = shows
            followingFailed = false
            let ids = Set(shows.map(\.id))
            latest = latest.filter { episode in episode.show.map { ids.contains($0.id) } ?? false }

            if let episodes = try? await engine.latestPodcastEpisodes(for: shows),
               session == sessionID, revision == followingRevision, !Task.isCancelled {
                latest = episodes
            }
        } catch {
            guard session == sessionID, revision == followingRevision, !Task.isCancelled else { return }
            followingFailed = true
        }
    }

    func search(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        let matches = offset == 0 ? (feed?.shows ?? []).filter { SpotifyPublicPodcasts.matches($0, query: query) } : []
        do {
            let page = try await engine.searchPodcastShows(query, offset: offset)
            var ids = Set<String>()
            return SpotifyPodcastPage(items: (page.items + matches).filter { ids.insert($0.id).inserted },
                                      nextOffset: page.nextOffset)
        } catch {
            try Task.checkCancellation()
            guard !matches.isEmpty else { throw error }
            return SpotifyPodcastPage(items: matches, nextOffset: nil)
        }
    }

    func episodes(for show: SpotifyPodcastShow, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        try await engine.podcastEpisodes(for: show, offset: offset)
    }

    func showDetails(_ show: SpotifyPodcastShow) async throws -> SpotifyPodcastShow {
        try await engine.podcastShow(show)
    }

    func refreshSavedEpisodes(_ episodes: [SpotifyPodcastEpisode]) async {
        guard signedIn, !episodes.isEmpty else { return }
        let session = sessionID
        let revision = episodeRevision
        let ids = Array(episodes.map(\.id).filter { !writingEpisodeIDs.contains($0) }.prefix(40))
        guard let saved = try? await engine.savedPodcastEpisodeIDs(ids),
              session == sessionID, revision == episodeRevision, !Task.isCancelled else { return }
        savedEpisodeIDs.subtract(ids)
        savedEpisodeIDs.formUnion(saved)
    }

    func toggleSavedEpisode(_ episode: SpotifyPodcastEpisode) async throws {
        guard signedIn, writingEpisodeIDs.insert(episode.id).inserted else { return }
        episodeRevision &+= 1
        let session = sessionID
        defer { if session == sessionID { writingEpisodeIDs.remove(episode.id) } }
        let shouldSave = !savedEpisodeIDs.contains(episode.id)
        try await engine.setPodcastLibrary([episode.id], type: "episode", saved: shouldSave)
        guard session == sessionID else { throw CancellationError() }
        if shouldSave { savedEpisodeIDs.insert(episode.id) } else { savedEpisodeIDs.remove(episode.id) }
    }

    func isFollowing(_ show: SpotifyPodcastShow) -> Bool {
        followed?.contains { $0.id == show.id } == true
    }

    func setFollowing(_ shows: [SpotifyPodcastShow], following: Bool) async throws {
        guard signedIn, !saving else { throw URLError(.userAuthenticationRequired) }
        guard !shows.isEmpty else { return }
        let session = sessionID
        // A library refresh may have started before the write was sent.
        followingRevision &+= 1
        loadingFollowing = false
        saving = true
        defer {
            if session == sessionID {
                saving = false
                Task { await refreshFollowing() }
            }
        }
        for index in stride(from: 0, to: shows.count, by: 40) {
            guard session == sessionID else { throw CancellationError() }
            let batch = shows[index..<min(index + 40, shows.count)]
            try await engine.setPodcastLibrary(batch.map(\.id), type: "show", saved: following)
            guard session == sessionID else { throw CancellationError() }
            let ids = Set(batch.map(\.id))
            let otherShows = (followed ?? []).filter { !ids.contains($0.id) }
            followed = following ? Array(batch) + otherShows : otherShows
            if !following {
                latest = latest.filter { episode in episode.show.map { !ids.contains($0.id) } ?? false }
            }
        }
    }
}

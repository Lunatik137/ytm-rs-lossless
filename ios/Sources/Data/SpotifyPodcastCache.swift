import Foundation

struct PodcastFeedSnapshot {
    private var sessionID: UUID?
    private var feed: SpotifyPodcastFeed?

    func isPinned(to session: UUID) -> Bool { sessionID == session }

    mutating func capture(_ current: SpotifyPodcastFeed?, session: UUID) {
        guard let current, !current.episodes.isEmpty else { return }
        sessionID = session
        feed = current
    }

    mutating func receive(_ current: SpotifyPodcastFeed?, session: UUID, browsing: Bool, previewing: Bool) {
        guard !isPinned(to: session) || (!browsing && !previewing) else { return }
        capture(current, session: session)
    }

    func displayed(_ current: SpotifyPodcastFeed?, session: UUID) -> SpotifyPodcastFeed? {
        sessionID == session ? feed ?? current : current
    }
}

struct SpotifyPodcastCache {
    struct Snapshot: Codable {
        let feed: SpotifyPodcastFeed
        let fetchedAt: Date
    }

    let file: URL

    private struct PersonalSnapshot: Codable {
        let scope: String
        let feed: SpotifyPodcastFeed
    }

    private var personalFile: URL { file.appendingPathExtension("personal") }

    func personalizedFeed(for scope: String) -> SpotifyPodcastFeed? {
        guard !scope.isEmpty, let data = try? Data(contentsOf: personalFile),
              let saved = try? JSONDecoder().decode(PersonalSnapshot.self, from: data),
              saved.scope == scope, saved.feed.fromHome, !saved.feed.episodes.isEmpty else { return nil }
        return saved.feed
    }

    func savePersonalized(_ feed: SpotifyPodcastFeed, for scope: String) {
        guard !scope.isEmpty, feed.fromHome, !feed.episodes.isEmpty,
              let data = try? JSONEncoder().encode(PersonalSnapshot(scope: scope, feed: feed)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: personalFile, options: .atomic)
    }

    func clearPersonalized() {
        try? FileManager.default.removeItem(at: personalFile)
    }

    func read() -> Snapshot? {
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              !snapshot.feed.fromHome else { return nil }
        return snapshot
    }

    func write(_ snapshot: Snapshot) {
        guard !snapshot.feed.fromHome, let data = try? JSONEncoder().encode(snapshot) else { return }
        if snapshot.feed.episodes.isEmpty, let previous = read(), !previous.feed.episodes.isEmpty { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

@MainActor
final class PodcastRefresh {
    private var task: Task<Void, Never>?
    private var generation = 0
    private var lastAttempt: Date?
    private var lastSuccess: Date?
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    func invalidate(fetchedAt: Date? = nil) {
        generation += 1
        task?.cancel()
        task = nil
        lastAttempt = nil
        lastSuccess = fetchedAt
    }

    func load(force: Bool, maxAge: TimeInterval = 900, operation: @escaping @MainActor () async -> Bool) async {
        if let task {
            await task.value
            return
        }
        let started = now()
        if !force {
            if let lastSuccess, (0..<maxAge).contains(started.timeIntervalSince(lastSuccess)) { return }
            if let lastAttempt, (0..<30).contains(started.timeIntervalSince(lastAttempt)) { return }
        }
        lastAttempt = started
        let generation = self.generation
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let succeeded = await operation()
            guard let self, self.generation == generation else { return }
            if succeeded { self.lastSuccess = self.now() }
            self.task = nil
        }
        self.task = task
        await task.value
    }
}

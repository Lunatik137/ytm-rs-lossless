import Combine
import Foundation
import AVFoundation

@MainActor
final class SpotifyPodcastStore: ObservableObject {
    private let engine: SpotifyEngine
    private var followingRevision = 0
    private var episodeRevision = 0
    private var previewTask: Task<Void, Never>?
    private var previewCompletion: AnyCancellable?
    private var previewStatus: AnyCancellable?
    private var previewItemStatus: AnyCancellable?
    private var captionOutput: AVPlayerItemLegibleOutput?
    private var captionReceiver: PodcastPreviewCaptionReceiver?
    @Published private(set) var previewPlayer: AVPlayer?
    @Published private(set) var previewID: String?
    @Published private(set) var previewMuted = true
    @Published private(set) var previewPlaying = false
    @Published private(set) var previewCaption = ""
    @Published private(set) var previewError: String?
    @Published private(set) var previewFailedID: String?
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
        stopPreview()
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

    func togglePreviewSound(_ episode: SpotifyPodcastEpisode, beforeSound: () -> Void) {
        if previewID == episode.id {
            if previewMuted { beforeSound() }
            setPreviewMuted(!previewMuted)
        } else {
            beforeSound()
            startPreview(episode, muted: false)
        }
    }

    func startPreview(_ episode: SpotifyPodcastEpisode, muted: Bool = true) {
        guard previewID != episode.id else { return }
        stopPreview()
        setPreviewMuted(muted)
        previewFailedID = nil
        previewError = nil
        previewID = episode.id
        previewTask = Task {
            do {
                let url: URL
                if let existing = episode.previewURL {
                    url = existing
                } else if let fetched = try await engine.podcastPreview(episode).previewURL {
                    url = fetched
                } else {
                    throw URLError(.resourceUnavailable)
                }
                guard !Task.isCancelled, previewID == episode.id else { return }
                playPreview(url)
            } catch {
                guard !Task.isCancelled, previewID == episode.id else { return }
                stopPreview()
                previewFailedID = episode.id
                previewError = "Tập này chưa có bản nghe thử khả dụng."
            }
        }
    }

    func mutePreview() { setPreviewMuted(true) }

    private func setPreviewMuted(_ muted: Bool) {
        guard previewMuted != muted else { return }
        previewMuted = muted
        previewPlayer?.isMuted = muted
    }

    func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewCompletion = nil
        previewStatus = nil
        previewItemStatus = nil
        captionOutput = nil
        captionReceiver = nil
        previewPlayer?.pause()
        previewPlayer = nil
        previewID = nil
        previewMuted = true
        previewPlaying = false
        previewCaption = ""
    }

    private func playPreview(_ url: URL) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = previewMuted
        previewPlayer = player
        let receiver = PodcastPreviewCaptionReceiver { [weak self, weak item] text in
            guard let item, self?.previewPlayer?.currentItem === item else { return }
            self?.previewCaption = text
        }
        captionOutput = receiver.attach(to: item)
        captionReceiver = receiver
        previewStatus = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self, weak item] state in
            guard let item, self?.previewPlayer?.currentItem === item else { return }
            self?.previewPlaying = state == .playing
        }
        previewItemStatus = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            guard status == .failed, let self, let item, self.previewPlayer?.currentItem === item else { return }
            let id = self.previewID
            self.stopPreview()
            self.previewFailedID = id
            self.previewError = "Không phát được bản nghe thử."
        }
        let notifications = NotificationCenter.default
        previewCompletion = notifications.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .merge(with: notifications.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] notification in
                guard let self, let item, self.previewPlayer?.currentItem === item else { return }
                let id = self.previewID
                self.stopPreview()
                if notification.name == .AVPlayerItemFailedToPlayToEndTime {
                    self.previewFailedID = id
                    self.previewError = "Không phát được bản nghe thử."
                }
            }
        player.play()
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

final class PodcastPreviewCaptionReceiver: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    let update: (String) -> Void
    init(update: @escaping (String) -> Void) { self.update = update }

    @MainActor
    func attach(to item: AVPlayerItem) -> AVPlayerItemLegibleOutput {
        let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
        output.suppressesPlayerRendering = true
        output.setDelegate(self, queue: .main)
        item.add(output)
        Task { [weak item, weak self] in
            guard let asset = item?.asset,
                  let group = try? await asset.loadMediaSelectionGroup(for: .legible),
                  self != nil, let item,
                  item.currentMediaSelection.selectedMediaOption(in: group) == nil else { return }
            let localized = AVMediaSelectionGroup.mediaSelectionOptions(from: group.options, with: .current)
            if let option = localized.first ?? group.defaultOption ?? group.options.first {
                item.select(option, in: group)
            }
        }
        return output
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        update(strings.map(\.string).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

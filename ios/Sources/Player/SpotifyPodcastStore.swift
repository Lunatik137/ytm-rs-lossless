import Combine
import CryptoKit
import Foundation
import AVFoundation
import Network

@MainActor
final class SpotifyPodcastStore: ObservableObject {
    private struct FollowChange {
        let show: SpotifyPodcastShow
        let following: Bool
        let expiresAt: Date
    }

    private let engine: SpotifyEngine
    private let youtube: YtmEngine?
    private let rssPages = SpotifySearchCache<[SpotifyPodcastEpisode]>()
    private let network = NWPathMonitor()
    private var disconnected = false
    let transcriptReconnected = PassthroughSubject<Void, Never>()
    private let disk = PodcastTranscriptDisk(directory: URL.cachesDirectory.appendingPathComponent("Spotube/Transcripts"))

    func releaseTranscriptMemory() {
        transcriptCosts.removeAll()
        transcriptOrder.removeAll()
        previewSpeechCache.removeAll()
        apiTranscripts.removeAll()
        transcriptCache.removeAll()
    }

    func clearTranscripts() {
        releaseTranscriptMemory()
        Task { await disk.clear() }
    }

    private func transcriptKey(_ episode: SpotifyPodcastEpisode, preview: URL?) -> String {
        let identity = [cacheScope ?? "guest", episode.id, String(episode.durationMs),
                        preview?.absoluteString ?? "full"].joined(separator: "|")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func speechCache(for episode: SpotifyPodcastEpisode) -> (PodcastTranscriptDisk, String) {
        (disk, transcriptKey(episode, preview: nil) + "-speech")
    }

    private var transcriptCosts: [String: Int] = [:]
    private var transcriptOrder: [String] = []

    private func transcriptCost(_ cues: [PodcastPreviewCue]) -> Int {
        var total = cues.count * MemoryLayout<PodcastPreviewCue>.stride
        for cue in cues {
            total += cue.text.utf8.count + cue.timedWords.count * MemoryLayout<LyricWord>.stride
            for word in cue.timedWords { total += word.text.utf8.count }
        }
        return total
    }

    private func rememberClip(_ cues: [PodcastPreviewCue], for url: URL) {
        guard !cues.isEmpty, transcriptCost(cues) <= 100_000 else { return }
        if previewSpeechCache.count >= 3, let old = previewSpeechCache.keys.first {
            previewSpeechCache.removeValue(forKey: old)
        }
        previewSpeechCache[url] = cues
    }
    private let discoveryCache: SpotifyPodcastCache
    private let historyKey = "spotify_podcast_listening_history"
    private let feedRefresh = PodcastRefresh()
    private var feedSavedTask: Task<Void, Never>?
    private var followingSavedTask: Task<Void, Never>?
    private var cacheScope: String?
    private var publicSnapshot: SpotifyPodcastCache.Snapshot?
    private let followingRefresh = PodcastRefresh()
    private var followingRevision = 0
    private var pendingFollowChanges: [String: FollowChange] = [:]
    private var episodeRevision = 0
    private var previewTask: Task<Void, Never>?
    private var refreshedPreviews: [String: SpotifyPodcastEpisode] = [:]
    private var beforePreviewSound: (() -> Void)?
    @Published private(set) var unavailablePreviews: Set<String> = []
    @Published private(set) var previewHasVideo = false
    @Published private(set) var embeddedPreview: UUID?
    private var allowEmbeddedPreview = false
    private var silentPreviewStart: TimeInterval?
    private var silentVideoTask: Task<Void, Never>?
    private var previewCompletion: AnyCancellable?
    private var previewStatus: AnyCancellable?
    private var previewItemStatus: AnyCancellable?
    private var captionOutput: AVPlayerItemLegibleOutput?
    private var captionReceiver: PodcastPreviewCaptionReceiver?
    private var previewSpeechTask: Task<Void, Never>?
    private var speechURL: URL?
    private var previewSpeechEpisode: SpotifyPodcastEpisode?
    let transcriptUpdates = PassthroughSubject<(id: String, cues: [PodcastPreviewCue]), Never>()
    private var apiTranscripts = Set<String>()
    private var transcriptCache: [String: [PodcastPreviewCue]] = [:]
    @Published private(set) var embeddedPreviewSeconds: Double = 0
    private var previewSpeechCache: [URL: [PodcastPreviewCue]] = [:]
    @Published private(set) var previewPlayer: AVPlayer?
    @Published private(set) var previewID: String?
    private(set) var manualPreviewID: String?
    @Published private(set) var previewMuted = true
    @Published private(set) var previewPlaying = false
    @Published private(set) var previewCaption = ""
    @Published private(set) var previewSpeechCues: [PodcastPreviewCue] = []
    @Published private(set) var previewError: String?
    @Published private(set) var previewFailedID: String?
    @Published private(set) var sessionID = UUID()
    @Published private(set) var signedIn = false
    @Published private(set) var feed: SpotifyPodcastFeed?
    @Published private(set) var followed: [SpotifyPodcastShow]?
    @Published private(set) var latest: [SpotifyPodcastEpisode] = []
    @Published private(set) var listeningHistory: [SpotifyPodcastListeningEntry] = []
    @Published private(set) var playbackQueue = PodcastPlaybackQueue()
    @Published private(set) var loadingPlaybackQueue = false
    @Published private(set) var playbackQueueFailed = false
    @Published private(set) var playbackQueueOffset: Int?
    private var playbackQueueSeed: SpotifyPodcastEpisode?
    private var playbackQueueSession = UUID()
    @Published private(set) var savedEpisodeIDs: Set<String> = []
    @Published private(set) var episodePlaylistIDs: [String: Set<String>] = [:]

    func recordPlaylistAddition(_ playlistID: String, episodeID: String) {
        episodePlaylistIDs[episodeID, default: []].insert(playlistID)
    }

    func isSaved(_ episode: SpotifyPodcastEpisode, in library: PersonalLibrary) -> Bool {
        savedEpisodeIDs.contains(episode.id) || episodePlaylistIDs[episode.id]?.isEmpty == false ||
            library.playlists.contains { $0.contains(episode) }
    }
    @Published private(set) var writingEpisodeIDs: Set<String> = []
    @Published private(set) var loadingFeed = false
    @Published private(set) var loadingFollowing = false
    @Published private(set) var saving = false
    @Published private(set) var feedFailed = false
    @Published private(set) var followingFailed = false

    enum ScrollLocation: Hashable {
        case discovery, following, library
    }

    var scrollEpisodes: [ScrollLocation: String] = [:]

    init(engine: SpotifyEngine, youtube: YtmEngine? = nil,
         discoveryCache: SpotifyPodcastCache = SpotifyPodcastCache(
            file: URL.cachesDirectory.appendingPathComponent("Spotube/PodcastDiscovery.json")
         )) {
        self.engine = engine
        self.youtube = youtube
        self.discoveryCache = discoveryCache
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let restored = self.disconnected && online
                self.disconnected = !online
                guard restored else { return }
                self.transcriptReconnected.send(())
                if let episode = self.previewSpeechEpisode, self.previewSpeechCues.isEmpty {
                    self.previewSpeechTask?.cancel()
                    self.previewSpeechTask = nil
                    self.loadPreviewSpeech(episode, url: self.speechURL)
                }
            }
        }
        network.start(queue: .main)
        Task { [disk] in await disk.prune() }
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let entries = try? JSONDecoder().decode([SpotifyPodcastListeningEntry].self, from: data) {
            listeningHistory = entries
        }
    }

    deinit { network.cancel() }

    func clearListeningHistory() {
        listeningHistory = []
        UserDefaults.standard.removeObject(forKey: historyKey)
    }

    func recordListening(_ episode: SpotifyPodcastEpisode, progress: PodcastPlaybackProgress, force: Bool = false) {
        guard let entries = SpotifyPodcastListeningEntry.updating(listeningHistory, episode: episode, progress: progress, force: force) else { return }
        listeningHistory = entries
        if let data = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(data, forKey: historyKey) }
    }

    func reset(signedIn: Bool) {
        stopPreview()
        beginPlaybackQueue(nil)
        self.signedIn = signedIn
        let cached = discoveryCache.read()
        publicSnapshot = cached
        feedRefresh.invalidate(fetchedAt: signedIn ? nil : cached?.fetchedAt)
        followingRefresh.invalidate()
        feedSavedTask?.cancel()
        followingSavedTask?.cancel()
        cacheScope = signedIn ? engine.podcastCacheScope : nil
        if !signedIn { discoveryCache.clearPersonalized() }
        feed = signedIn ? cacheScope.flatMap { discoveryCache.personalizedFeed(for: $0) } : cached?.feed
        followed = nil
        pendingFollowChanges.removeAll()
        latest = []
        savedEpisodeIDs = []
        episodePlaylistIDs = [:]
        writingEpisodeIDs = []
        feedFailed = false
        followingFailed = false
        loadingFeed = false
        loadingFollowing = false
        saving = false
        scrollEpisodes.removeAll()
        resetPreviewAvailability()
        releaseTranscriptMemory()
        sessionID = UUID()
    }

    func beginPlaybackQueue(_ episode: SpotifyPodcastEpisode?, playlist: [SpotifyPodcastEpisode]? = nil) {
        playbackQueueSession = UUID()
        playbackQueueSeed = episode
        playbackQueue = PodcastPlaybackQueue(current: episode, playlist: playlist)
        playbackQueueOffset = playlist == nil && episode?.show != nil ? 0 : nil
        loadingPlaybackQueue = false
        playbackQueueFailed = false
        if playlist == nil, let episode, episode.show == nil {
            playbackQueue.append(feed?.videos ?? [], videoSession: episode.hasVideo)
        }
    }

    func loadPlaybackQueue() async {
        guard !loadingPlaybackQueue, let seed = playbackQueueSeed, let show = seed.show,
              let offset = playbackQueueOffset else { return }
        let session = playbackQueueSession
        loadingPlaybackQueue = true
        playbackQueueFailed = false
        defer {
            if session == playbackQueueSession { loadingPlaybackQueue = false }
        }
        var lastError: Error?
        for attempt in 0...1 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard session == playbackQueueSession, !Task.isCancelled else { return }
            }
            do {
                let page = try await episodes(for: show, offset: offset)
                guard session == playbackQueueSession, !Task.isCancelled else { return }
                playbackQueue.append(page.items, videoSession: seed.hasVideo)
                playbackQueueFailed = page.nextOffset == offset
                playbackQueueOffset = page.nextOffset.flatMap { $0 >= offset ? $0 : nil }
                return
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                lastError = error
            }
        }
        guard session == playbackQueueSession, !Task.isCancelled else { return }
        if lastError != nil {
            if playbackQueue.upcoming.isEmpty {
                if let rssItems = try? await PublisherTranscript(show: show).episodes(),
                   !rssItems.isEmpty, session == playbackQueueSession, !Task.isCancelled {
                    let filtered = rssItems.filter { $0.id != seed.id }
                    if !filtered.isEmpty {
                        playbackQueue.append(Array(filtered.prefix(20)), videoSession: seed.hasVideo)
                    }
                }
            }
            guard session == playbackQueueSession, !Task.isCancelled else { return }
            if playbackQueue.upcoming.isEmpty {
                let pool = latest + (feed?.episodes ?? []) + (feed?.videos ?? []) + listeningHistory.map(\.episode)
                let sameShow = pool.filter { $0.show?.id == show.id && $0.id != seed.id }
                let fallback = !sameShow.isEmpty ? sameShow : pool.filter { $0.id != seed.id }
                if !fallback.isEmpty {
                    playbackQueue.append(Array(fallback.prefix(15)), videoSession: seed.hasVideo)
                }
            }
            playbackQueueFailed = playbackQueue.upcoming.isEmpty
        }
    }

    func movePlaybackEpisode(from source: Int, to destination: Int) {
        playbackQueue.move(from: source, to: destination)
    }

    func enqueuePlaybackEpisode(_ episode: SpotifyPodcastEpisode) {
        playbackQueue.enqueue(episode)
    }

    func takePlaybackEpisode(_ id: String) -> SpotifyPodcastEpisode? {
        playbackQueue.take(id: id)
    }

    func previousPlaybackEpisode() -> SpotifyPodcastEpisode? {
        playbackQueue.goBack()
    }

    func resetPreviewAvailability() {
        refreshedPreviews.removeAll()
        unavailablePreviews.removeAll()
        previewFailedID = nil
        previewError = nil
    }

    func hasPreview(_ episode: SpotifyPodcastEpisode) -> Bool {
        refreshedPreviews[episode.id]?.previewURL != nil || episode.previewURL != nil
    }

    func resolveFeedPreview(_ episode: SpotifyPodcastEpisode) async -> Bool {
        if episode.hasVideo || hasPreview(episode) { return true }
        guard !unavailablePreviews.contains(episode.id) else { return false }
        let session = sessionID
        guard let source = try? await engine.podcastPreview(episode),
              !Task.isCancelled, session == sessionID, previewID == nil else { return false }
        guard source.previewURL != nil else {
            unavailablePreviews.insert(episode.id)
            return false
        }
        refreshedPreviews[episode.id] = source
        return true
    }

    var previewSeconds: Double {
        if embeddedPreview != nil { return embeddedPreviewSeconds }
        if previewHasVideo, let previewPlayer { return podcastSeconds(previewPlayer.currentTime()) }
        if let silentPreviewStart { return ProcessInfo.processInfo.systemUptime - silentPreviewStart }
        return podcastSeconds(previewPlayer?.currentTime())
    }

    func startSilentPreview(_ episode: SpotifyPodcastEpisode, allowVideo: Bool = true) {
        guard previewID == nil else { return }
        if previewSpeechEpisode?.id != episode.id { stopPreview() }
        let source = refreshedPreviews[episode.id] ?? episode
        previewID = episode.id
        previewSpeechEpisode = source
        previewMuted = true
        silentPreviewStart = ProcessInfo.processInfo.systemUptime
        previewPlaying = true
        if allowVideo, source.shortVideoURL != nil || source.hasVideo {
            silentVideoTask = Task { [weak self] in
                guard let self else { return }
                let clip: URL?
                if let direct = source.shortVideoURL {
                    clip = direct
                } else if let refreshed = try? await self.engine.podcastPreview(source) {
                    self.refreshedPreviews[source.id] = refreshed
                    clip = refreshed.shortVideoURL
                } else {
                    clip = nil
                }
                guard let clip, !Task.isCancelled, self.previewID == source.id else { return }
                let asset = AVURLAsset(url: clip, options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
                    ]
                ])
                guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let range = try? await track.load(.timeRange),
                      let transform = try? await track.load(.preferredTransform),
                      !Task.isCancelled, self.previewID == source.id else { return }
                // A muted WebView may still claim audio focus. This composition has no audio track.
                let video = AVMutableComposition()
                guard let target = video.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return }
                do { try target.insertTimeRange(range, of: track, at: .zero) } catch { return }
                target.preferredTransform = transform
                let player = AVPlayer(playerItem: AVPlayerItem(asset: video))
                player.isMuted = true
                player.preventsDisplaySleepDuringVideoPlayback = false
                self.previewPlayer = player
                self.previewHasVideo = true
                player.play()
            }
        }
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(SpotifyPodcastEpisode.feedPreviewLimitMs))
            guard !Task.isCancelled, self?.previewID == episode.id else { return }
            self?.stopPreview()
        }
        loadPreviewSpeech(source, url: source.previewURL)
    }

    func prepareFocusedSpeech(_ episode: SpotifyPodcastEpisode?) {
        guard previewID == nil else { return }
        guard let episode,
              let url = (refreshedPreviews[episode.id] ?? episode).previewURL else {
            if previewSpeechEpisode != nil { stopPreview() }
            return
        }
        if previewSpeechEpisode?.id != episode.id { speechURL = nil }
        previewSpeechEpisode = episode
        loadPreviewSpeech(episode, url: url)
    }

    private func loadPreviewSpeech(_ episode: SpotifyPodcastEpisode, url: URL?, asset: AVURLAsset? = nil) {
        if let url, speechURL == url, previewSpeechTask != nil || !previewSpeechCues.isEmpty { return }
        previewSpeechTask?.cancel()
        speechURL = url
        previewSpeechCues = url.map { previewSpeechCache[$0] ?? [] } ?? transcriptCache[episode.id] ?? []
        if url != nil, !previewSpeechCues.isEmpty {
            previewSpeechTask = nil
            return
        }
        previewSpeechTask = Task { [weak self] in
            let result = await self?.fetchTranscript(for: episode, playingPreview: url, asset: asset) { lines in
                guard !Task.isCancelled, self?.previewSpeechEpisode?.id == episode.id else { return }
                self?.publishPreview(lines)
            }
            guard !Task.isCancelled, self?.previewSpeechEpisode?.id == episode.id else { return }
            self?.previewSpeechTask = nil
            if let result, !result.cues.isEmpty { self?.publishPreview(result.cues) }
        }
    }

    private func publishPreview(_ lines: [PodcastPreviewCue]) {
        guard !lines.isEmpty else { return }
        // A silent audio card has no player clock. Start it with the first available phrase.
        if previewSpeechCues.isEmpty, silentPreviewStart != nil, previewPlayer == nil,
           previewSpeechEpisode?.shortVideoURL == nil, let first = lines.first {
            silentPreviewStart = ProcessInfo.processInfo.systemUptime - first.start
        }
        previewSpeechCues = lines
    }

    func togglePreviewSound(_ episode: SpotifyPodcastEpisode, videoCard: Bool = false, beforeSound: @escaping () -> Void) {
        if silentPreviewStart != nil {
            let source = refreshedPreviews[episode.id] ?? episode
            if previewID == episode.id, let url = source.previewURL, url == speechURL,
               !videoCard || source.shortVideoURL != nil {
                // Keep the in-flight recognition when switching to the same audible clip.
                previewTask?.cancel()
                silentVideoTask?.cancel()
                silentPreviewStart = nil
                previewPlayer?.pause()
                allowEmbeddedPreview = videoCard && episode.hasVideo
                beforePreviewSound = beforeSound
                previewPlaying = false
                previewMuted = false
                manualPreviewID = episode.id
                playPreview(url, episode: source, canRefreshURL: true)
                return
            }
            stopPreview()
        }
        if previewID == episode.id {
            if previewMuted {
                if previewPlaying { beforeSound() } else { beforePreviewSound = beforeSound }
                if !previewHasVideo {
                    previewCaption = ""
                    previewPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            setPreviewMuted(!previewMuted)
        } else {
            startPreview(episode, muted: false, videoCard: videoCard, beforeSound: beforeSound)
        }
        manualPreviewID = previewMuted ? nil : episode.id
    }

    func startPreview(_ episode: SpotifyPodcastEpisode, muted: Bool = true, videoCard: Bool = false, beforeSound: (() -> Void)? = nil) {
        guard previewID != episode.id else { return }
        if previewID != nil || previewSpeechEpisode?.id != episode.id { stopPreview() }
        beforePreviewSound = beforeSound
        setPreviewMuted(muted)
        previewFailedID = nil
        previewError = nil
        previewID = episode.id
        allowEmbeddedPreview = videoCard && episode.hasVideo
        let existing = refreshedPreviews[episode.id] ?? episode
        if allowEmbeddedPreview && existing.shortVideoURL == nil && episode.needsEmbeddedPreview {
            startEmbeddedPreview(episode)
            return
        }
        previewTask = Task {
            do {
                let source: SpotifyPodcastEpisode
                if existing.previewURL != nil {
                    source = allowEmbeddedPreview && existing.shortVideoURL == nil ? episode : existing
                } else {
                    source = try await engine.podcastPreview(episode)
                }
                guard !Task.isCancelled, previewID == episode.id else { return }
                guard let url = source.previewURL else {
                    unavailablePreviews.insert(episode.id)
                    failPreview(episode.id)
                    return
                }
                unavailablePreviews.remove(episode.id)
                refreshedPreviews[episode.id] = source
                playPreview(url, episode: source, canRefreshURL: existing.previewURL != nil)
            } catch {
                guard !Task.isCancelled, previewID == episode.id else { return }
                failPreview(episode.id)
            }
        }
    }

    private func startEmbeddedPreview(_ episode: SpotifyPodcastEpisode) {
        let session = UUID()
        embeddedPreview = session
        embeddedPreviewSeconds = 0
        previewSpeechEpisode = episode
        loadPreviewSpeech(episode, url: nil)
        previewHasVideo = true
        previewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self, self.embeddedPreview == session,
                  let id = self.previewID, !self.previewPlaying else { return }
            self.failPreview(id)
        }
    }

    func updateEmbeddedPreview(_ progress: PodcastPlaybackProgress, session: UUID) {
        guard embeddedPreview == session else { return }
        embeddedPreviewSeconds = Double(progress.positionMs) / 1000
        let limit = SpotifyPodcastEpisode.feedPreviewLimitMs
        if progress.positionMs >= limit || (progress.durationMs > 0 && progress.positionMs >= progress.durationMs) {
            stopPreview()
            return
        }
        guard !progress.paused, !progress.buffering, progress.positionMs > 0, !previewPlaying else { return }
        previewTask?.cancel()
        previewPlaying = true
        if !previewMuted {
            let beforeSound = beforePreviewSound
            beforePreviewSound = nil
            beforeSound?()
        }
    }

    private func failPreview(_ id: String) {
        let manual = manualPreviewID == id
        stopPreview()
        previewFailedID = id
        previewError = manual ? "Không tải được bản nghe thử. Hãy thử lại." : nil
    }

    func shortVideoURL(for episode: SpotifyPodcastEpisode, refresh: Bool = false) async throws -> URL {
        if !refresh, let url = episode.shortVideoURL { return url }
        guard let url = try await engine.podcastPreview(episode).shortVideoURL else {
            throw URLError(.resourceUnavailable)
        }
        return url
    }

    func audioPreviewURL(for episode: SpotifyPodcastEpisode) async -> URL? {
        if let cached = refreshedPreviews[episode.id]?.previewURL { return cached }
        if let existing = episode.previewURL { return existing }
        if let refreshed = try? await engine.podcastPreview(episode), let url = refreshed.previewURL {
            refreshedPreviews[episode.id] = refreshed
            return url
        }
        return nil
    }

    private func loadSpotifyTranscript(for episode: SpotifyPodcastEpisode, audit: Bool = false, refresh: Bool = false) async throws -> [PodcastPreviewCue] {
        if !audit, !refresh, apiTranscripts.contains(episode.id), let cached = transcriptCache[episode.id] {
            transcriptOrder.removeAll { $0 == episode.id }
            transcriptOrder.append(episode.id)
            return cached
        }
        let session = sessionID
        let cues = try await engine.podcastTranscript(for: episode.id, durationMs: episode.durationMs, markEstimatedTiming: audit)
        guard sessionID == session, !Task.isCancelled else {
            if audit { throw CancellationError() }
            return []
        }
        if audit { return cues }
        cacheTranscript(cues, for: episode.id, fromAPI: true)
        return transcriptCache[episode.id] ?? cues
    }

    func cacheTranscript(_ cues: [PodcastPreviewCue], for id: String, fromAPI: Bool = false) {
        guard !cues.isEmpty else { return }
        if let previous = transcriptCache[id] {
            let duration = max(previous.last?.end ?? 0, cues.last?.end ?? 0)
            let best = fromAPI ? TranscriptQuality.choose(cues, over: previous, duration: duration)
                               : TranscriptQuality.choose(previous, over: cues, duration: duration)
            guard best != previous else {
                if fromAPI && previous == cues { apiTranscripts.insert(id) }
                return
            }
        }
        transcriptCache[id] = nil
        apiTranscripts.remove(id)
        transcriptCosts[id] = nil
        transcriptOrder.removeAll { $0 == id }
        let cost = transcriptCost(cues)
        while cost <= 1_700_000, let old = transcriptOrder.first,
              transcriptOrder.count >= 3 || transcriptCosts.values.reduce(0, +) + cost > 1_700_000 {
            transcriptOrder.removeFirst()
            transcriptCosts[old] = nil
            apiTranscripts.remove(old)
            transcriptCache.removeValue(forKey: old)
        }
        if cost <= 1_700_000 {
            transcriptOrder.append(id)
            transcriptCosts[id] = cost
            transcriptCache[id] = cues
            if fromAPI { apiTranscripts.insert(id) }
        }
        transcriptUpdates.send((id, cues))
        if previewID == id, embeddedPreview != nil || (silentPreviewStart != nil && previewSpeechEpisode?.previewURL == nil) { previewSpeechCues = cues }
    }

    private static func backup(after delay: Int, load: () async throws -> PublicPodcastTranscript.Reading)
        async -> (Bool, PublicPodcastTranscript.Reading?, Int) {
        do {
            try await Task.sleep(for: .milliseconds(delay))
            return (false, try await TranscriptFailure.retry(load), 0)
        } catch { return (false, nil, TranscriptFailure(error)?.rawValue ?? 0) }
    }

    func fetchTranscript(for episode: SpotifyPodcastEpisode, playingPreview: URL?, asset: AVURLAsset? = nil,
                         refresh: Bool = false, onText: ([String]) -> Void = { _ in },
                         onPartial: ([PodcastPreviewCue]) -> Void) async -> (cues: [PodcastPreviewCue], failure: String?, paragraphs: [String], audioURL: URL?) {
        let session = sessionID
        let key = transcriptKey(episode, preview: playingPreview)
        let cachedEntry = await disk.read(key)
        guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
        var failure: TranscriptFailure?
        var paragraphs = cachedEntry?.paragraphs ?? []
        var audioURL: URL?
        // A highlight may start anywhere in the episode. Its own timeline is authoritative.
        guard let previewURL = playingPreview else {
            let duration = Double(episode.durationMs) / 1000
            var best = TranscriptQuality.choose(transcriptCache[episode.id] ?? [],
                                                over: cachedEntry?.cues ?? [], duration: duration)
            if !best.isEmpty { onPartial(best) }
            else if !paragraphs.isEmpty { onText(paragraphs) }
            func consider(_ lines: [PodcastPreviewCue]) {
                best = TranscriptQuality.choose(best, over: lines, duration: duration)
            }
            let needsBackup = TranscriptQuality.needsRecovery(best, duration: duration)
            if !refresh, duration > 0, !needsBackup {
                return (best, nil, [], nil)
            }
            await withTaskGroup(of: (Bool, PublicPodcastTranscript.Reading?, Int).self) { group in
                group.addTask {
                    do {
                        let lines = try await TranscriptFailure.retry { try await self.loadSpotifyTranscript(for: episode, refresh: refresh) }
                        return (true, .init(cues: lines), 0)
                    } catch { return (true, nil, TranscriptFailure(error)?.rawValue ?? 0) }
                }
                if needsBackup {
                    // Give Spotify a head start, but don't wait for a network timeout.
                    group.addTask {
                        await Self.backup(after: 350) { try await PublisherTranscript(episode).load() }
                    }
                    group.addTask {
                        await Self.backup(after: 350) { try await PublicPodcastTranscript.load(for: episode) }
                    }
                    group.addTask {
                        await Self.backup(after: 650) { try await PublicPodcastTranscript.podScripts(for: episode) }
                    }
                }
                var officialFinished = false
                for await (official, result, code) in group {
                    guard !Task.isCancelled, sessionID == session else { group.cancelAll(); break }
                    if official { officialFinished = true }
                    if let result {
                        if let url = result.audioURL { audioURL = url }
                        if result.paragraphs.count > paragraphs.count {
                            paragraphs = result.paragraphs
                            if best.isEmpty { onText(paragraphs) }
                        }
                        let previous = best
                        if official {
                            best = TranscriptQuality.choose(result.cues, over: best, duration: duration)
                        } else { consider(result.cues) }
                        let primary = best
                        let secondary = primary == result.cues ? previous : result.cues
                        if !secondary.isEmpty {
                            best = await Task.detached(priority: .utility) {
                                TranscriptQuality.supplement(primary, with: secondary)
                            }.value
                            guard !Task.isCancelled, sessionID == session else { group.cancelAll(); break }
                        }
                    } else if let issue = TranscriptFailure(rawValue: code),
                              official || failure == nil || issue == .offline {
                        failure = issue
                    }
                    consider(transcriptCache[episode.id] ?? [])
                    guard !best.isEmpty else { continue }
                    onPartial(best)
                    if officialFinished && !TranscriptQuality.needsRecovery(best, duration: duration) {
                        group.cancelAll()
                        break
                    }
                }
            }
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            consider(transcriptCache[episode.id] ?? [])
            if let youtube, best.isEmpty || TranscriptQuality.coverage(best, duration: duration) < 0.5 {
                do {
                    let lines = try await TranscriptFailure.retry { try await youtube.podcastCaptions(for: episode) }
                    let previous = best
                    consider(lines)
                    let primary = best
                    best = await Task.detached(priority: .utility) {
                        TranscriptQuality.supplement(primary, with: primary == lines ? previous : lines)
                    }.value
                } catch {
                    if let issue = TranscriptFailure(error), failure == nil || issue == .offline { failure = issue }
                }
                guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
                consider(transcriptCache[episode.id] ?? [])
            }
            if let url = episode.previewURL, !best.isEmpty, TranscriptQuality.needsRecovery(best, duration: duration) {
                let clip: [PodcastPreviewCue]
                if let cached = previewSpeechCache[url] { clip = cached }
                else { clip = await disk.read(transcriptKey(episode, preview: url))?.cues ?? [] }
                let primary = best
                best = await Task.detached(priority: .utility) {
                    TranscriptQuality.supplement(primary, with: clip)
                }.value
                guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            }
            cacheTranscript(best, for: episode.id)
            if best != cachedEntry?.cues || paragraphs != cachedEntry?.paragraphs {
                await disk.save(.init(cues: best, paragraphs: paragraphs), key: key)
            }
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            return (best, best.isEmpty && paragraphs.isEmpty ? failure?.message : nil, best.isEmpty ? paragraphs : [], audioURL)
        }
        guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
        if let cached = previewSpeechCache[previewURL], !cached.isEmpty { return (cached, nil, [], nil) }
        if let clip = cachedEntry?.cues, !clip.isEmpty {
            rememberClip(clip, for: previewURL)
            return (clip, nil, [], nil)
        }
        do {
            let generated = try await TranscriptFailure.retry {
                try await PodcastPreviewTranscription.cues(
                    for: asset ?? AVURLAsset(url: previewURL), episodeTitle: episode.title, onPartial: onPartial
                )
            }
            guard !generated.isEmpty, sessionID == session, !Task.isCancelled else { return ([], nil, [], nil) }
            onPartial(generated)
            let full: [PodcastPreviewCue]
            if let cached = transcriptCache[episode.id] { full = cached }
            else { full = await disk.read(transcriptKey(episode, preview: nil))?.cues ?? [] }
            let resolved = await Task.detached(priority: .utility) {
                TranscriptAlignment.clip(generated, episode: full)
            }.value
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            rememberClip(resolved, for: previewURL)
            await disk.save(.init(cues: resolved, paragraphs: []), key: key)
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            return (resolved, nil, [], nil)
        } catch {
            return ([], TranscriptFailure(error)?.message, [], nil)
        }
    }

#if DEBUG
    private func fetchTranscript(for episode: SpotifyPodcastEpisode, playingPreview: URL?, asset: AVURLAsset?,
                                 onText: ([String]) -> Void, onPartial: ([PodcastPreviewCue]) -> Void,
                                 onAudit: ((String?, String?) -> Void)?)
        async -> (cues: [PodcastPreviewCue], failure: String?, paragraphs: [String], audioURL: URL?) {
        let session = sessionID
        let audit = onAudit != nil
        // The full playback cache also accepts embedded-preview captions keyed only by
        // episode ID. Never let it count as evidence of a full-episode transcript.
        let readPlaybackCache = !audit || playingPreview != nil
        let key = readPlaybackCache ? transcriptKey(episode, preview: playingPreview) : ""
        let cachedEntry = readPlaybackCache ? await disk.read(key) : nil
        guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
        var failure: String?
        var paragraphs = cachedEntry?.paragraphs ?? []
        var audioURL: URL?
        // A highlight may start anywhere in the episode. Its own timeline is authoritative.
        guard let previewURL = playingPreview else {
            let duration = Double(episode.durationMs) / 1000
            var best = audit ? [] : TranscriptQuality.choose(transcriptCache[episode.id] ?? [],
                                                              over: cachedEntry?.cues ?? [], duration: duration)
            var timedSource: String?
            var textSource: String?
            var failedSources: [String] = []
            if !best.isEmpty { onPartial(best) }
            else if !paragraphs.isEmpty { onText(paragraphs) }
            func consider(_ lines: [PodcastPreviewCue], source: String? = nil, preferOnTie: Bool = false) {
                let chosen = preferOnTie ? TranscriptQuality.choose(lines, over: best, duration: duration)
                    : TranscriptQuality.choose(best, over: lines, duration: duration)
                if !lines.isEmpty, chosen == lines { timedSource = source }
                best = chosen
            }
            do {
                let official = try await loadSpotifyTranscript(for: episode, audit: audit)
                consider(official, source: "Spotify", preferOnTie: true)
            } catch let error as NSError where error.domain == "SpotifyEngine" && [401, 403].contains(error.code) {
                failure = "Không thể truy cập lời của tập này."
                if audit { failedSources.append("Spotify: không có quyền truy cập") }
            } catch {
                failure = "Không tải được lời podcast. Hãy thử lại."
                if audit { failedSources.append("Spotify: lỗi tải hoặc đọc lời") }
            }
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            if !audit { consider(transcriptCache[episode.id] ?? []) }
            if best.isEmpty || (duration > 0 && TranscriptQuality.coverage(best, duration: duration) < 0.8) {
                if !best.isEmpty { onPartial(best) }
                await withTaskGroup(of: (String, PublicPodcastTranscript.Reading?).self) { group in
                    group.addTask { ("Nhà xuất bản/Spotify CDN", try? await PublisherTranscript(episode).load(audit: audit)) }
                    group.addTask { ("PodScripts", try? await PublicPodcastTranscript.podScripts(for: episode, audit: true)) }
                    group.addTask { ("Whipscribe", try? await PublicPodcastTranscript.load(for: episode, audit: audit)) }
                    for await (source, reading) in group {
                        guard !Task.isCancelled, sessionID == session else { group.cancelAll(); break }
                        guard let reading else {
                            failure = failure ?? "Không tải được lời podcast. Hãy thử lại."
                            if audit { failedSources.append(source + ": lỗi tải hoặc đọc lời") }
                            continue
                        }
                        if audit && reading.hasUnverifiedSources {
                            failedSources.append(source + ": chưa xác minh hết nguồn")
                        }
                        if !audit { consider(transcriptCache[episode.id] ?? []) }
                        if let url = reading.audioURL { audioURL = url }
                        if reading.paragraphs.count > paragraphs.count {
                            paragraphs = reading.paragraphs
                            textSource = source
                        }
                        consider(reading.cues, source: source)
                        guard !best.isEmpty else { continue }
                        onPartial(best)
                        if duration > 0 && TranscriptQuality.coverage(best, duration: duration) >= 0.8 {
                            group.cancelAll()
                            break
                        }
                    }
                }
            }
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            if !audit { consider(transcriptCache[episode.id] ?? []) }
            if let youtube, best.isEmpty || TranscriptQuality.coverage(best, duration: duration) < 0.5 {
                do {
                    let lines = try await youtube.podcastCaptions(for: episode, audit: audit)
                    consider(lines, source: "YouTube")
                } catch {
                    if audit { failedSources.append("YouTube: lỗi tải hoặc chưa xác minh hết nguồn") }
                }
                guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
                if !audit { consider(transcriptCache[episode.id] ?? []) }
            }
            if !audit {
                cacheTranscript(best, for: episode.id)
                if best != cachedEntry?.cues || paragraphs != cachedEntry?.paragraphs {
                    await disk.save(.init(cues: best, paragraphs: best.isEmpty ? paragraphs : []), key: key)
                }
            }
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            let auditFailure = failedSources.isEmpty ? nil : failedSources.sorted().joined(separator: "; ")
            onAudit?(best.isEmpty ? textSource : timedSource, auditFailure)
            return (best, best.isEmpty && paragraphs.isEmpty ? failure : nil, best.isEmpty ? paragraphs : [], audioURL)
        }
        guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
        if let cached = previewSpeechCache[previewURL], !cached.isEmpty {
            onAudit?("Bộ nhớ đệm đoạn nghe thử", nil)
            return (cached, nil, [], nil)
        }
        if let clip = cachedEntry?.cues, !clip.isEmpty {
            if !audit { rememberClip(clip, for: previewURL) }
            onAudit?("Bộ nhớ đệm đoạn nghe thử", nil)
            return (clip, nil, [], nil)
        }
        if audit && !PodcastPreviewTranscription.canTranscribeWithoutNewPermission {
            onAudit?(nil, "Chưa cấp quyền nhận dạng giọng nói; bản kiểm tra không yêu cầu quyền mới")
            return ([], nil, [], nil)
        }
        if let generated = try? await PodcastPreviewTranscription.cues(
            for: asset ?? AVURLAsset(url: previewURL), episodeTitle: episode.title,
            existingAuthorizationOnly: audit, onPartial: onPartial
        ), !generated.isEmpty, sessionID == session, !Task.isCancelled {
            if audit {
                // Report only timings obtained from the clip itself, not aligned full captions.
                onAudit?("Nhận dạng giọng nói trên thiết bị", nil)
                return (generated, nil, [], nil)
            }
            let full = transcriptCache[episode.id] ?? []
            let resolved = await Task.detached(priority: .utility) {
                TranscriptAlignment.clip(generated, episode: full)
            }.value
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            rememberClip(resolved, for: previewURL)
            await disk.save(.init(cues: resolved, paragraphs: []), key: key)
            guard !Task.isCancelled, sessionID == session else { return ([], nil, [], nil) }
            return (resolved, nil, [], nil)
        }
        onAudit?(nil, "Không lấy được lời đáng tin cậy từ đoạn nghe thử")
        return ([], failure, [], nil)
    }

#endif

    private func setPreviewMuted(_ muted: Bool) {
        if muted {
            manualPreviewID = nil
            beforePreviewSound = nil
        }
        guard previewMuted != muted else { return }
        previewMuted = muted
        previewPlayer?.isMuted = muted || beforePreviewSound != nil
        if !muted && previewSpeechCues.isEmpty { preparePreviewSpeech() }
    }

    func stopPreview() {
        if previewError != nil { previewError = nil }
        guard previewID != nil || previewPlayer != nil || previewTask != nil || previewSpeechEpisode != nil else { return }
        beforePreviewSound = nil
        embeddedPreview = nil
        silentVideoTask?.cancel()
        silentVideoTask = nil
        silentPreviewStart = nil
        allowEmbeddedPreview = false
        previewHasVideo = false
        manualPreviewID = nil
        previewTask?.cancel()
        previewTask = nil
        previewCompletion = nil
        previewStatus = nil
        previewItemStatus = nil
        captionOutput = nil
        captionReceiver = nil
        previewSpeechTask?.cancel()
        previewSpeechTask = nil
        speechURL = nil
        previewSpeechEpisode = nil
        previewSpeechCues = []
        previewPlayer?.pause()
        previewPlayer = nil
        previewID = nil
        previewMuted = true
        previewPlaying = false
        previewCaption = ""
    }

    private func playPreview(_ url: URL, episode: SpotifyPodcastEpisode, canRefreshURL: Bool) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        previewHasVideo = episode.shortVideoURL == url
        player.isMuted = previewMuted || beforePreviewSound != nil
        previewPlayer = player
        previewSpeechEpisode = episode
        let receiver = PodcastPreviewCaptionReceiver { [weak self, weak item] text in
            guard let item, self?.previewPlayer?.currentItem === item else { return }
            self?.previewCaption = text
        }
        captionOutput = receiver.attach(to: item)
        captionReceiver = receiver
        previewStatus = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self, weak item] state in
            guard let item, self?.previewPlayer?.currentItem === item else { return }
            guard let self else { return }
            self.previewPlaying = state == .playing
            if self.previewPlaying, !self.previewMuted, let beforeSound = self.beforePreviewSound {
                self.beforePreviewSound = nil
                beforeSound()
                if self.previewPlayer?.currentItem === item { self.previewPlayer?.isMuted = self.previewMuted }
            }
        }
        previewItemStatus = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            guard status == .failed, let self, let item, self.previewPlayer?.currentItem === item else { return }
            self.handlePreviewFailure(episode, url: url, canRefreshURL: canRefreshURL)
        }
        let notifications = NotificationCenter.default
        previewCompletion = notifications.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .merge(with: notifications.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] notification in
                guard let self, let item, self.previewPlayer?.currentItem === item else { return }
                if notification.name == .AVPlayerItemFailedToPlayToEndTime {
                    self.handlePreviewFailure(episode, url: url, canRefreshURL: canRefreshURL)
                } else {
                    self.stopPreview()
                }
            }
        player.play()
        preparePreviewSpeech()
    }

    private func preparePreviewSpeech() {
        guard let episode = previewSpeechEpisode,
              let asset = previewPlayer?.currentItem?.asset as? AVURLAsset else { return }
        loadPreviewSpeech(episode, url: asset.url, asset: asset)
    }

    private func handlePreviewFailure(_ episode: SpotifyPodcastEpisode, url: URL, canRefreshURL: Bool) {
        let audio = episode.audioPreviewURL
        let useEmbed = allowEmbeddedPreview
        guard useEmbed || canRefreshURL || (audio != nil && audio != url) else {
            failPreview(episode.id)
            return
        }
        let muted = previewMuted
        let manualID = manualPreviewID
        let beforeSound = beforePreviewSound
        stopPreview()
        beforePreviewSound = beforeSound
        manualPreviewID = manualID
        previewID = episode.id
        setPreviewMuted(muted)
        if useEmbed {
            startEmbeddedPreview(episode)
            return
        }
        previewTask = Task {
            var source = episode
            if canRefreshURL {
                source = (try? await engine.podcastPreview(episode)) ?? episode
            }
            guard !Task.isCancelled, previewID == episode.id else { return }
            if source.previewURL == nil || source.previewURL == url {
                source.previewURL = source.audioPreviewURL ?? audio
                source.videoPreview = false
                source.audioPreviewURL = nil
            }
            guard let next = source.previewURL, next != url else {
                failPreview(episode.id)
                return
            }
            refreshedPreviews[episode.id] = source
            playPreview(next, episode: source, canRefreshURL: false)
        }
    }

    func monitorRecommendations() async {
        while !Task.isCancelled {
            await checkRecommendations()
            do {
                try await Task.sleep(for: .seconds(signedIn ? 120 : 300))
            } catch { return }
        }
    }

    func checkRecommendations() async {
        await feedRefresh.load(force: false, maxAge: 0) { [weak self] in
            guard let self else { return false }
            return await self.loadFeed(automatic: true)
        }
    }

    func refreshFeed(force: Bool = true) async {
        await feedRefresh.load(force: force) { [weak self] in
            guard let self else { return false }
            return await self.loadFeed(automatic: false)
        }
    }

    private func loadFeed(automatic: Bool) async -> Bool {
        let session = sessionID
        let silent = automatic && feed != nil
        if !silent { loadingFeed = true }
        defer { if !silent && session == sessionID { loadingFeed = false } }
        do {
            // Refresh personalized recommendations without rebuilding recent public charts.
            let cached = signedIn ? publicSnapshot : nil
            let reusable = cached.flatMap { (0..<900).contains(Date.now.timeIntervalSince($0.fetchedAt)) ? $0.feed : nil }
            let result = try await engine.podcastDiscovery(reusing: reusable, previous: feed) { [weak self] home in
                guard let self, self.sessionID == session, self.signedIn, self.feed == nil, !Task.isCancelled else { return }
                self.feedFailed = false
                self.feed = home
                if let scope = self.cacheScope { self.discoveryCache.savePersonalized(home, for: scope) }
            }
            guard session == sessionID, !Task.isCancelled else { return false }
            guard signedIn == result.feed.fromHome, !result.feed.shows.isEmpty || !result.feed.episodes.isEmpty else { throw URLError(.resourceUnavailable) }
            if let feed, !feed.episodes.isEmpty, result.feed.episodes.isEmpty {
                throw URLError(.resourceUnavailable)
            }
            if let publicFeed = result.publicFeed,
               !publicFeed.episodes.isEmpty || publicSnapshot?.feed.episodes.isEmpty != false {
                let snapshot = SpotifyPodcastCache.Snapshot(feed: publicFeed, fetchedAt: .now)
                publicSnapshot = snapshot
                discoveryCache.write(snapshot)
            }
            if feedFailed { feedFailed = false }
            let changed = result.feed != feed
            if changed {
                feed = result.feed
                if let cacheScope { discoveryCache.savePersonalized(result.feed, for: cacheScope) }
            }
            if changed || !automatic {
                feedSavedTask?.cancel()
                feedSavedTask = Task(priority: .utility) { [weak self] in
                    guard let self, self.sessionID == session, !Task.isCancelled else { return }
                    await self.refreshSavedEpisodes(result.feed.episodes)
                }
            }
            return true
        } catch {
            if !silent, session == sessionID, !Task.isCancelled { feedFailed = true }
            return false
        }
    }

    func refreshFollowing(force: Bool = true) async {
        guard signedIn, !saving else { return }
        await followingRefresh.load(force: force) { [weak self] in
            guard let self else { return false }
            return await self.loadFollowing()
        }
    }

    private func loadFollowing() async -> Bool {
        guard signedIn, !saving else { return false }
        let session = sessionID
        let revision = followingRevision
        loadingFollowing = true
        defer { if session == sessionID && revision == followingRevision { loadingFollowing = false } }
        do {
            let remoteShows = try await engine.followedPodcasts()
            guard session == sessionID, revision == followingRevision, !Task.isCancelled else { return false }
            let remoteIDs = Set(remoteShows.map(\.id))
            let now = Date.now
            pendingFollowChanges = pendingFollowChanges.filter { id, change in
                change.expiresAt > now && remoteIDs.contains(id) != change.following
            }
            let shows = pendingFollowChanges.values.filter(\.following).map(\.show).sorted { $0.title < $1.title }
                + remoteShows.filter { pendingFollowChanges[$0.id] == nil }
            followed = shows
            followingFailed = false
            let ids = Set(shows.map(\.id))
            latest = latest.filter { episode in episode.show.map { ids.contains($0.id) } ?? false }

            let episodes = try await engine.latestPodcastEpisodes(for: shows)
            guard session == sessionID, revision == followingRevision, !Task.isCancelled else { return false }
            if !episodes.isEmpty || shows.isEmpty { latest = episodes }
            followingSavedTask?.cancel()
            followingSavedTask = Task(priority: .utility) { [weak self] in
                guard let self, self.sessionID == session, !Task.isCancelled else { return }
                await self.refreshSavedEpisodes(episodes)
            }
            return pendingFollowChanges.isEmpty
        } catch {
            if session == sessionID, revision == followingRevision, !Task.isCancelled { followingFailed = true }
            return false
        }
    }

    func searchEpisodes(_ query: String) async throws -> [SpotifyPodcastEpisode] {
        try await engine.searchPodcastEpisodes(query)
    }

    func search(_ query: String, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastShow> {
        try await engine.searchPodcastShows(query, offset: offset)
    }

    func initialEpisodes(for show: SpotifyPodcastShow) async -> [SpotifyPodcastEpisode] {
        let rows = await engine.cachedEpisodes(for: show, age: 7 * 86400)
        if !rows.isEmpty { return rows }
        return SpotifyPodcastPage<SpotifyPodcastEpisode>.localItems(
            showID: show.id, sources: [feed?.recentEpisodes ?? [], latest, feed?.episodes ?? [], listeningHistory.map(\.episode)]
        )
    }

    func episodes(for show: SpotifyPodcastShow, offset: Int) async throws -> SpotifyPodcastPage<SpotifyPodcastEpisode> {
        let session = sessionID
        do {
            return try await engine.podcastEpisodes(for: show, offset: offset)
        } catch {
            try Task.checkCancellation()
            guard sessionID == session, offset == 0, !(error is CancellationError),
                  SpotifyPodcastPayload.id(show.id, type: "show") != nil else { throw error }
            var items = await initialEpisodes(for: show)
            guard !Task.isCancelled, sessionID == session else { throw CancellationError() }
            if !SpotifyRequestCooldown.requiresLocalOnly(after: error),
               items.isEmpty || (items.count == 1 && items.first?.id == playbackQueueSeed?.id) {
                let rss = try? await rssPages.result(query: session.uuidString + show.id, generation: 0) {
                    try await PublisherTranscript(show: show).episodes()
                }
                try Task.checkCancellation()
                guard sessionID == session else { throw CancellationError() }
                items = SpotifyPodcastPage<SpotifyPodcastEpisode>.localItems(showID: show.id, sources: [items, rss ?? []])
            }
            guard !items.isEmpty else { throw error }
            // Local rows do not consume positions in Spotify's remote cursor.
            return SpotifyPodcastPage(items: items, nextOffset: offset)
        }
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
        followingRefresh.invalidate()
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
            // A successful write can appear in the library listing after a delay.
            let expiresAt = Date.now.addingTimeInterval(60)
            for show in batch {
                pendingFollowChanges[show.id] = FollowChange(show: show, following: following, expiresAt: expiresAt)
            }
            followed = SpotifyPodcastShow.updatingLibrary(followed ?? [], with: Array(batch), following: following)
            if !following {
                let ids = Set(batch.map(\.id))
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

#if DEBUG
extension SpotifyPodcastStore {
    func auditTranscript(_ episode: SpotifyPodcastEpisode, preview: Bool) async -> AuditEvidence {
        let currentSession = sessionID
        func isCurrent() -> Bool { !Task.isCancelled && currentSession == sessionID }
        var clip: URL?
        var asset: AVURLAsset?
        var durationMs: Int? = episode.durationMs > 0 ? episode.durationMs : nil
        if preview {
            var item = refreshedPreviews[episode.id] ?? episode
            if item.previewURL == nil, item.audioPreviewURL == nil {
                do {
                    item = try await SpotifyRequestCooldown.$intent.withValue(.background) {
                        try await engine.podcastPreview(episode)
                    }
                }
                catch { return .unavailable("Không tải được thông tin đoạn nghe thử") }
            }
            guard isCurrent() else { return .unavailable("Đã dừng hoặc phiên Spotify đã thay đổi") }
            guard let url = item.previewURL ?? item.audioPreviewURL else {
                return item.needsEmbeddedPreview || episode.needsEmbeddedPreview
                    ? .unavailable("Đoạn video nhúng cần giao diện phát; chưa thể xác minh tự động")
                    : .notApplicable
            }
            guard url.scheme == "https", url.user == nil, url.password == nil else {
                return .unavailable("Địa chỉ đoạn nghe thử không hợp lệ")
            }
            let previewAsset = AVURLAsset(url: url)
            let duration = try? await previewAsset.load(.duration).seconds
            guard isCurrent() else { return .unavailable("Đã dừng hoặc phiên Spotify đã thay đổi") }
            guard let duration, duration.isFinite, duration > 0, duration <= 120,
                  episode.durationMs <= 0 || (duration * 1_000) < Double(episode.durationMs) - 500 else {
                return .unavailable("Không xác minh được thời lượng riêng của đoạn nghe thử")
            }
            durationMs = Int((duration * 1_000).rounded())
            clip = url
            asset = previewAsset
        }
        var source: String?
        var issue: String?
        let result = await fetchTranscript(for: episode, playingPreview: clip, asset: asset,
                                           onText: { _ in }, onPartial: { _ in }, onAudit: { source = $0; issue = $1 })
        guard isCurrent() else { return .unavailable("Đã dừng hoặc phiên Spotify đã thay đổi") }
        if !preview, result.cues.isEmpty, result.paragraphs.isEmpty {
            let (speechDisk, key) = speechCache(for: episode)
            let sampled = await speechDisk.read(key)?.cues ?? []
            guard isCurrent() else { return .unavailable("Đã dừng hoặc phiên Spotify đã thay đổi") }
            if !sampled.isEmpty {
                return PodcastAuditTranscriptEvidence.make(cues: sampled, hasText: false,
                                                           source: "Mẫu giọng nói đã lưu của tập đầy đủ",
                                                           durationMs: durationMs, issue: issue, truncated: true)
            }
        }
        return PodcastAuditTranscriptEvidence.make(cues: result.cues, hasText: !result.paragraphs.isEmpty,
                                                   source: source, durationMs: durationMs, issue: issue)
    }
}
#endif

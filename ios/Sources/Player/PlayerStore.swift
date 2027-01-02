import AVFoundation
import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit

@MainActor
final class MainNavigation: ObservableObject {
    @Published private(set) var selected: MainTab = .HOME
    private(set) var visited: Set<MainTab> = [.HOME]

    func select(_ tab: MainTab) {
        guard selected != tab else { return }
        visited.insert(tab)
        selected = tab
    }

    func resetForPlatformChange() {
        visited = [selected]
    }

    func evictHiddenTabs() {
        if visited.count > 1 {
            visited = [selected]
        }
    }
}

@MainActor
final class PlayerStore: ObservableObject {
    let spotifyPersonalLibrary = PersonalLibrary(platform: .SPOTIFY)
    let youtubePersonalLibrary = PersonalLibrary(platform: .YOUTUBE)
    var personalLibrary: PersonalLibrary { library(on: platform) }

    func library(on mode: PlatformMode) -> PersonalLibrary {
        mode == .SPOTIFY ? spotifyPersonalLibrary : youtubePersonalLibrary
    }
    @Published var platform: PlatformMode = .SPOTIFY
    let navigation = MainNavigation()
    private var tab: MainTab { navigation.selected }
    private var artistSyncTime: [PlatformMode: Date] = [:]
    private var libraryLoadTime: [PlatformMode: Date] = [:]
    private var homeTasks: [PlatformMode: Task<Void, Never>] = [:]
    @Published private var homeRequests: [PlatformMode: UUID] = [:]
    @Published private var libraryRequests: [PlatformMode: UUID] = [:]
    var loadingHome: Bool { homeRequests[platform] != nil }
    var loadingLibrary: Bool { libraryRequests[platform] != nil }
    @Published var loadingSearch: Bool = false
    @Published var loadingCollection: Bool = false
    @Published var error: String? = nil
    private var statusMessageTask: Task<Void, Never>?
    @Published var statusMessage: String? = nil {
        didSet {
            statusMessageTask?.cancel()
            statusMessageTask = nil
            guard let current = statusMessage, !current.isEmpty else { return }
            statusMessageTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.3))
                guard !Task.isCancelled, let self, self.statusMessage == current else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    self.statusMessage = nil
                }
            }
        }
    }

    @Published var settings: AppSettings = AppSettings()
    @Published var artworkPalette: ArtworkPalette = ArtworkPalette.base(platform: .SPOTIFY, preset: .KAWARP)
    @Published private(set) var playingArtworkPalette: ArtworkPalette?
    @Published private(set) var artworkRefreshGeneration: UInt = 0

    @Published var ytmSignedIn: Bool = false
    @Published var spotifySignedIn: Bool = false
    @Published var activeLogin: PlatformMode? = nil

    @Published var selectedYtmMood: String = "Tất cả"
    @Published var selectedSpotifyFilter: String = "Tất cả"

    private var displayedYtmMood = "Tất cả"
    private var ytmHomeUpdatedAt: Date?
    private var ytmMoodCache: [String: (home: YtmHomeResponse, at: Date)] = [:]
    @Published var ytmHome: YtmHomeResponse = YtmHomeResponse()
    @Published private(set) var spotifyUserID: String?
    @Published var spotifyHome: SpotifyHomeResponse = SpotifyHomeResponse()
    @Published var ytmLibrary: YtmLibraryResponse = YtmLibraryResponse()
    @Published var spotifyLibrary: SpotifyLibraryResponse = SpotifyLibraryResponse()
    @Published var spotifyBrowseSections: [SpotifyBrowseSection] = []
    @Published var loadingSpotifyBrowse: Bool = false
    private var spotifyBrowseTask: Task<Void, Never>?
    private var spotifyBrowseUpdatedAt: Date?
    private var spotifyBrowsePageCache: [String: SpotifyBrowsePage] = [:]

    @Published var ytmBrowseSections: [SpotifyBrowseSection] = []
    @Published var loadingYtmBrowse: Bool = false
    private var ytmBrowseTask: Task<Void, Never>?
    private var ytmBrowseUpdatedAt: Date?
    private var ytmBrowsePageCache: [String: SpotifyBrowsePage] = [:]
    private var ytmArtHydrating = Set<String>()

    var activeBrowseSections: [SpotifyBrowseSection] {
        platform == .SPOTIFY ? spotifyBrowseSections : ytmBrowseSections
    }

    var loadingActiveBrowse: Bool {
        platform == .SPOTIFY ? loadingSpotifyBrowse : loadingYtmBrowse
    }
    @Published private(set) var providerArtists: [PlatformMode: [SavedArtist]] = [:]
    @Published private(set) var artistSyncFailures: Set<PlatformMode> = []
    var syncedArtists: [SavedArtist] {
        providerArtists[platform] ?? []
    }
    var syncingArtists: Bool { artistSyncTasks[platform] != nil }

    @Published private(set) var searchActive = false
    @Published private(set) var loadingSuggestions = false
    @Published private(set) var searchError: String?
    @Published private(set) var usingLocalSearch = false
    @Published var searchQuery: String = ""
    @Published var suggest: SuggestResponse = SuggestResponse()
    @Published var searchResults: SearchResponse? = nil
    @Published var ytmSearchPage: YtmSearchPage? = nil
    @Published private(set) var ytmSearchChips: [YtmSearchChip] = []
    @Published private(set) var selectedYtmSearchParams: String? = nil
    @Published private(set) var loadingYtmMore = false
    private var ytmSearchCache: [String: YtmSearchPage] = [:]
    @Published var recentSearchEntriesYt: [RecentSearchEntry] = []
    @Published var recentSearchEntriesSp: [RecentSearchEntry] = []
    @Published private(set) var recentlyPlayedYouTubeTracks: [TrackItem] = []
    @Published private(set) var recentlyPlayedYouTubeArtists: [String] = []
    @Published var showingSpotifyHistory = false
    private(set) var spotifyPlayDates: [String: Date] = [:]
    @Published private(set) var recentlyPlayedSpotifyTracks: [TrackItem] = []
    let listeningActivity = ListeningActivityStore()
    private var lastActivityTickAt: Date?
    @Published private(set) var discoveryVideos: [TrackItem] = []

    @Published var collectionDetail: CollectionDetail? = nil
    @Published private(set) var personalPlaylistID: UUID?
    @Published private(set) var likedSongsOpen: Bool = false
    @Published private(set) var podcastShow: SpotifyPodcastShow?
    private var podcastEpisodePlaylist: [SpotifyPodcastEpisode]?
    private var episodeMixedSelection: (rows: [PlaylistDraftItem], id: Int)?
    @Published private(set) var podcastEpisode: SpotifyPodcastEpisode? {
        didSet {
            if podcastEpisode == nil {
                podcastEpisodePlaylist = nil
                episodeMixedSelection = nil
            }
        }
    }
    @Published var podcastMinimized = false
    private(set) var podcastPlaying = false
    var hasPodcastPlayer: Bool { podcastVideo != nil || podcastPlaybackEpisode != nil }
    @Published var podcastVideo: PodcastVideoSelection?
    @Published var podcastShorts: PodcastShortsSelection?
    private(set) var podcastPlaybackID = UUID()
    @Published var podcastPlaybackEpisode: SpotifyPodcastEpisode? {
        didSet {
            podcastPlaybackID = UUID()
            if oldValue?.id != podcastPlaybackEpisode?.id { pendingPodcastResume = nil }
        }
    }
    @Published var pendingPodcastResume: SpotifyPodcastListeningEntry?
    @Published var podcastAudioOnly = false
    private static let podcastBookmarkKey = "podcast_last_playback_v1"
    @Published var playlistEditorTarget: PlaylistEditorTarget?
    @Published var downloadedTracks: [TrackItem] = []
    @Published var downloadProgress: [String: Float] = [:]
    @Published var cancelDownloadCandidate: TrackItem? = nil

    @Published var downloadedPodcasts: [DownloadedPodcastEpisode] = []
    @Published var podcastDownloadProgress: [String: Float] = [:]
    @Published var cancelPodcastDownloadCandidate: SpotifyPodcastEpisode? = nil
    private var podcastDownloadTasks: [String: Task<Void, Never>] = [:]

    @Published private(set) var mixedPlaylist: MixedPlaylistQueue?
    @Published var queue: [TrackItem] = []
    @Published var queueIndex: Int = 0
    @Published var queueVersion: UInt64 = 0
    @Published private(set) var queueMix: QueueMix = .similar
    @Published private(set) var loadingQueueMix = false
    @Published private(set) var queueMixMessage: String?
    @Published var isPlaying: Bool = false
    @Published var isBuffering: Bool = false
    @Published var isResolving: Bool = false
    let playbackClock = PlaybackClock()
    var positionMs: Int64 { playbackClock.time.positionMs }
    var durationMs: Int64 { playbackClock.time.durationMs }
    private var pendingResumeMs: Int64?
    private var lastSessionSave: TimeInterval = 0
    private var activeSeek: UUID?
    private static let playbackSessionKey = "playback_session_v1"
    private static let playbackPositionKey = "playback_position_v1"
    private struct PlaybackPositionSnapshot: Codable {
        let trackId: String
        let positionMs: Int64
        let durationMs: Int64
    }
    private var memoryCancellables = Set<AnyCancellable>()
    @Published var qualityBadge: String = ""
    @Published var sourceLabel: String = ""
    @Published var activeAudio: ResolvedAudio? = nil
    @Published var activeSourceOverride: AudioSourceId = .AUTO
    @Published var availableSources: [ResolvedAudio] = []
    @Published var resolveTrace: [ResolveTraceEntry] = []
    @Published var resolveMs: Int64 = 0
    @Published var probingSources: Bool = false

    @Published var mixState: MixLifecycleState = .idle
    @Published var mixProgress: Float? = nil
    @Published var mixBpm: Float? = nil
    @Published var previousTrackThumb: String? = nil
    @Published var previousTrackPalette: ArtworkPalette? = nil

    var isMixing: Bool { mixState == .mixing && mixProgress != nil }

    @Published var shuffleEnabled: Bool = false
    @Published var repeatOne: Bool = false
    @Published var sleepTimerRemainingMs: Int64 = 0
    @Published var sleepAfterCurrentTrack: Bool = false
    @Published var abLoopStartMs: Int64? = nil
    @Published var abLoopEndMs: Int64? = nil

    @Published var lyrics: LyricsResponse = LyricsResponse()
    @Published var lyricsLoading: Bool = false
    @Published var translatingLyrics: Bool = false
    private var resolveBgTask: UIBackgroundTaskIdentifier = .invalid

    private func beginResolveBackgroundTask() {
        endResolveBackgroundTask()
        resolveBgTask = UIApplication.shared.beginBackgroundTask(withName: "ResolveAndStartTrack") { [weak self] in
            Task { @MainActor in
                self?.endResolveBackgroundTask()
            }
        }
    }

    private func endResolveBackgroundTask() {
        guard resolveBgTask != .invalid else { return }
        let id = resolveBgTask
        resolveBgTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
    @Published var nowPlayingOpen: Bool = false {
        didSet {
            playerEngine.highPrecisionTicks = nowPlayingOpen
            if nowPlayingOpen, matchedYouTubeVideoId == nil,
               let track = currentTrack, !track.isSpotify, track.youtubeVideoOnly != true,
               let vid = track.youtubeVideoID {
                let cached = cachedCounterpart(for: vid)
                if cached.hit {
                    matchedYouTubeVideoId = cached.mvId
                }
            }
        }
    }
    @Published var sourceSheetOpen: Bool = false
    @Published var detailTrack: TrackItem? = nil
    @Published var settingsSection: String? = nil
    @Published var settingsQuery: String = ""

    var currentTrack: TrackItem? {
        (0..<queue.count).contains(queueIndex) ? queue[queueIndex] : nil
    }

    var recentSearchEntries: [RecentSearchEntry] {
        platform == .SPOTIFY ? recentSearchEntriesSp : recentSearchEntriesYt
    }

    var accentColor: Color {
        artworkPalette.accent
    }

    // MARK: - Services
    private let defaults = UserDefaults.standard
    private let loginCredentials = LoginCredentials(defaults: .standard, storage: KeychainLoginStorage())
    private var pendingRestores = Set<LoginProvider>()
    private var loginChecks: [PlatformMode: Date] = [:]
    private var websiteCleanup: [LoginProvider: Task<Void, Never>] = [:]
    private var lastRecordedListeningTrackID: String?
    private let session: URLSession
    private let ytm: YtmEngine
    private let spotify: SpotifyEngine
    let spotifyPodcasts: SpotifyPodcastStore
    let downloadManager: DownloadManager
    private let resolver: LosslessResolver
    let lyricsEngine: LyricsEngine
    private let playerEngine = AudioPlayerEngine()

    private var suggestTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    @Published private(set) var searchSubmitted = false
    private var collectionTask: Task<Void, Never>?
    @Published private var artistSyncTasks: [PlatformMode: Task<Void, Never>] = [:]
    private var libraryAccountRevisions: [PlatformMode: UUID] = [:]
    private var libraryWrites = Set<LibraryEntryID>()
    private var playTask: Task<Void, Never>?
    private var prefetchNextTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    private var tailScanTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var paletteTask: Task<Void, Never>?
    private var translateTask: Task<Void, Never>?
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var sleepTimerTask: Task<Void, Never>?
    private var queueMixTask: Task<Void, Never>?
    private var queueMixRequest = UUID()
    private var activePlaySeq: UInt64 = 0
    private var playbackRecovery = PlaybackRecovery()
    private var recoveryPositionMs: Int64?
    private var resolvingRecovery = false
    @Published private(set) var playbackError: String?
    @Published var youtubeVideoMode: Bool = false
    @Published private(set) var youtubeVideoURL: URL? = nil
    @Published private(set) var youtubeVideoFallbackURL: URL? = nil
    @Published private(set) var youtubeVideoHeaders: [String: String] = [:]
    @Published private(set) var youtubeVideoLoading: Bool = false
    @Published private(set) var youtubeVideoError: String? = nil
    @Published private(set) var youtubeVideoReady: Bool = false
    /// Tightly-synced counterpart MV `videoId` (within ±3s) for an audio-only YTM song; nil hides the video toggle so it stays a clean audio card.
    @Published private(set) var matchedYouTubeVideoId: String? = nil
    private struct CounterpartCacheEntry: Codable {
        let mvId: String?
        let cachedAt: TimeInterval
    }
    private var ytmCounterpartCache: [String: CounterpartCacheEntry] = [:]
    private var counterpartRevealDeadline: Date = .distantPast
    private static let counterpartCacheTTL: TimeInterval = 7 * 24 * 3600
    private static let counterpartCacheLimit = 400
    /// Selected YouTube Music video quality height cap: 0 = Tự động, 1080, 720, 480, 360.
    @Published var ytmVideoQualityHeight: Int = 0
    let ytmVideoPlayer: AVPlayer = {
        let p = AVPlayer()
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = true
        return p
    }()
    private var ytmLoadedVideoURL: URL? = nil
    private var youtubeVideoTask: Task<Void, Never>? = nil
    private var youtubeCounterpartTask: Task<Void, Never>? = nil
    private var activePrepareToken: MixPrepareToken? = nil
    private var activePlan: AutoMixPlan? = nil
    private var preparedNextIdx: Int = -1
    private var preparedStream: ResolvedAudio? = nil
    private var preparedLyrics: LyricsResponse? = nil
    private var promotedToken: MixPrepareToken? = nil
    private var tailScanKey: String? = nil
    private var tailBeat: BeatAnalysis? = nil
    private var localLikedYt: [TrackItem] = []
    private var localLikedSp: [TrackItem] = []
    private var localUnlikedIds: Set<String> = []

    nonisolated static func mergeLikedTracks(
        remote: [TrackItem],
        local: [TrackItem],
        unlikedIds: Set<String>
    ) -> [TrackItem] {
        var out: [TrackItem] = []
        out.reserveCapacity(local.count + remote.count)
        var seen = Set<String>()
        for t in local where !t.id.isEmpty && !unlikedIds.contains(t.id) {
            if seen.insert(t.id).inserted { out.append(t) }
        }
        for t in remote where !t.id.isEmpty && !unlikedIds.contains(t.id) {
            if seen.insert(t.id).inserted { out.append(t) }
        }
        return out
    }

    static func recordSearchQuery(
        _ entries: [RecentSearchEntry],
        query: String,
        limit: Int = 20
    ) -> [RecentSearchEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        let filtered = entries.filter {
            !($0.track == nil && $0.query.compare(q, options: .caseInsensitive) == .orderedSame)
        }
        return Array(([RecentSearchEntry(query: q)] + filtered).prefix(limit))
    }

    static func recordSearchTrack(
        _ entries: [RecentSearchEntry],
        track: TrackItem,
        limit: Int = 20
    ) -> [RecentSearchEntry] {
        guard !track.id.isEmpty else { return entries }
        let filtered = entries.filter { $0.track?.id != track.id }
        return Array(([RecentSearchEntry(track: track)] + filtered).prefix(limit))
    }

    static func removeSearchEntry(
        _ entries: [RecentSearchEntry],
        entry: RecentSearchEntry
    ) -> [RecentSearchEntry] {
        if let tid = entry.track?.id, !tid.isEmpty {
            return entries.filter { $0.track?.id != tid }
        }
        let q = entry.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter {
            !($0.track == nil && $0.query.trimmingCharacters(in: .whitespacesAndNewlines).compare(q, options: .caseInsensitive) == .orderedSame)
        }
    }

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 30
        cfg.httpShouldSetCookies = false
        let sess = URLSession(configuration: cfg)
        self.session = sess
        self.ytm = YtmEngine(session: sess)
        let spotifyEngine = SpotifyEngine(session: sess, defaults: defaults)
        self.spotify = spotifyEngine
        self.spotifyPodcasts = SpotifyPodcastStore(engine: spotifyEngine, youtube: ytm)
        self.downloadManager = DownloadManager()
        self.resolver = LosslessResolver(ytm: ytm, downloads: downloadManager)
        self.lyricsEngine = LyricsEngine(session: sess, ytm: ytm, spotify: spotifyEngine)

        restorePreferencesAndCaches()
        if let data = defaults.data(forKey: Self.podcastBookmarkKey),
           let bookmark = try? JSONDecoder().decode(PodcastPlaybackBookmark.self, from: data),
           let entry = bookmark.restoredEntry(in: spotifyPodcasts.listeningHistory) {
            podcastAudioOnly = bookmark.audioOnly
            podcastMinimized = true
            podcastPlaybackEpisode = entry.episode
            pendingPodcastResume = entry
            spotifyPodcasts.beginPlaybackQueue(entry.episode)
        } else {
            restorePlaybackSession()
        }
        wirePlayerCallbacks()
        observeMemoryAndLifecycle()
        refreshDownloads()
        refreshAll()
        Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.loadBrowseIfNeeded()
        }
    }

    private func observeMemoryAndLifecycle() {
        let nc = NotificationCenter.default
        nc.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                self?.navigation.evictHiddenTabs()
                URLCache.shared.removeAllCachedResponses()
                Task(priority: .utility) {
                    await ArtworkLoader.shared.evictMemoryCache()
                }
            }
            .store(in: &memoryCancellables)

        nc.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.savePlaybackSession(force: false)
                Task(priority: .utility) {
                    await ArtworkLoader.shared.evictMemoryCache()
                }
            }
            .store(in: &memoryCancellables)
    }

    private func restorePreferencesAndCaches() {
        if let saved = defaults.string(forKey: "catalog_platform"), let mode = PlatformMode(rawValue: saved) {
            platform = mode
            artworkPalette = ArtworkPalette.base(platform: mode, preset: settings.themePreset)
        }
        if let savedFilter = defaults.string(forKey: "selected_spotify_filter"), !savedFilter.isEmpty {
            selectedSpotifyFilter = savedFilter
        }
        recentlyPlayedYouTubeArtists = defaults.stringArray(forKey: "ytm_recently_played_artists") ?? []
        if let history = defaults.data(forKey: "spotify_recent_tracks"),
           let tracks = try? JSONDecoder().decode([TrackItem].self, from: history) {
            recentlyPlayedSpotifyTracks = tracks
            spotifyPlayDates = defaults.dictionary(forKey: "spotify_play_dates") as? [String: Date] ?? [:]
        }
        ytm.cookie = restoredLogin(.youtube)
        spotify.spDc = restoredLogin(.spotify)

        let loadedSettings = AppSettings.load(defaults: defaults)
        settings = loadedSettings
        playerEngine.applyEqualizer(enabled: loadedSettings.eqEnabled, bands: loadedSettings.eqBandsMb,
                                    bassBoost: loadedSettings.bassBoostStrength)
        artworkPalette = ArtworkPalette.base(platform: platform, preset: loadedSettings.themePreset)
        ytmSignedIn = ytm.isSignedIn
        spotifySignedIn = spotify.isSignedIn
        spotifyPodcasts.reset(signedIn: spotifySignedIn)

        if let data = defaults.data(forKey: "recent_entries_yt"),
           let list = try? JSONDecoder().decode([RecentSearchEntry].self, from: data) {
            recentSearchEntriesYt = list
        } else {
            recentSearchEntriesYt = (defaults.string(forKey: "recent_yt") ?? "")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { RecentSearchEntry(query: $0) }
        }
        if let data = defaults.data(forKey: "recent_entries_sp"),
           let list = try? JSONDecoder().decode([RecentSearchEntry].self, from: data) {
            recentSearchEntriesSp = list
        } else {
            recentSearchEntriesSp = (defaults.string(forKey: "recent_sp") ?? "")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { RecentSearchEntry(query: $0) }
        }

        defaults.removeObject(forKey: "cache_ytm_home")
        if let data = defaults.data(forKey: "cache_ytm_home_vi"),
           let home = try? JSONDecoder().decode(YtmHomeResponse.self, from: data) {
            ytmHome = home
            ytmMoodCache["Tất cả"] = (home, Date())
        }
        defaults.removeObject(forKey: "cache_sp_home")
        defaults.removeObject(forKey: "cache_sp_genres")
        if let data = defaults.data(forKey: "cache_sp_genres_v2"),
           let sections = try? JSONDecoder().decode([SpotifyBrowseSection].self, from: data),
           !sections.isEmpty {
            spotifyBrowseSections = sections
        }
        defaults.removeObject(forKey: "cache_ytm_genres")
        if let data = defaults.data(forKey: "cache_ytm_genres_vi"),
           let sections = try? JSONDecoder().decode([SpotifyBrowseSection].self, from: data),
           !sections.isEmpty {
            ytmBrowseSections = sections
        }
        var cachedYtmLib = YtmLibraryResponse()
        if let data = defaults.data(forKey: "cache_ytm_lib"),
           let lib = try? JSONDecoder().decode(YtmLibraryResponse.self, from: data) {
            cachedYtmLib = lib
        }
        var cachedSpLib = SpotifyLibraryResponse()
        if let data = defaults.data(forKey: "cache_sp_lib"),
           let lib = try? JSONDecoder().decode(SpotifyLibraryResponse.self, from: data) {
            cachedSpLib = lib
        }
        if let data = defaults.data(forKey: "local_liked_yt"),
           let list = try? JSONDecoder().decode([TrackItem].self, from: data) {
            localLikedYt = list
        }
        if let data = defaults.data(forKey: "local_liked_sp"),
           let list = try? JSONDecoder().decode([TrackItem].self, from: data) {
            localLikedSp = list
        }
        localUnlikedIds = Set(
            (defaults.string(forKey: "local_unliked_ids") ?? "")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let mergedYtmLiked = Self.mergeLikedTracks(remote: cachedYtmLib.liked, local: localLikedYt, unlikedIds: localUnlikedIds)
        ytmLibrary = YtmLibraryResponse(liked: mergedYtmLiked, playlists: cachedYtmLib.playlists)
        let mergedSpLiked = Self.mergeLikedTracks(remote: cachedSpLib.likedTracks, local: localLikedSp, unlikedIds: localUnlikedIds)
        spotifyLibrary = SpotifyLibraryResponse(
            likedTotal: max(cachedSpLib.likedTotal, mergedSpLiked.count),
            likedTracks: mergedSpLiked,
            playlists: cachedSpLib.playlists
        )
        if let data = defaults.data(forKey: "cache_sp_artists"),
           let artists = try? JSONDecoder().decode([SavedArtist].self, from: data), !artists.isEmpty {
            providerArtists[.SPOTIFY] = artists
        }
        if let data = defaults.data(forKey: "cache_ytm_artists"),
           let artists = try? JSONDecoder().decode([SavedArtist].self, from: data), !artists.isEmpty {
            providerArtists[.YOUTUBE] = artists
        }
        if let data = defaults.data(forKey: "cache_ytm_counterpart_v1"),
           let entries = try? JSONDecoder().decode([String: CounterpartCacheEntry].self, from: data) {
            let cutoff = Date().timeIntervalSince1970 - Self.counterpartCacheTTL
            ytmCounterpartCache = entries.filter { $0.value.cachedAt >= cutoff }
        }
    }

    private func restorePlaybackSession() {
        guard let data = defaults.data(forKey: Self.playbackSessionKey),
              let saved = try? JSONDecoder().decode(PlaybackSession.self, from: data),
              saved.queue.indices.contains(saved.index) else { return }
        let track = saved.queue[saved.index]
        queue = saved.queue
        queueIndex = saved.index
        var restoredPos = saved.positionMs
        var restoredReportedDur = saved.durationMs
        if let posData = defaults.data(forKey: Self.playbackPositionKey),
           let posSnap = try? JSONDecoder().decode(PlaybackPositionSnapshot.self, from: posData),
           posSnap.trackId == track.id {
            restoredPos = posSnap.positionMs
            if posSnap.durationMs > 0 { restoredReportedDur = posSnap.durationMs }
        }
        let expectedDuration = Int64(track.effectiveDurationSec) * 1_000
        let restoredDuration = PlaybackDuration.resolve(
            reportedMs: restoredReportedDur,
            expectedMs: expectedDuration
        )
        playbackClock.update(positionMs: PlaybackDuration.resumePosition(restoredPos, durationMs: restoredDuration), durationMs: restoredDuration)
        pendingResumeMs = positionMs
        refreshArtworkPalette(track)
        lyricsLoading = true
        Task {
            let fetched = await lyricsEngine.fetch(track: track)
            if pendingResumeMs != nil && currentTrack?.id == track.id {
                if fetched.source == "YouTube Captions",
                   let upgraded = await lyricsEngine.upgradeAsrLyricsFromAudio(track: track, fallbackAsrLines: fetched.lines),
                   pendingResumeMs != nil && currentTrack?.id == track.id {
                    lyrics = upgraded
                    lyricsLoading = false
                    applyTranslationIfNeeded(trackId: track.id, base: upgraded, lang: settings.lyricsTranslateLang)
                } else if pendingResumeMs != nil && currentTrack?.id == track.id {
                    lyrics = fetched
                    lyricsLoading = false
                    applyTranslationIfNeeded(trackId: track.id, base: fetched, lang: settings.lyricsTranslateLang)
                    if fetched.isSynthesizedPlain, let plain = fetched.plain, !plain.isEmpty {
                        triggerBackgroundPlainAlignment(track: track, plain: plain)
                    } else if let remixText = remixReferenceTextIfNeeded(track: track, lyrics: fetched, audio: activeAudio) {
                        triggerBackgroundPlainAlignment(track: track, plain: remixText)
                    }
                }
            }
        }
    }

    private static let persistQueue = DispatchQueue(label: "com.spotube.persistence", qos: .utility)

    private func persistAsync<T: Encodable>(_ value: T, forKey key: String) {
        let storeDefaults = self.defaults
        Self.persistQueue.async {
            if let data = try? JSONEncoder().encode(value) {
                storeDefaults.set(data, forKey: key)
            }
        }
    }

    func savePlaybackSession(force: Bool = true) {
        guard let track = currentTrack else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard force || uptime - lastSessionSave >= 10 else { return }
        lastSessionSave = uptime
        let posSnapshot = PlaybackPositionSnapshot(
            trackId: track.id,
            positionMs: positionMs,
            durationMs: durationMs
        )
        persistAsync(posSnapshot, forKey: Self.playbackPositionKey)
        if force {
            let snapshot = PlaybackSession(
                queue: queue, index: queueIndex,
                positionMs: positionMs, durationMs: durationMs
            )
            persistAsync(snapshot, forKey: Self.playbackSessionKey)
        }
    }

    private func wirePlayerCallbacks() {
        playerEngine.onTick = { [weak self] posMs, playerDurMs, playing, buffering in
            guard let self, self.currentTrack != nil, !self.isResolving else { return }
            if self.isPlaying != playing { self.isPlaying = playing }
            if self.isBuffering != buffering { self.isBuffering = buffering }
            if playing, !buffering, let track = self.currentTrack, track.id != self.lastRecordedListeningTrackID {
                self.lastRecordedListeningTrackID = track.id
                self.lastActivityTickAt = .now
                self.recordUnifiedTrackStart(track)
                if track.isSpotify {
                    let history = [track] + self.recentlyPlayedSpotifyTracks.filter { $0.libraryKey != track.libraryKey }
                    self.recentlyPlayedSpotifyTracks = Array(history.prefix(36))
                    let keys = Set(self.recentlyPlayedSpotifyTracks.map(\.libraryKey))
                    self.spotifyPlayDates = self.spotifyPlayDates.filter { keys.contains($0.key) }
                    self.spotifyPlayDates[track.libraryKey] = .now
                    self.defaults.set(self.spotifyPlayDates, forKey: "spotify_play_dates")
                    self.persistAsync(self.recentlyPlayedSpotifyTracks, forKey: "spotify_recent_tracks")
                } else if track.youtubeVideoID != nil {
                    let history = [track] + self.recentlyPlayedYouTubeTracks.filter { $0.libraryKey != track.libraryKey }
                    self.recentlyPlayedYouTubeTracks = Array(history.prefix(36))
                    let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !artist.isEmpty, artist != self.recentlyPlayedYouTubeArtists.first {
                        var artists = self.recentlyPlayedYouTubeArtists
                        artists.removeAll { $0.compare(artist, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
                        artists.insert(artist, at: 0)
                        self.recentlyPlayedYouTubeArtists = Array(artists.prefix(24))
                        self.defaults.set(self.recentlyPlayedYouTubeArtists, forKey: "ytm_recently_played_artists")
                    }
                }
            }
            if playing, !buffering, let track = self.currentTrack {
                let now = Date()
                if let prev = self.lastActivityTickAt {
                    let delta = Int(now.timeIntervalSince(prev))
                    if delta >= 5 {
                        self.lastActivityTickAt = now
                        self.listeningActivity.accumulateListeningSeconds(min(delta, 15), forTrackId: track.id)
                    }
                } else {
                    self.lastActivityTickAt = now
                }
            } else {
                self.lastActivityTickAt = nil
            }

            let fallbackDur = Int64(self.currentTrack?.effectiveDurationSec ?? 0) * 1000
            let expectedDur = (self.activeAudio?.durationMs ?? 0) > 0 ? (self.activeAudio?.durationMs ?? 0) : fallbackDur
            let effectiveDur = PlaybackDuration.resolve(
                reportedMs: playerDurMs,
                expectedMs: expectedDur
            )
            let followsPlayer = self.activeSeek == nil && self.pendingResumeMs == nil
            let position = effectiveDur > 0 ? min(max(posMs, 0), effectiveDur) : max(posMs, 0)
            if playing, let resumeAt = self.recoveryPositionMs, position - resumeAt >= 30_000 {
                self.playbackRecovery = PlaybackRecovery()
                self.recoveryPositionMs = nil
            }
            let restoringPosition = !playing && self.recoveryPositionMs.map { position < $0 } == true
            self.playbackClock.update(positionMs: followsPlayer && !restoringPosition ? position : nil,
                                       durationMs: effectiveDur)
            if followsPlayer { self.savePlaybackSession(force: false) }

            if let a = self.abLoopStartMs, let b = self.abLoopEndMs, b > a + 500, posMs >= b, playing {
                self.playerEngine.seek(toMs: a)
            }
            self.evaluateAutoMixTick(posMs: posMs, durMs: effectiveDur)
        }
        playerEngine.onMixPrepared = { [weak self] tok in
            guard let self, self.activePrepareToken == tok, self.queueVersion == tok.queueVersion else { return }
            if self.mixState == .preparing {
                self.mixState = .ready
            }
        }
        playerEngine.onMixFailed = { [weak self] tok in
            guard let self, self.activePrepareToken == tok else { return }
            self.activePrepareToken = nil
            if self.mixState == .preparing || self.mixState == .ready {
                self.mixState = .idle
            }
        }
        playerEngine.onMixProgress = { [weak self] p in
            guard let self else { return }
            if self.mixState != .mixing { self.mixState = .mixing }
            if self.mixProgress != p { self.mixProgress = p }
        }
        playerEngine.onMixCompleted = { [weak self] tok in
            self?.promoteCompletedMix(token: tok)
        }
        playerEngine.onMixInterrupted = { [weak self] in
            self?.cancelMixState()
        }
        playerEngine.onEnded = { [weak self] in
            self?.handleTrackEnded()
        }
        playerEngine.onError = { [weak self] message in
            guard let self else { return }
            self.recoverPlayback(after: self.activeAudio?.sourceId, message: message)
        }
        playerEngine.onRemoteNext = { [weak self] in self?.nextTrack() }
        playerEngine.onRemotePrevious = { [weak self] in self?.prevTrack() }
        playerEngine.onRemoteToggle = { [weak self] in self?.togglePlayPause() }
    }

    private func evaluateAutoMixTick(posMs: Int64, durMs: Int64) {
        if playerEngine.isMixingActive || podcastPlaybackEpisode != nil || abLoopStartMs != nil { return }
        guard let curr = currentTrack else { return }
        let mode = settings.transitionMode
        guard mode != .OFF, !repeatOne, !sleepAfterCurrentTrack, isPlaying, durMs > 6000 else { return }

        let remMs = max(durMs - posMs, 0)

        // Tail PCM scan (~30s before end) off main actor
        if let active = activeAudio, !active.isHls, active.httpHeaders.isEmpty,
           remMs <= 30_000, tailScanKey != active.url, let url = URL(string: active.url) {
            let key = active.url
            tailScanKey = key
            tailScanTask?.cancel()
            tailScanTask = Task {
                let scanned = await AudioPcmAnalyzerActor.shared.analyzeTail(key: key, url: url, durationMs: durMs, isHls: active.isHls)
                if !Task.isCancelled && self.tailScanKey == key {
                    self.tailBeat = scanned
                }
            }
        }

        let nextIdx: Int
        if shuffleEnabled {
            guard queue.count > 1 else { return }
            if preparedNextIdx >= 0, preparedNextIdx < queue.count, preparedNextIdx != queueIndex,
               activePrepareToken?.fromId == curr.id, activePrepareToken?.queueVersion == queueVersion {
                nextIdx = preparedNextIdx
            } else {
                let choices = (0..<queue.count).filter { $0 != queueIndex }
                guard let picked = choices.randomElement() else { return }
                nextIdx = picked
            }
        } else {
            let sequential = queueIndex + 1
            guard sequential < queue.count else { return }
            nextIdx = sequential
        }
        let nextTrack = queue[nextIdx]

        let tok = MixPrepareToken(fromId: curr.id, toId: nextTrack.id, queueVersion: queueVersion)
        if remMs <= AutoMixPlanner.prepareLeadMs, activePrepareToken != tok, abLoopStartMs == nil {
            prepareUpcomingTrackB(token: tok, nextIdx: nextIdx, nextTrack: nextTrack)
        }

        if activePrepareToken == tok, playerEngine.isStandbyReady(for: tok) {
            let plan = AutoMixPlanner.planAutoMix(
                mode: mode,
                crossfadeSecs: settings.crossfadeDurationSec,
                repeatOne: repeatOne,
                sequentialAlbum: false,
                tailA: tailBeat,
                headB: preparedHeadBeat,
                remainingAMs: remMs
            )
            activePlan = plan
            if plan.blendMs > 0 && remMs <= Int64(plan.blendMs) {
                if playerEngine.beginAutoMix(token: tok, plan: plan, normalizeVolume: settings.normalizeVolume) {
                    previousTrackThumb = curr.thumb
                    previousTrackPalette = artworkPalette
                    mixBpm = plan.effectiveBBpm ?? tailBeat?.bpm
                    mixState = .mixing
                    mixProgress = 0.001
                }
            }
        }
    }

    private var preparedHeadBeat: BeatAnalysis?

    private func prepareUpcomingTrackB(token: MixPrepareToken, nextIdx: Int, nextTrack: TrackItem) {
        prepareTask?.cancel()
        activePrepareToken = token
        preparedNextIdx = nextIdx
        preparedStream = nil
        preparedLyrics = nil
        preparedHeadBeat = nil
        promotedToken = nil
        mixState = .preparing

        prepareTask = Task {
            // Prefetch next track's lyrics independently so slow lyrics/transcription never blocks AutoMix audio readiness.
            Task { [weak self] in
                guard let self else { return }
                let fetchedLyr = await self.lyricsEngine.fetch(track: nextTrack)
                if !Task.isCancelled, self.activePrepareToken == token, self.queueVersion == token.queueVersion {
                    self.preparedLyrics = fetchedLyr
                }
            }
            do {
                let res = try await resolver.resolve(track: nextTrack, settings: settings, preferredSource: .AUTO)
                guard !Task.isCancelled, self.activePrepareToken == token, self.queueVersion == token.queueVersion else {
                    return
                }
                let stream = res.selected
                self.preparedStream = stream

                var headBeat: BeatAnalysis? = nil
                if self.settings.transitionMode == .AUTOMIX, !stream.isHls, stream.httpHeaders.isEmpty,
                   let url = URL(string: stream.url) {
                    headBeat = await AudioPcmAnalyzerActor.shared.analyzeHead(key: stream.url, url: url, isHls: stream.isHls)
                }
                guard !Task.isCancelled, self.activePrepareToken == token, self.queueVersion == token.queueVersion else {
                    return
                }
                guard let streamUrl = URL(string: stream.url) else {
                    self.activePrepareToken = nil
                    self.mixState = .idle
                    return
                }
                self.preparedHeadBeat = headBeat
                let hint = AutoMixPlanner.planAutoMix(
                    mode: self.settings.transitionMode,
                    crossfadeSecs: self.settings.crossfadeDurationSec,
                    repeatOne: self.repeatOne,
                    sequentialAlbum: AutoMixPlanner.isSequentialAlbumPair(curr: self.currentTrack, next: nextTrack, shuffled: self.shuffleEnabled),
                    tailA: self.tailBeat,
                    headB: headBeat,
                    remainingAMs: 16_000
                )
                let nextExpectedDur = stream.durationMs > 0 ? stream.durationMs : Int64(nextTrack.effectiveDurationSec) * 1000
                self.playerEngine.prepareStandbyNext(
                    token: token,
                    url: streamUrl,
                    seekToMs: Int64(hint.entrySkipMs),
                    isHls: stream.isHls,
                    headers: stream.httpHeaders,
                    expectedDurationMs: nextExpectedDur,
                    nextTrack: nextTrack
                )
            } catch {
                if self.activePrepareToken == token {
                    self.activePrepareToken = nil
                    self.mixState = .idle
                }
            }
        }
    }

    private func promoteCompletedMix(token: MixPrepareToken) {
        guard promotedToken != token else { return }
        guard queueVersion == token.queueVersion,
              preparedNextIdx >= 0 && preparedNextIdx < queue.count,
              queue[preparedNextIdx].id == token.toId,
              let stream = preparedStream else {
            cancelMixState()
            return
        }
        promotedToken = token
        let nextTrack = queue[preparedNextIdx]
        let newDur = stream.durationMs > 0 ? stream.durationMs : Int64(nextTrack.effectiveDurationSec) * 1000
        let lyr = preparedLyrics ?? LyricsResponse()

        activePrepareToken = nil
        activePlan = nil
        preparedStream = nil
        preparedLyrics = nil
        preparedHeadBeat = nil
        tailScanKey = nil
        tailBeat = nil

        playbackRecovery = PlaybackRecovery()
        recoveryPositionMs = nil
        playbackError = nil
        queueIndex = preparedNextIdx
        queueVersion &+= 1
        isPlaying = true
        isResolving = false
        isBuffering = false
        playbackClock.update(positionMs: playerEngine.currentPositionMs, durationMs: newDur)
        activeAudio = stream
        qualityBadge = stream.qualityBadge()
        sourceLabel = stream.sourceLabel
        lyrics = lyr
        mixState = .completed
        mixProgress = nil
        mixBpm = nil
        previousTrackThumb = nil
        previousTrackPalette = nil

        refreshArtworkPalette(nextTrack)
        savePlaybackSession()
        if lyr.lines.isEmpty {
            lyricsLoading = true
            Task {
                let fetched = await lyricsEngine.fetch(track: nextTrack)
                if self.currentTrack?.id == nextTrack.id {
                    if fetched.source == "YouTube Captions",
                       let upgraded = await self.lyricsEngine.upgradeAsrLyricsFromAudio(track: nextTrack, fallbackAsrLines: fetched.lines),
                       self.currentTrack?.id == nextTrack.id {
                        self.lyrics = upgraded
                        self.lyricsLoading = false
                        self.applyTranslationIfNeeded(trackId: nextTrack.id, base: upgraded, lang: self.settings.lyricsTranslateLang)
                    } else if self.currentTrack?.id == nextTrack.id {
                        self.lyrics = fetched
                        self.lyricsLoading = false
                        self.applyTranslationIfNeeded(trackId: nextTrack.id, base: fetched, lang: self.settings.lyricsTranslateLang)
                        if fetched.isSynthesizedPlain, let plain = fetched.plain, !plain.isEmpty {
                            self.triggerBackgroundPlainAlignment(track: nextTrack, plain: plain)
                        } else if let remixText = self.remixReferenceTextIfNeeded(track: nextTrack, lyrics: fetched, audio: self.activeAudio) {
                            self.triggerBackgroundPlainAlignment(track: nextTrack, plain: remixText)
                        }
                    }
                }
            }
        } else {
            applyTranslationIfNeeded(trackId: nextTrack.id, base: lyr, lang: settings.lyricsTranslateLang)
            if lyr.isSynthesizedPlain, let plain = lyr.plain, !plain.isEmpty {
                triggerBackgroundPlainAlignment(track: nextTrack, plain: plain)
            } else if let remixText = remixReferenceTextIfNeeded(track: nextTrack, lyrics: lyr, audio: activeAudio) {
                triggerBackgroundPlainAlignment(track: nextTrack, plain: remixText)
            }
        }
        if mixState == .completed { mixState = .idle }
    }

    func cancelMixState() {
        prepareTask?.cancel()
        tailScanTask?.cancel()
        activePrepareToken = nil
        activePlan = nil
        preparedNextIdx = -1
        preparedStream = nil
        preparedLyrics = nil
        preparedHeadBeat = nil
        promotedToken = nil
        playerEngine.cancelAutoMix()
        let wasMixing = isMixing
        mixProgress = nil
        mixBpm = nil
        previousTrackThumb = nil
        previousTrackPalette = nil
        mixState = wasMixing ? .cancelled : .idle
        if mixState == .cancelled { mixState = .idle }
    }

    func setTransitionMode(_ mode: TransitionMode) {
        updateSettings { $0.transitionMode = mode }
        if mode == .OFF {
            cancelMixState()
        }
    }

    func toggleAutoMixFromUpNext() {
        setTransitionMode(settings.transitionMode == .AUTOMIX ? .OFF : .AUTOMIX)
    }

    private func handleTrackEnded() {
        guard mixedPlaylist?.current.episode == nil else { return }
        if sleepAfterCurrentTrack {
            sleepAfterCurrentTrack = false
            isPlaying = false
            return
        }
        if repeatOne {
            playbackRecovery = PlaybackRecovery()
            recoveryPositionMs = nil
            playbackClock.update(positionMs: 0)
            savePlaybackSession()
            let request = UUID()
            activeSeek = request
            playerEngine.restartFromBeginning { [weak self] in
                guard let self, self.activeSeek == request else { return }
                self.activeSeek = nil
            }
            return
        }
        if let mixedPlaylist {
            if mixedPlaylist.index + 1 < mixedPlaylist.rows.count { nextTrack() }
            else { isPlaying = false }
            return
        }
        if shuffleEnabled && queue.count > 1 {
            queueIndex = Int.random(in: 0..<queue.count)
            playCurrent()
            return
        }
        if settings.autoplay {
            if queueIndex + 1 < queue.count {
                nextTrack()
            } else {
                isPlaying = false
                remixQueue(playWhenReady: true)
            }
        } else {
            isPlaying = false
            playbackClock.update(positionMs: 0)
        }
    }

    // MARK: - Settings & Theme

    func updateSettings(_ transform: (inout AppSettings) -> Void) {
        let prev = settings
        var next = prev
        transform(&next)
        next = next.clamped()
        settings = next
        AppSettings.save(next, defaults: defaults)

        if prev.playbackSpeed != next.playbackSpeed {
            playerEngine.setPlaybackSpeed(next.playbackSpeed)
        }
        if prev.normalizeVolume != next.normalizeVolume {
            playerEngine.applyVolume(normalize: next.normalizeVolume)
        }
        if prev.eqEnabled != next.eqEnabled || prev.eqBandsMb != next.eqBandsMb ||
            prev.bassBoostStrength != next.bassBoostStrength {
            playerEngine.applyEqualizer(enabled: next.eqEnabled, bands: next.eqBandsMb,
                                        bassBoost: next.bassBoostStrength)
        }
        if prev.dynamicColor != next.dynamicColor || prev.themePreset != next.themePreset {
            refreshArtworkPalette(currentTrack)
        }
        if prev.lyricsTranslateLang != next.lyricsTranslateLang {
            applyTranslationIfNeeded(trackId: currentTrack?.id, base: lyrics, lang: next.lyricsTranslateLang)
        }
    }

    private func refreshArtworkPalette(_ track: TrackItem?) {
        paletteTask?.cancel()
        let trackPlatform: PlatformMode = track.map { $0.isSpotify ? .SPOTIFY : .YOUTUBE } ?? platform
        playingArtworkPalette = track.map { _ in ArtworkPalette.base(platform: trackPlatform, preset: settings.themePreset) }
        guard let track,
              let source = track.artworkURL else {
            artworkPalette = ArtworkPalette.base(platform: platform, preset: settings.themePreset)
            return
        }
        artworkPalette = ArtworkPalette.base(platform: settings.dynamicColor ? trackPlatform : platform, preset: settings.themePreset)
        let urls = ArtworkURL.candidates(primary: source, fallback: track.youtubeThumbnailURL)
        guard !urls.isEmpty else { return }
        let trackID = track.id
        paletteTask = Task { [weak self] in
            guard let image = await ArtworkLoader.shared.image(from: urls, maximumPixels: 160),
                  !Task.isCancelled else { return }
            let extracted = await Task.detached(priority: .utility) {
                ArtworkPalette.extract(from: image)
            }.value
            guard let self, let extracted, !Task.isCancelled, self.currentTrack?.id == trackID else { return }
            self.playingArtworkPalette = extracted
            if self.settings.dynamicColor { self.artworkPalette = extracted }
        }
    }

    // MARK: - Platform, Tabs, Home, Library

    func switchPlatform(to: PlatformMode) {
        guard platform != to else { return }
        suggestTask?.cancel()
        searchTask?.cancel()
        collectionTask?.cancel()
        if searchSubmitted { searchSubmitted = false }
        // Hidden tabs belong to the previous catalog. Recreate them only on first use.
        navigation.resetForPlatformChange()
        platform = to
        defaults.set(to.rawValue, forKey: "catalog_platform")
        if searchActive { searchActive = false }
        if loadingSuggestions { loadingSuggestions = false }
        if loadingSearch { loadingSearch = false }
        if searchError != nil { searchError = nil }
        usingLocalSearch = false
        if loadingCollection { loadingCollection = false }
        if suggest.catalog != nil || suggest.hasAnyContent { suggest = SuggestResponse() }
        if searchResults != nil { searchResults = nil }
        if ytmSearchPage != nil { ytmSearchPage = nil }
        if !ytmSearchChips.isEmpty { ytmSearchChips = [] }
        if selectedYtmSearchParams != nil { selectedYtmSearchParams = nil }
        if loadingYtmMore { loadingYtmMore = false }
        if collectionDetail != nil { collectionDetail = nil }
        if personalPlaylistID != nil { personalPlaylistID = nil }
        if likedSongsOpen { likedSongsOpen = false }
        if podcastShow != nil { podcastShow = nil }
        if podcastEpisode != nil { podcastEpisode = nil }
        if error != nil { error = nil }
        if !(settings.dynamicColor && currentTrack != nil) {
            artworkPalette = ArtworkPalette.base(platform: to, preset: settings.themePreset)
        }
        loadHomeIfNeeded()
        loadLibraryIfNeeded()
        loadBrowseIfNeeded()
    }

    func selectTab(_ newTab: MainTab) {
        if tab == .SEARCH && newTab != .SEARCH && searchActive {
            endSearch()
        }
        collectionTask?.cancel()
        navigation.select(newTab)
        if collectionDetail != nil { collectionDetail = nil }
        if personalPlaylistID != nil { personalPlaylistID = nil }
        if likedSongsOpen { likedSongsOpen = false }
        if podcastShow != nil { podcastShow = nil }
        if podcastEpisode != nil { podcastEpisode = nil }
        if loadingCollection { loadingCollection = false }
        if error != nil { error = nil }
        // Defer tab data hydration until after the 160ms tab-switch transition completes
        // so loading flags never trigger a second layout pass mid-animation.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, self.navigation.selected == newTab else { return }
            switch newTab {
            case .HOME, .SEARCH: self.loadHomeIfNeeded()
            case .GENRES: self.loadBrowseIfNeeded()
            case .LIBRARY: self.loadLibraryIfNeeded()
            case .SETTINGS: break
            }
        }
    }

    func loadDiscoveryVideos(force: Bool = false) async {
        guard force || discoveryVideos.isEmpty,
              let videos = try? await ytm.searchVideos("MV nhạc Việt mới nhất"),
              !Task.isCancelled else { return }
        discoveryVideos = Array(videos.prefix(8)).map { v in
            var item = v
            item.youtubeVideoOnly = true
            return item
        }
    }

    private func restoredLogin(_ provider: LoginProvider) -> String? {
        do {
            let value = try loginCredentials.restore(provider)
            pendingRestores.remove(provider)
            return value
        } catch {
            pendingRestores.insert(provider)
            self.error = "Chưa thể đọc phiên đăng nhập. Ứng dụng sẽ thử lại khi mở khóa."
            return nil
        }
    }

    private func saveLogin(_ value: String, for provider: LoginProvider) -> Bool {
        do {
            try loginCredentials.save(value, for: provider)
            pendingRestores.remove(provider)
            return true
        } catch {
            activeLogin = nil
            self.error = "Không lưu được phiên vào Keychain. Vui lòng thử đăng nhập lại."
            return false
        }
    }

    private func removeLogin(_ provider: LoginProvider) {
        pendingRestores.remove(provider)
        do {
            try loginCredentials.remove(provider)
        } catch {
            pendingRestores.insert(provider)
            self.error = "Đã đăng xuất. Ứng dụng sẽ thử xóa lại phiên trong Keychain khi mở khóa."
        }
        websiteCleanup[provider] = Task {
            let store = WKWebsiteDataStore.default()
            let types = WKWebsiteDataStore.allWebsiteDataTypes()
            let records = await store.dataRecords(ofTypes: types)
            await store.removeData(ofTypes: types, for: records.filter { provider.owns($0.displayName) })
            let cookies = store.httpCookieStore
            for cookie in await cookies.allCookies() where provider.owns(cookie.domain) {
                await cookies.deleteCookie(cookie)
            }
        }
    }

    func checkLogins() async {
        for provider in Array(pendingRestores) {
            guard let value = restoredLogin(provider) else { continue }
            if provider == .spotify {
                spotify.spDc = value
                spotifySignedIn = spotify.isSignedIn
                spotifyPodcasts.reset(signedIn: spotifySignedIn)
            } else {
                ytm.cookie = value
                ytmSignedIn = ytm.isSignedIn
            }
            refreshAll()
        }
        async let spotifyCheck: Void = validateLogin(.SPOTIFY)
        async let youtubeCheck: Void = validateLogin(.YOUTUBE)
        _ = await (spotifyCheck, youtubeCheck)
    }

    private func validateLogin(_ mode: PlatformMode) async {
        guard isLibrarySignedIn(on: mode),
              Date().timeIntervalSince(loginChecks[mode] ?? .distantPast) >= 300 else { return }
        let revision = libraryAccountRevisions[mode]
        do {
            if mode == .SPOTIFY { try await spotify.validateLogin() }
            else { try await ytm.validateLogin() }
            guard !Task.isCancelled, revision == libraryAccountRevisions[mode] else { return }
            loginChecks[mode] = Date()
        } catch LoginFailure.expired {
            guard !Task.isCancelled, revision == libraryAccountRevisions[mode] else { return }
            if mode == .SPOTIFY { signOutSpotify() }
            else { signOutGoogle() }
            let name = mode == .SPOTIFY ? "Spotify" : "YouTube Music"
            self.error = "Phiên \(name) đã hết hạn. Vui lòng đăng nhập lại."
        } catch {
            // A failed request does not establish that the account has expired.
        }
    }

    func openLogin(_ mode: PlatformMode) {
        let provider: LoginProvider = mode == .SPOTIFY ? .spotify : .youtube
        if let cleanup = websiteCleanup[provider] {
            Task {
                await cleanup.value
                guard activeLogin == nil else { return }
                activeLogin = mode
            }
        } else {
            activeLogin = mode
        }
    }

    func dismissLogin() {
        activeLogin = nil
    }

    private func resetYtmHome() {
        defaults.removeObject(forKey: "cache_ytm_home_vi")
        homeRequests[.YOUTUBE] = nil
        ytmHome = YtmHomeResponse()
        ytmMoodCache.removeAll()
        selectedYtmMood = "Tất cả"
        displayedYtmMood = selectedYtmMood
        ytmHomeUpdatedAt = nil
    }

    func onGoogleSignedIn(cookie: String) {
        guard saveLogin(cookie, for: .youtube) else { return }
        loginChecks[.YOUTUBE] = nil
        resetYtmHome()
        resetArtistSync(on: .YOUTUBE)
        ytm.cookie = cookie
        ytmSignedIn = ytm.isSignedIn
        activeLogin = nil
        error = nil
        loadHome(on: .YOUTUBE)
        loadLibrary(on: .YOUTUBE)
        startArtistSync(on: .YOUTUBE)
    }

    func signOutGoogle() {
        resetArtistSync(on: .YOUTUBE)
        resetYtmHome()
        libraryRequests[.YOUTUBE] = nil
        ytm.cookie = nil
        removeLogin(.youtube)
        ytmSignedIn = false
        let localOnly = localLikedYt.filter { !localUnlikedIds.contains($0.id) }
        ytmLibrary = YtmLibraryResponse(liked: localOnly)
        persistAsync(ytmLibrary, forKey: "cache_ytm_lib")
        if platform == .YOUTUBE { loadHome(force: true) }
    }

    func onSpotifySignedIn(spDc: String) {
        guard saveLogin(spDc, for: .spotify) else { return }
        loginChecks[.SPOTIFY] = nil
        resetArtistSync(on: .SPOTIFY)
        if spotify.spDc != spDc { clearSpotifyRecentHistory() }
        spotifyHome = SpotifyHomeResponse()
        defaults.removeObject(forKey: "cache_sp_home")
        spotify.spDc = spDc
        spotifySignedIn = true
        spotifyPodcasts.reset(signedIn: true)
        podcastShow = nil
        podcastEpisode = nil
        activeLogin = nil
        error = nil
        loadHome(on: .SPOTIFY)
        loadLibrary(on: .SPOTIFY)
        loadSpotifyBrowse(force: true)
        startArtistSync(on: .SPOTIFY)
    }

    func signOutSpotify() {
        resetArtistSync(on: .SPOTIFY)
        clearSpotifyRecentHistory()
        homeRequests[.SPOTIFY] = nil
        spotifyHome = SpotifyHomeResponse()
        defaults.removeObject(forKey: "cache_sp_home")
        libraryRequests[.SPOTIFY] = nil
        spotify.spDc = nil
        removeLogin(.spotify)
        spotifySignedIn = false
        spotifyPodcasts.reset(signedIn: false)
        podcastShow = nil
        podcastEpisode = nil
        let localOnly = localLikedSp.filter { !localUnlikedIds.contains($0.id) }
        spotifyLibrary = SpotifyLibraryResponse(likedTotal: localOnly.count, likedTracks: localOnly)
        persistAsync(spotifyLibrary, forKey: "cache_sp_lib")
        if platform == .SPOTIFY { loadHome(force: true) }
    }

    private func clearSpotifyRecentHistory() {
        if platform == .SPOTIFY { endSearch() }
        UserDefaults.standard.removeObject(forKey: TranscriptAlignment.storageKey)
        closePodcastPlayer()
        defaults.removeObject(forKey: Self.podcastBookmarkKey)
        showingSpotifyHistory = false
        spotifyPlayDates = [:]
        defaults.removeObject(forKey: "spotify_play_dates")
        recentlyPlayedSpotifyTracks = []
        defaults.removeObject(forKey: "spotify_recent_tracks")
        spotifyPodcasts.clearListeningHistory()
    }

    private func recordUnifiedTrackStart(_ track: TrackItem) {
        if let detail = collectionDetail {
            let kindLower = detail.kind.lowercased()
            let ctxType: ListeningContextType
            if kindLower.contains("playlist") { ctxType = .playlist }
            else if kindLower.contains("album") { ctxType = .album }
            else if kindLower.contains("artist") { ctxType = .artist }
            else if kindLower.contains("radio") { ctxType = .radio }
            else { ctxType = .single }
            listeningActivity.recordTrackStarted(
                track,
                contextType: ctxType,
                contextId: detail.id,
                contextTitle: detail.title,
                contextArtwork: detail.thumb
            )
            return
        }
        if likedSongsOpen {
            listeningActivity.recordTrackStarted(
                track,
                contextType: .liked,
                contextTitle: "Bài hát đã thích",
                contextArtwork: track.thumb
            )
            return
        }
        listeningActivity.recordTrackStarted(track)
    }

    func syncUnifiedListeningActivity(force: Bool = false) async {
        if !force, let last = listeningActivity.lastRemoteSync, Date().timeIntervalSince(last) < 120 {
            return
        }
        listeningActivity.setSyncing(true)
        defer { listeningActivity.setSyncing(false) }

        async let spEvents: [ListeningEvent] = spotifySignedIn ? spotify.fetchRecentlyPlayedEvents() : []
        async let ytEvents: [ListeningEvent] = ytmSignedIn ? ytm.fetchHistoryEvents() : []
        let (sp, yt) = await (spEvents, ytEvents)
        listeningActivity.mergeRemoteEvents(sp + yt)
    }

    func selectYtmMood(_ mood: String) {
        guard selectedYtmMood != mood else { return }
        selectedYtmMood = mood
        if let cached = ytmMoodCache[mood] {
            displayedYtmMood = mood
            ytmHome = cached.home
            if Date().timeIntervalSince(cached.at) < 600 {
                return
            }
        }
        loadHome(force: true, on: .YOUTUBE)
    }

    func selectSpotifyFilter(_ filter: String) {
        selectedSpotifyFilter = filter
        defaults.set(filter, forKey: "selected_spotify_filter")
    }

    @discardableResult
    func refreshAll() -> Task<Void, Never> {
        artworkRefreshGeneration &+= 1
        let homeRefresh = loadHome(force: true)
        let libraryRefresh = loadLibrary(force: true)
        let browseRefresh = platform == .SPOTIFY ? loadSpotifyBrowse(force: true) : loadYtmBrowse(force: true)
        return Task {
            await homeRefresh?.value
            await libraryRefresh?.value
            await browseRefresh?.value
        }
    }

    func clearSearchHistory() {
        Task { await SpotifyCatalogCache.shared.clear(.search) }
        defaults.removeObject(forKey: "recent_entries_yt")
        defaults.removeObject(forKey: "recent_entries_sp")
        defaults.removeObject(forKey: "recent_yt")
        defaults.removeObject(forKey: "recent_sp")
        recentSearchEntriesYt = []
        recentSearchEntriesSp = []
    }

    func removeRecentSearchEntry(_ entry: RecentSearchEntry) {
        let mode = platform
        let current = mode == .SPOTIFY ? recentSearchEntriesSp : recentSearchEntriesYt
        let updated = Self.removeSearchEntry(current, entry: entry)
        persistRecentEntries(mode: mode, entries: updated)
        if mode == .SPOTIFY {
            recentSearchEntriesSp = updated
        } else {
            recentSearchEntriesYt = updated
        }
    }

    private func persistRecentEntries(mode: PlatformMode, entries: [RecentSearchEntry]) {
        let key = mode == .SPOTIFY ? "recent_entries_sp" : "recent_entries_yt"
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }

    func clearAppCache() {
        spotifyPodcasts.clearTranscripts()
        defaults.removeObject(forKey: "cache_ytm_home_vi")
        defaults.removeObject(forKey: "cache_sp_home")
        defaults.removeObject(forKey: "cache_sp_genres")
        defaults.removeObject(forKey: "cache_ytm_genres")
        defaults.removeObject(forKey: "cache_ytm_genres_vi")
        defaults.removeObject(forKey: "cache_ytm_lib")
        defaults.removeObject(forKey: "cache_sp_lib")
        defaults.removeObject(forKey: "cache_ytm_artists")
        defaults.removeObject(forKey: "cache_sp_artists")
        spotifyBrowseUpdatedAt = nil
        spotifyBrowsePageCache.removeAll()
        ytmBrowseUpdatedAt = nil
        ytmBrowsePageCache.removeAll()
        ytmArtHydrating.removeAll()
        Task {
            await SpotifyCatalogCache.shared.clear()
            await ArtworkLoader.shared.clearCache()
            refreshAll()
        }
    }

    func refreshDownloads() {
        downloadedTracks = downloadManager.listDownloaded()
        downloadedPodcasts = downloadManager.listDownloadedPodcasts()
    }

    func isPodcastDownloaded(_ episodeId: String) -> Bool {
        downloadedPodcasts.contains { $0.id == episodeId }
    }

    func localPodcastFile(for episodeId: String) -> URL? {
        downloadManager.localPodcastFile(episodeId: episodeId)
    }

    private func loadHomeIfNeeded() {
        let needsRefresh = platform == .SPOTIFY
            ? (spotifyHome.shelves.isEmpty && spotifyHome.recommendedTracks.isEmpty)
            : (ytmHomeUpdatedAt.map { Date().timeIntervalSince($0) >= 900 } ?? true)
        if needsRefresh { loadHome(force: false) }
    }

    func refreshHomePage() async {
        // End pull-to-refresh on the first usable page, or when the request finishes without one.
        let ready = AsyncStream<Void> { signal in
            loadHome(onVisible: { signal.finish() })
        }
        for await _ in ready {}
    }

    @discardableResult
    func loadHome(force: Bool = true, on provider: PlatformMode? = nil,
                  onVisible: (() -> Void)? = nil) -> Task<Void, Never>? {
        let mode = provider ?? platform
        let mood = selectedYtmMood
        if !force && homeRequests[mode] != nil { return nil }
        let request = UUID()
        homeTasks[mode]?.cancel()
        homeRequests[mode] = request
        let task = Task {
            defer {
                onVisible?()
                if homeRequests[mode] == request {
                    homeRequests[mode] = nil
                    homeTasks[mode] = nil
                }
            }
            if platform == mode { error = nil }
            do {
                if mode == .YOUTUBE {
                    let previous = displayedYtmMood == mood ? ytmHome.shelves : []
                    let res = try await ytm.home(mood: mood, previous: previous) { page in
                        guard self.homeRequests[mode] == request, !Task.isCancelled else { return }
                        self.displayedYtmMood = mood
                        self.ytmHome = page
                        onVisible?()
                    }
                    guard homeRequests[mode] == request, !Task.isCancelled else { return }
                    displayedYtmMood = mood
                    ytmHomeUpdatedAt = Date()
                    ytmMoodCache[mood] = (res, Date())
                    if mood == "Tất cả", let data = try? JSONEncoder().encode(res) {
                        defaults.set(data, forKey: "cache_ytm_home_vi")
                    }
                    ytmHome = res
                } else {
                    if spotifyHome.shelves.isEmpty, spotifyHome.recommendedTracks.isEmpty,
                       let cached = await spotify.cachedHome() {
                        guard homeRequests[mode] == request, !Task.isCancelled else { return }
                        spotifyHome = cached
                    }
                    let previous = spotifyHome
                    let res = try await spotify.home(refresh: onVisible != nil) { page in
                        guard onVisible != nil, self.homeRequests[mode] == request, !Task.isCancelled else { return }
                        var visible = page
                        visible.recentlyPlayed = previous.recentlyPlayed
                        self.spotifyHome = visible
                        onVisible?()
                    }
                    guard homeRequests[mode] == request, !Task.isCancelled else { return }
                    guard !res.shelves.isEmpty || !res.recommendedTracks.isEmpty ||
                          (previous.shelves.isEmpty && previous.recommendedTracks.isEmpty) else { return }
                    let recommendationsChanged = previous.shelves != res.shelves ||
                        previous.recommendedTracks != res.recommendedTracks
                    spotifyHome = res
                    if recommendationsChanged && spotifySignedIn {
                        Task(priority: .utility) { [spotifyPodcasts] in await spotifyPodcasts.checkRecommendations() }
                    }
                }
            } catch {
                guard homeRequests[mode] == request, !Task.isCancelled else { return }
                if mode == .YOUTUBE { selectedYtmMood = displayedYtmMood }
                if mode == .SPOTIFY, SpotifyRequestCooldown.deadline(for: error) != nil,
                   !spotifyHome.shelves.isEmpty || !spotifyHome.recommendedTracks.isEmpty { return }
                if platform == mode {
                    self.error = mode == .YOUTUBE ? "Không thể cập nhật đề xuất YouTube Music. Hãy thử lại." : error.localizedDescription
                }
            }
        }
        homeTasks[mode] = task
        return task
    }

    func refreshLibraryArtists(onlyIfStale: Bool = false) async {
        if onlyIfStale, let last = artistSyncTime[platform], Date().timeIntervalSince(last) < 600 { return }
        await startArtistSync(on: platform)?.value
    }

    private func artistCacheKey(for mode: PlatformMode) -> String {
        mode == .SPOTIFY ? "cache_sp_artists" : "cache_ytm_artists"
    }

    @discardableResult
    private func startArtistSync(on mode: PlatformMode) -> Task<Void, Never>? {
        guard mode == .SPOTIFY ? spotifySignedIn : ytmSignedIn else { return nil }
        if let task = artistSyncTasks[mode] { return task }
        let task = Task {
            do {
                let cards = try await (mode == .SPOTIFY ? spotify.followedArtists() : ytm.subscribedArtists())
                try Task.checkCancellation()
                artistSyncTime[mode] = Date()
                let updated = cards.map { SavedArtist(platform: mode, card: $0) }
                if providerArtists[mode] != updated {
                    providerArtists[mode] = updated
                    persistAsync(updated, forKey: artistCacheKey(for: mode))
                }
                artistSyncFailures.remove(mode)
            } catch {
                guard !Task.isCancelled else { return }
                // Silent fallback: keep showing cached artists if we already have them
                if (providerArtists[mode] ?? []).isEmpty {
                    artistSyncFailures.insert(mode)
                }
            }
            artistSyncTasks[mode] = nil
        }
        artistSyncTasks[mode] = task
        return task
    }

    private func resetArtistSync(on mode: PlatformMode) {
        artistSyncTime[mode] = nil
        libraryLoadTime[mode] = nil
        libraryAccountRevisions[mode] = UUID()
        if mode == .SPOTIFY { spotifyUserID = nil }
        artistSyncTasks.removeValue(forKey: mode)?.cancel()
        providerArtists[mode] = nil
        defaults.removeObject(forKey: artistCacheKey(for: mode))
        artistSyncFailures.remove(mode)
    }

    func isLibrarySignedIn(on mode: PlatformMode) -> Bool {
        mode == .SPOTIFY ? spotifySignedIn : ytmSignedIn
    }

    func addLibraryArtists(_ artists: [SavedArtist], on mode: PlatformMode) async throws {
        guard isLibrarySignedIn(on: mode) else {
            try library(on: mode).addArtists(artists)
            return
        }
        let revision = libraryAccountRevisions[mode]
        for artist in artists where artist.platform == mode {
            guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
            try await setLibraryArtist(artist, following: true)
        }
    }

    func setLibraryArtist(_ artist: SavedArtist, following: Bool) async throws {
        let mode = artist.platform
        let local = library(on: mode)
        guard isLibrarySignedIn(on: mode) else {
            if following { try local.addArtists([artist]) } else { try local.removeArtist(artist) }
            return
        }
        let key = LibraryEntryID.artist(artist.id)
        guard libraryWrites.insert(key).inserted else { throw CancellationError() }
        defer { libraryWrites.remove(key) }
        let revision = libraryAccountRevisions[mode]
        if mode == .SPOTIFY {
            try await spotify.setArtistFollowing(artist.card.id, following: following)
        } else {
            try await ytm.setArtistFollowing(artist.card.id, following: following)
        }
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        artistSyncTasks.removeValue(forKey: mode)?.cancel()
        var artists = (providerArtists[mode] ?? []).filter { $0.id != artist.id }
        if following { artists.insert(artist, at: 0) }
        providerArtists[mode] = artists
        persistAsync(artists, forKey: artistCacheKey(for: mode))
        if following { try local.revealProviderArtist(artist) } else { try local.removeArtist(artist) }
    }

    struct PlaylistRemoval {
        let card: CardItem
        let platform: PlatformMode
        let deletesOwnedPlaylist: Bool
        fileprivate let accountRevision: UUID?

        var confirmationMessage: String {
            if deletesOwnedPlaylist { return "Xóa vĩnh viễn “\(card.title)” khỏi tài khoản YouTube Music?" }
            let service = platform == .SPOTIFY ? "Spotify" : "YouTube Music"
            return "Bỏ “\(card.title)” khỏi thư viện \(service) của bạn?"
        }
    }

    func saveSpotifyPlaylist(_ card: CardItem) async throws {
        let revision = libraryAccountRevisions[.SPOTIFY]
        let key = LibraryEntryID.providerPlaylist(card, on: .SPOTIFY)
        guard libraryWrites.insert(key).inserted else { throw CancellationError() }
        defer { libraryWrites.remove(key) }
        try await spotify.setPlaylistSaved(card.id, saved: true)
        guard libraryAccountRevisions[.SPOTIFY] == revision else { throw CancellationError() }
        try spotifyPersonalLibrary.clearRemovedProviderPlaylist(key)
        rememberPlaylist(card, on: .SPOTIFY)
    }

    func preparePlaylistRemoval(_ card: CardItem, on mode: PlatformMode) async throws -> PlaylistRemoval {
        guard isLibrarySignedIn(on: mode) else { throw URLError(.userAuthenticationRequired) }
        let revision = libraryAccountRevisions[mode]
        let owned = mode == .YOUTUBE ? try await ytm.ownsLibraryPlaylist(card.id) : false
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        return PlaylistRemoval(card: card, platform: mode, deletesOwnedPlaylist: owned, accountRevision: revision)
    }

    func removeProviderPlaylist(_ removal: PlaylistRemoval) async throws {
        let mode = removal.platform
        guard isLibrarySignedIn(on: mode), libraryAccountRevisions[mode] == removal.accountRevision else {
            throw URLError(.userAuthenticationRequired)
        }
        let key = LibraryEntryID.providerPlaylist(removal.card, on: mode)
        guard libraryWrites.insert(key).inserted else { throw CancellationError() }
        defer { libraryWrites.remove(key) }
        if mode == .SPOTIFY {
            try await spotify.setPlaylistSaved(removal.card.id, saved: false)
        } else {
            try await ytm.removeLibraryPlaylist(removal.card.id, deleteOwned: removal.deletesOwnedPlaylist)
        }
        guard libraryAccountRevisions[mode] == removal.accountRevision else { throw CancellationError() }
        libraryRequests[mode] = nil
        if mode == .SPOTIFY {
            spotifyLibrary.playlists.removeAll { LibraryEntryID.providerPlaylist($0, on: mode) == key }
            persistAsync(spotifyLibrary, forKey: "cache_sp_lib")
        } else {
            ytmLibrary.playlists.removeAll { LibraryEntryID.providerPlaylist($0, on: mode) == key }
            persistAsync(ytmLibrary, forKey: "cache_ytm_lib")
        }
        try library(on: mode).clearRemovedProviderPlaylist(key)
    }

    private func loadLibraryIfNeeded() {
        let empty = platform == .SPOTIFY
            ? (spotifyLibrary.likedTracks.isEmpty && spotifyLibrary.playlists.isEmpty)
            : (ytmLibrary.liked.isEmpty && ytmLibrary.playlists.isEmpty)
        guard empty, isLibrarySignedIn(on: platform) else { return }
        if let last = libraryLoadTime[platform], Date().timeIntervalSince(last) < 60 { return }
        loadLibrary(force: false)
    }

    @discardableResult
    func loadLibrary(force: Bool = true, on provider: PlatformMode? = nil) -> Task<Void, Never>? {
        let mode = provider ?? platform
        if !force && libraryRequests[mode] != nil { return nil }
        let request = UUID()
        libraryRequests[mode] = request
        return Task {
            defer { if libraryRequests[mode] == request { libraryRequests[mode] = nil } }
            if mode == .YOUTUBE {
                let remoteLib = ytm.isSignedIn ? await ytm.library() : YtmLibraryResponse()
                guard libraryRequests[mode] == request, !Task.isCancelled else { return }
                let mergedLiked = Self.mergeLikedTracks(remote: remoteLib.liked, local: localLikedYt, unlikedIds: localUnlikedIds)
                // Guard against transient empty API responses wiping cached playlists
                let preservedPlaylists: [CardItem] = {
                    if ytm.isSignedIn && remoteLib.playlists.isEmpty && remoteLib.liked.isEmpty && !ytmLibrary.playlists.isEmpty {
                        return ytmLibrary.playlists
                    }
                    return remoteLib.playlists
                }()
                let merged = YtmLibraryResponse(liked: mergedLiked, playlists: preservedPlaylists)
                persistAsync(merged, forKey: "cache_ytm_lib")
                ytmLibrary = merged
            } else {
                let remoteLib = spotify.isSignedIn ? await spotify.library() : SpotifyLibraryResponse()
                guard libraryRequests[mode] == request, !Task.isCancelled else { return }
                let mergedLiked = Self.mergeLikedTracks(remote: remoteLib.likedTracks, local: localLikedSp, unlikedIds: localUnlikedIds)
                // Guard against transient Spotify rate-limit/empty responses wiping user's playlists
                let preservedPlaylists: [CardItem] = {
                    if spotify.isSignedIn && remoteLib.playlists.isEmpty && remoteLib.likedTracks.isEmpty && !spotifyLibrary.playlists.isEmpty {
                        return spotifyLibrary.playlists
                    }
                    return remoteLib.playlists
                }()
                let merged = SpotifyLibraryResponse(
                    likedTotal: max(remoteLib.likedTotal, mergedLiked.count),
                    likedTracks: mergedLiked,
                    playlists: preservedPlaylists
                )
                persistAsync(merged, forKey: "cache_sp_lib")
                spotifyLibrary = merged
            }
            libraryLoadTime[mode] = Date()
        }
    }

    // MARK: - Collections & Search

    var canToggleYouTubeVideo: Bool {
        guard let track = currentTrack, !track.isSpotify else { return false }
        if track.youtubeVideoOnly == true {
            return track.youtubeVideoID != nil || activeAudio?.resolvedVideoId != nil
        }
        return matchedYouTubeVideoId != nil
    }

    func toggleYouTubeVideoMode() {
        guard canToggleYouTubeVideo else { return }
        youtubeVideoMode.toggle()
        if youtubeVideoMode {
            if let url = youtubeVideoURL {
                attachYouTubeVideoItemIfNeeded(url: url)
                syncYouTubeVideoPlayback()
            } else {
                loadYouTubeVideoForCurrentTrack()
            }
        } else {
            // Keep AVPlayerItem buffered in memory while detaching AVPlayerLayer & pausing (0 GPU, 0ms resume on toggle back).
            ytmVideoPlayer.pause()
            youtubeVideoTask?.cancel()
            youtubeVideoTask = nil
            youtubeVideoLoading = false
        }
    }

    func attachYouTubeVideoItemIfNeeded(url: URL) {
        guard ytmLoadedVideoURL != url else { return }
        ytmLoadedVideoURL = url
        youtubeVideoReady = false
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": youtubeVideoHeaders
        ])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 3.0
        item.preferredPeakBitRate = Self.peakBitRate(forVideoHeight: ytmVideoQualityHeight)
        ytmVideoPlayer.replaceCurrentItem(with: item)
    }

    static func peakBitRate(forVideoHeight height: Int) -> Double {
        switch height {
        case 360: return 650_000
        case 480: return 1_200_000
        case 720: return 2_500_000
        case 1080: return 6_000_000
        default: return 0 // Tự động (adaptive HLS)
        }
    }

    func setYtmVideoQuality(height: Int) {
        ytmVideoQualityHeight = height
        ytmVideoPlayer.currentItem?.preferredPeakBitRate = Self.peakBitRate(forVideoHeight: height)
    }

    func syncYouTubeVideoPlayback() {
        guard youtubeVideoMode, ytmLoadedVideoURL != nil else {
            ytmVideoPlayer.pause()
            return
        }
        if isPlaying && nowPlayingOpen {
            let audioSec = Double(positionMs) / 1000.0
            let videoSec = ytmVideoPlayer.currentTime().seconds
            if videoSec.isFinite && abs(audioSec - videoSec) > 0.75 {
                ytmVideoPlayer.seek(to: CMTime(seconds: audioSec, preferredTimescale: 600),
                                    toleranceBefore: CMTime(seconds: 0.25, preferredTimescale: 600),
                                    toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600))
            }
            ytmVideoPlayer.play()
            let speed = Float(settings.playbackSpeed)
            if ytmVideoPlayer.timeControlStatus == .playing && abs(ytmVideoPlayer.rate - speed) > 0.01 {
                ytmVideoPlayer.rate = speed
            }
        } else {
            ytmVideoPlayer.pause()
        }
    }

    func markYouTubeVideoReady() {
        if !youtubeVideoReady {
            youtubeVideoReady = true
        }
    }

    func resetYouTubeVideoPlayer(clearCounterpart: Bool = true) {
        ytmVideoPlayer.pause()
        ytmVideoPlayer.replaceCurrentItem(with: nil)
        ytmLoadedVideoURL = nil
        youtubeVideoReady = false
        if clearCounterpart {
            matchedYouTubeVideoId = nil
            youtubeCounterpartTask?.cancel()
            youtubeCounterpartTask = nil
        }
        youtubeVideoURL = nil
        youtubeVideoFallbackURL = nil
        youtubeVideoHeaders = [:]
        youtubeVideoError = nil
        youtubeVideoTask?.cancel()
        youtubeVideoTask = nil
    }

    private func cachedCounterpart(for videoId: String) -> (hit: Bool, mvId: String?) {
        let key = videoId.hasPrefix("yt:") ? String(videoId.dropFirst(3)) : videoId
        guard let entry = ytmCounterpartCache[key] else { return (false, nil) }
        if Date().timeIntervalSince1970 - entry.cachedAt > Self.counterpartCacheTTL {
            ytmCounterpartCache.removeValue(forKey: key)
            return (false, nil)
        }
        return (true, entry.mvId)
    }

    private func storeCounterpartCache(videoId: String, mvId: String?) {
        let key = videoId.hasPrefix("yt:") ? String(videoId.dropFirst(3)) : videoId
        guard !key.isEmpty else { return }
        ytmCounterpartCache[key] = CounterpartCacheEntry(mvId: mvId, cachedAt: Date().timeIntervalSince1970)
        if ytmCounterpartCache.count > Self.counterpartCacheLimit {
            let sorted = ytmCounterpartCache.sorted { $0.value.cachedAt > $1.value.cachedAt }
            ytmCounterpartCache = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.counterpartCacheLimit).map { ($0.key, $0.value) })
        }
        persistAsync(ytmCounterpartCache, forKey: "cache_ytm_counterpart_v1")
    }

    private func probeYouTubeCounterpartForCurrentTrack() {
        youtubeCounterpartTask?.cancel()
        youtubeCounterpartTask = nil
        matchedYouTubeVideoId = nil
        guard let track = currentTrack, !track.isSpotify, track.youtubeVideoOnly != true,
              let vid = track.youtubeVideoID else { return }

        // 0ms fast path: already cached on disk / prefetched from queue.
        let cached = cachedCounterpart(for: vid)
        if cached.hit {
            matchedYouTubeVideoId = cached.mvId
            return
        }

        let targetId = track.id
        let trackTitle = track.title
        let trackArtist = track.artist
        let expectedDurSec = durationMs > 0 ? Int(durationMs / 1000) : track.effectiveDurationSec
        // Match the ~0.35s sheet presentation window so the button never pops in late and shifts a settled layout.
        counterpartRevealDeadline = Date().addingTimeInterval(0.38)
        youtubeCounterpartTask = Task(priority: .userInitiated) {
            let mvId = await ytm.findCounterpartMusicVideo(
                videoId: vid,
                title: trackTitle,
                artist: trackArtist,
                durationSec: expectedDurSec > 0 ? expectedDurSec : nil,
                maxDurationDiffSec: 3
            )
            guard !Task.isCancelled else { return }
            storeCounterpartCache(videoId: vid, mvId: mvId)
            guard currentTrack?.id == targetId else { return }
            if !nowPlayingOpen || Date() <= counterpartRevealDeadline || isResolving {
                matchedYouTubeVideoId = mvId
            }
        }
    }

    func loadYouTubeVideoForCurrentTrack() {
        guard let track = currentTrack else { return }
        let resolvedVid: String?
        if track.youtubeVideoOnly == true {
            resolvedVid = track.youtubeVideoID ?? activeAudio?.resolvedVideoId
        } else {
            resolvedVid = matchedYouTubeVideoId
        }
        guard let videoIdToResolve = resolvedVid, !videoIdToResolve.isEmpty else { return }
        youtubeVideoTask?.cancel()
        youtubeVideoLoading = true
        youtubeVideoError = nil
        let targetId = track.id
        youtubeVideoTask = Task {
            do {
                // Fast path: if audio is already playing from this video's HLS master manifest, reuse it directly (0 extra API calls!)
                if let active = activeAudio,
                   active.isHls,
                   active.resolvedVideoId == videoIdToResolve,
                   let hlsURL = URL(string: active.url) {
                    guard !Task.isCancelled, currentTrack?.id == targetId else { return }
                    youtubeVideoHeaders = active.httpHeaders
                    youtubeVideoFallbackURL = nil
                    youtubeVideoURL = hlsURL
                    youtubeVideoLoading = false
                    if youtubeVideoMode {
                        attachYouTubeVideoItemIfNeeded(url: hlsURL)
                        syncYouTubeVideoPlayback()
                    }
                    return
                }
                let res = try await ytm.resolveVideoStream(videoId: videoIdToResolve)
                guard !Task.isCancelled, currentTrack?.id == targetId else { return }
                youtubeVideoHeaders = res.headers
                youtubeVideoFallbackURL = res.fallbackURL
                youtubeVideoURL = res.url
                youtubeVideoLoading = false
                if youtubeVideoMode {
                    attachYouTubeVideoItemIfNeeded(url: res.url)
                    syncYouTubeVideoPlayback()
                }
            } catch {
                guard !Task.isCancelled, currentTrack?.id == targetId else { return }
                youtubeVideoLoading = false
                youtubeVideoError = "Video không khả dụng cho bài này"
            }
        }
    }

    func fallbackYouTubeVideoToSecondary() {
        if let fallback = youtubeVideoFallbackURL {
            youtubeVideoFallbackURL = nil
            youtubeVideoError = nil
            youtubeVideoURL = fallback
            if youtubeVideoMode {
                attachYouTubeVideoItemIfNeeded(url: fallback)
                syncYouTubeVideoPlayback()
            }
        } else {
            youtubeVideoLoading = false
            youtubeVideoError = "Không thể phát video cho bài này"
        }
    }

    func fetchYtmCharts(countryCode: String = "VN") async throws -> YtmChartsData {
        try await ytm.fetchChartsPage(countryCode: countryCode)
    }

    func fetchYtmNewReleases() async throws -> YtmNewReleasesData {
        try await ytm.fetchNewReleasesPage()
    }

    func openCard(_ card: CardItem) {
        if let tr = card.track {
            playTrack(tr)
            return
        }
        if card.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectTab(.SEARCH)
            submitSearch(card.title)
            return
        }
        let mode = platform
        collectionTask?.cancel()
        personalPlaylistID = nil
        podcastShow = nil
        podcastEpisode = nil
        loadingCollection = true
        error = nil
        collectionDetail = CollectionDetail(
            id: card.id,
            kind: card.kind,
            title: card.title,
            subtitle: card.subtitle,
            thumb: card.thumb,
            platform: mode
        )
        collectionTask = Task {
            do {
                let detail = mode == .YOUTUBE
                    ? try await ytm.collection(browseId: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb)
                    : try await spotify.collection(id: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb)
                if !Task.isCancelled && platform == mode && collectionDetail?.id == card.id {
                    collectionDetail = detail
                    loadingCollection = false
                }
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                if platform == mode && collectionDetail?.id == card.id {
                    loadingCollection = false
                    self.error = error.localizedDescription
                }
            }
        }
    }

    static func primaryArtistName(from rawArtist: String) -> String {
        let trimmed = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        for sep in [",", "&", " feat. ", " ft. ", " và ", " x "] {
            if let range = trimmed.range(of: sep, options: .caseInsensitive) {
                let head = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty { return head }
            }
        }
        return trimmed
    }

    func openTrackArtist(_ track: TrackItem) async {
        let primary = Self.primaryArtistName(from: track.artist)
        guard !primary.isEmpty else { return }
        let mode: PlatformMode = track.isSpotify ? .SPOTIFY : .YOUTUBE
        nowPlayingOpen = false
        if platform != mode { switchPlatform(to: mode) }

        if mode == .SPOTIFY, let direct = await spotify.resolvePrimaryArtist(forTrackId: track.spotifyTrackId) {
            openCard(direct)
            return
        }

        let page = try? await searchLibraryArtists(primary, on: mode)
        if let artist = page?.artists.first(where: {
            $0.title.compare(primary, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) ?? page?.artists.first {
            openCard(artist)
            return
        }

        selectTab(.SEARCH)
        submitSearch(primary)
    }

    func toggleFollowArtist(_ artistId: String, currentlyFollowed: Bool) async -> Bool {
        let target = !currentlyFollowed
        let ok = await spotify.setArtistFollowed(artistId, follow: target)
        if ok, var detail = collectionDetail, detail.kind == "artist", detail.id == artistId {
            detail.artistProfile?.isFollowed = target
            collectionDetail = detail
            statusMessage = target ? "Đã theo dõi \(detail.title)" : "Đã bỏ theo dõi \(detail.title)"
        }
        return ok
    }

    struct FastPreviewStream {
        let url: URL
        let headers: [String: String]
        let isShortPreview: Bool
        let durationSec: Int
    }

    /// Resolves a lightweight preview stream for the fullscreen Artist Preview Feed:
    /// 1. Spotify 30s MP3 chorus preview (~300 KB, ~150ms load, zero seek needed).
    /// 2. Lightweight YouTube Music AAC 128k stream (skips heavy 30-50 MB FLAC probing).
    func resolveFastPreview(for track: TrackItem) async -> FastPreviewStream? {
        if track.isSpotify, let mp3 = await spotify.trackPreviewURL(trackId: track.spotifyTrackId) {
            return FastPreviewStream(url: mp3, headers: [:], isShortPreview: true, durationSec: 30)
        }
        if let resolved = (try? await resolver.resolve(track: track, settings: settings, preferredSource: .YOUTUBE))?.selected,
           let url = URL(string: resolved.url) {
            return FastPreviewStream(
                url: url,
                headers: resolved.httpHeaders,
                isShortPreview: false,
                durationSec: max(track.effectiveDurationSec, Int(resolved.durationMs / 1000))
            )
        }
        if let fallback = (try? await resolver.resolve(track: track, settings: settings))?.selected,
           let url = URL(string: fallback.url) {
            return FastPreviewStream(
                url: url,
                headers: fallback.httpHeaders,
                isShortPreview: false,
                durationSec: max(track.effectiveDurationSec, Int(fallback.durationMs / 1000))
            )
        }
        return nil
    }

    func pauseMainPlaybackForPreview() -> Bool {
        guard isPlaying else { return false }
        togglePlayPause()
        return true
    }

    func openPersonalPlaylist(_ id: UUID) {
        closeCollection()
        personalPlaylistID = id
    }

    func openLikedSongs() {
        closeCollection()
        likedSongsOpen = true
    }

    func openPodcastShow(_ show: SpotifyPodcastShow) {
        closeCollection()
        podcastShow = show
    }

    func playEpisodeFromDetails(_ episode: SpotifyPodcastEpisode) {
        if let selection = episodeMixedSelection, episode.id == podcastEpisode?.id {
            playMixedPlaylist(selection.rows, startingAt: selection.id)
        } else {
            playPodcast(episode, playlist: podcastEpisodePlaylist)
        }
    }

    func openPodcastEpisode(_ episode: SpotifyPodcastEpisode, playlist: [SpotifyPodcastEpisode]? = nil,
                            mixedSelection: (rows: [PlaylistDraftItem], id: Int)? = nil) {
        episodeMixedSelection = mixedSelection
        podcastEpisodePlaylist = playlist
        podcastEpisode = episode
    }

    func connectPodcastRemote(_ remote: PodcastRemoteSession, episode: SpotifyPodcastEpisode) {
        playerEngine.connectPodcastRemote(remote, episode: episode)
    }

    func updatePodcastTime(_ episode: SpotifyPodcastEpisode, position: Double, duration: Double, rate: Float) {
        guard (podcastPlaybackEpisode?.id ?? podcastVideo?.id) == episode.id else { return }
        if podcastPlaying != (rate > 0) {
            podcastPlaying = rate > 0
            if podcastPlaying { spotifyPodcasts.stopPreview() }
        }
        playerEngine.updatePodcastTime(episode, position: position, duration: duration, rate: rate)
    }

    func pauseForPodcastPreview() {
        if isPlaying { togglePlayPause() }
        if podcastMinimized { playerEngine.pausePodcast() }
    }

    func savePodcastBookmark(_ episode: SpotifyPodcastEpisode) {
        guard podcastPlaybackEpisode?.id == episode.id,
              spotifyPodcasts.listeningHistory.first?.id == episode.id else { return }
        let bookmark = PodcastPlaybackBookmark(episodeID: episode.id, audioOnly: podcastAudioOnly)
        if let data = try? JSONEncoder().encode(bookmark) {
            defaults.set(data, forKey: Self.podcastBookmarkKey)
        }
    }

    func closePodcastPlayer() {
        guard hasPodcastPlayer else { return }
        mixedPlaylist = nil
        dismissPodcastPlayer()
    }

    private func dismissPodcastPlayer() {
        guard hasPodcastPlayer else { return }
        defaults.removeObject(forKey: Self.podcastBookmarkKey)
        podcastPlaying = false
        playerEngine.disconnectPodcastRemote()
        podcastPlaybackEpisode = nil
        podcastVideo = nil
        podcastMinimized = false
    }

    private func pauseMusicForPodcast() {
        let activeMixed = mixedPlaylist
        stopPlayback()
        mixedPlaylist = activeMixed
    }

    func playPodcast(_ episode: SpotifyPodcastEpisode) {
        playPodcast(episode, playlist: nil)
    }

    func playPodcast(_ episode: SpotifyPodcastEpisode, playlist: [SpotifyPodcastEpisode]?) {
        mixedPlaylist = nil
        startPodcast(episode, playlist: playlist)
    }

    func playDownloadedPodcast(_ episode: SpotifyPodcastEpisode) {
        mixedPlaylist = nil
        podcastMinimized = false
        spotifyPodcasts.beginPlaybackQueue(episode, playlist: nil)
        replacePodcastEpisode(episode, audioOnly: true)
    }

    private func startPodcast(_ episode: SpotifyPodcastEpisode, playlist: [SpotifyPodcastEpisode]?) {
        podcastMinimized = false
        spotifyPodcasts.beginPlaybackQueue(episode, playlist: playlist)
        replacePodcastEpisode(episode, audioOnly: spotifyPodcasts.playbackQueue.startsInAudioMode)
    }

    func playQueuedPodcast(_ id: String, from currentID: String, audioOnly: Bool) {
        guard mixedPlaylist == nil, (podcastPlaybackEpisode?.id ?? podcastVideo?.id) == currentID,
              let next = spotifyPodcasts.takePlaybackEpisode(id) else { return }
        replacePodcastEpisode(next, audioOnly: audioOnly)
    }

    // Queue navigation must keep the existing history, ordering and pagination.
    func replacePodcastEpisode(_ episode: SpotifyPodcastEpisode, audioOnly: Bool) {
        listeningActivity.recordPodcastPlayed(episode)
        if hasPodcastPlayer {
            playerEngine.pausePodcast()
            playerEngine.disconnectPodcastRemote()
        }
        podcastPlaying = false
        pendingPodcastResume = nil
        spotifyPodcasts.stopPreview()
        pauseMusicForPodcast()
        podcastVideo = nil
        podcastAudioOnly = audioOnly
        podcastPlaybackEpisode = episode
    }

    func openPodcastVideoPreview(_ episode: SpotifyPodcastEpisode) {
        guard episode.videoPreview, episode.previewURL != nil else { return }
        mixedPlaylist = nil
        podcastMinimized = false
        podcastPlaybackEpisode = nil
        let time = spotifyPodcasts.previewID == episode.id
            ? spotifyPodcasts.previewPlayer?.currentTime().seconds ?? 0 : 0
        spotifyPodcasts.stopPreview()
        pauseMusicForPodcast()
        spotifyPodcasts.beginPlaybackQueue(episode)
        podcastVideo = PodcastVideoSelection(episode: episode, startAt: time)
    }

    func openPodcastShorts(_ episodes: [SpotifyPodcastEpisode], startingAt id: String) {
        let videos = episodes.filter(\.hasVideo)
        guard let index = videos.firstIndex(where: { $0.id == id }) else { return }
        spotifyPodcasts.stopPreview()
        if isPlaying { togglePlayPause() }
        PodcastShortsSelection.present {
            podcastShorts = PodcastShortsSelection(episodes: videos, startingIndex: index)
        }
    }

    func closePodcastEpisode() {
        podcastEpisode = nil
    }

    func closeCollection() {
        collectionTask?.cancel()
        collectionDetail = nil
        personalPlaylistID = nil
        likedSongsOpen = false
        podcastShow = nil
        podcastEpisode = nil
        loadingCollection = false
    }

    func beginSearch() {
        searchActive = true
    }

    func endSearch() {
        searchActive = false
        onSearchQueryChanged("")
    }

    private func matchesWordPrefix(_ candidate: String, query: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if candidate.range(of: query, options: options.union(.anchored)) != nil {
            return true
        }
        return candidate
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .contains { !$0.isEmpty && $0.range(of: query, options: options.union(.anchored)) != nil }
    }

    private func matchingSpotifyHistoryTerms(for trimmed: String) -> [SuggestTerm] {
        guard !trimmed.isEmpty else { return [] }
        var seen = Set<String>()
        let terms = recentSearchEntriesSp.compactMap { entry -> SuggestTerm? in
            let text = (entry.track?.title ?? entry.query).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                  matchesWordPrefix(text, query: trimmed),
                  seen.insert(text.lowercased()).inserted else { return nil }
            return SuggestTerm(text: text, forget: "history")
        }
        return Array(terms.prefix(3))
    }

    private func mergedSpotifySuggestions(_ remote: SuggestResponse, query trimmed: String) -> SuggestResponse {
        let localTerms = matchingSpotifyHistoryTerms(for: trimmed)
        var seen = Set<String>()
        var combined: [SuggestTerm] = []
        for term in localTerms {
            if seen.insert(term.text.lowercased()).inserted {
                combined.append(term)
            }
        }
        for term in remote.suggestions {
            if seen.insert(term.text.lowercased()).inserted {
                combined.append(term)
            }
        }
        var out = remote
        out.suggestions = Array(combined.prefix(6))
        out.catalog = nil
        return out
    }

    func fillSearchQuery(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchSubmitted = false
        onSearchQueryChanged(trimmed)
    }

    func resumeSuggestionsIfNeeded() {
        guard searchSubmitted else { return }
        searchSubmitted = false
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSearchQueryChanged(trimmed)
    }

    func onSearchQueryChanged(_ q: String) {
        guard !searchSubmitted || q != searchQuery else { return }
        suggestTask?.cancel()
        searchTask?.cancel()
        searchSubmitted = false
        searchQuery = q
        loadingSearch = false
        searchResults = nil
        ytmSearchPage = nil
        ytmSearchChips = []
        selectedYtmSearchParams = nil
        loadingYtmMore = false
        searchError = nil
        usingLocalSearch = false

        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = platform
        if trimmed.isEmpty {
            suggest = SuggestResponse()
            loadingSuggestions = false
            return
        }

        // Do not render a partial history-only list before the remote response arrives:
        // keep previous results steady while typing, and render history + remote suggestions
        // + songs/artists/podcasts together in a single atomic update.
        let isFirstFetch = !suggest.hasAnyContent
        loadingSuggestions = true

        suggestTask = Task {
            defer {
                if !Task.isCancelled && platform == mode && searchQuery == q {
                    loadingSuggestions = false
                }
            }
            if mode == .SPOTIFY, let cached = await spotify.cachedSuggestions(trimmed) {
                guard !Task.isCancelled, !searchSubmitted, platform == mode, searchQuery == q else { return }
                suggest = mergedSpotifySuggestions(cached, query: trimmed)
                return
            }
            if !isFirstFetch {
                try? await Task.sleep(for: .milliseconds(60))
            }
            guard !Task.isCancelled, !searchSubmitted else { return }
            do {
                let res = mode == .YOUTUBE
                    ? try await ytm.suggestions(trimmed)
                    : try await spotify.suggestions(trimmed)
                if !Task.isCancelled && platform == mode && searchQuery == q && !searchSubmitted {
                    suggest = mode == .SPOTIFY ? mergedSpotifySuggestions(res, query: trimmed) : res
                }
            } catch {
                if error is CancellationError || Task.isCancelled || searchSubmitted { return }
                if mode == .SPOTIFY {
                    if SpotifyRequestCooldown.deadline(for: error) != nil {
                        usingLocalSearch = true
                        let local = localSpotifyResults(trimmed)
                        let localHits = local.spotifyTop ?? local.tracks.prefix(6).map(SpotifySearchHit.song)
                        suggest = mergedSpotifySuggestions(SuggestResponse(spotifyHits: localHits), query: trimmed)
                        return
                    }
                    let localTerms = matchingSpotifyHistoryTerms(for: trimmed)
                    if !localTerms.isEmpty && !suggest.hasAnyContent {
                        suggest = SuggestResponse(suggestions: localTerms)
                        return
                    }
                }
                if platform == mode && searchQuery == q && !suggest.hasAnyContent {
                    self.searchError = error.localizedDescription
                }
            }
        }
    }

    func retrySearch() {
        if searchSubmitted || searchResults != nil || ytmSearchPage != nil {
            submitSearch(searchQuery)
        } else {
            onSearchQueryChanged(searchQuery)
        }
    }

    func submitSearch(_ query: String? = nil) {
        let q = (query ?? searchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if platform == .SPOTIFY && searchSubmitted && searchQuery == q && loadingSearch { return }
        let mode = platform
        if mode != .SPOTIFY || q != searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) {
            suggestTask?.cancel()
        }
        searchTask?.cancel()
        beginSearch()
        searchSubmitted = true
        searchQuery = q
        loadingSuggestions = false
        loadingSearch = true
        if mode == .SPOTIFY {
            if searchResults?.query != q { searchResults = suggest.catalog?.query == q ? suggest.catalog : nil }
        } else {
            searchResults = nil
            selectedYtmSearchParams = nil
            loadingYtmMore = false
            let cacheKey = "\(q.lowercased())|all"
            if let cached = ytmSearchCache[cacheKey] {
                ytmSearchPage = cached
                ytmSearchChips = cached.chips
            } else {
                ytmSearchPage = nil
                ytmSearchChips = []
            }
        }
        suggest = SuggestResponse()
        searchError = nil
        usingLocalSearch = false

        searchTask = Task {
            do {
                if mode == .YOUTUBE {
                    let page = try await ytm.searchYtmNative(q)
                    guard !Task.isCancelled else { return }
                    if platform == mode && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q && searchSubmitted {
                        let updated = Self.recordSearchQuery(recentSearchEntriesYt, query: q)
                        persistRecentEntries(mode: mode, entries: updated)
                        recentSearchEntriesYt = updated
                        ytmSearchPage = page
                        ytmSearchChips = page.chips
                        selectedYtmSearchParams = nil
                        ytmSearchCache["\(q.lowercased())|all"] = page
                        if ytmSearchCache.count > 24 { ytmSearchCache.removeAll() }
                        usingLocalSearch = false
                        loadingSearch = false
                    }
                    return
                }
                let res = try await SpotifyRequestCooldown.$intent.withValue(.search) {
                    try await submittedSpotifySearch(q)
                }
                guard !Task.isCancelled else { return }
                if platform == mode && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q && searchSubmitted {
                    let updated = Self.recordSearchQuery(recentSearchEntriesSp, query: q)
                    persistRecentEntries(mode: mode, entries: updated)
                    recentSearchEntriesSp = updated
                    searchResults = res
                    usingLocalSearch = false
                    loadingSearch = false
                }
            } catch {
                if Task.isCancelled { return }
                if platform == mode && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q && searchSubmitted {
                    loadingSearch = false
                    if error is CancellationError { return }
                    if SpotifyRequestCooldown.deadline(for: error) != nil {
                        showLocalResults(q)
                    } else if usingLocalSearch {
                        return
                    } else {
                        self.searchError = error.localizedDescription
                    }
                }
            }
        }
    }

    func selectYtmSearchChip(_ chip: YtmSearchChip) {
        guard platform == .YOUTUBE, searchSubmitted else { return }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        let targetParams: String? = (selectedYtmSearchParams == chip.params) ? nil : chip.params
        selectedYtmSearchParams = targetParams
        ytmSearchChips = ytmSearchChips.map {
            YtmSearchChip(label: $0.label, params: $0.params, isSelected: targetParams != nil && $0.params == targetParams)
        }

        let cacheKey = "\(q.lowercased())|\(targetParams ?? "all")"
        if let cached = ytmSearchCache[cacheKey] {
            searchTask?.cancel()
            loadingSearch = false
            loadingYtmMore = false
            searchError = nil
            ytmSearchPage = cached
            return
        }

        searchTask?.cancel()
        loadingSearch = true
        loadingYtmMore = false
        searchError = nil

        searchTask = Task {
            do {
                let page = try await ytm.searchYtmNative(q, params: targetParams)
                guard !Task.isCancelled else { return }
                if platform == .YOUTUBE && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q && searchSubmitted {
                    ytmSearchPage = page
                    if targetParams == nil && !page.chips.isEmpty {
                        ytmSearchChips = page.chips
                    }
                    ytmSearchCache[cacheKey] = page
                    loadingSearch = false
                }
            } catch {
                if Task.isCancelled { return }
                if platform == .YOUTUBE && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == q && searchSubmitted {
                    loadingSearch = false
                    if !(error is CancellationError) {
                        searchError = error.localizedDescription
                    }
                }
            }
        }
    }

    func loadMoreYtmSearchResults() {
        guard platform == .YOUTUBE, searchSubmitted, !loadingSearch, !loadingYtmMore,
              let page = ytmSearchPage, let cont = page.continuation, !cont.isEmpty else { return }
        let q = page.query
        let params = selectedYtmSearchParams
        loadingYtmMore = true
        Task {
            defer { loadingYtmMore = false }
            do {
                let more = try await ytm.searchYtmNative(q, params: params, continuation: cont)
                guard !Task.isCancelled, platform == .YOUTUBE, searchSubmitted,
                      ytmSearchPage?.query == q, selectedYtmSearchParams == params else { return }
                var seen = Set(page.rows.map(\.id))
                if let topId = page.topCard?.row.id { seen.insert(topId) }
                let appended = more.rows.filter { seen.insert($0.id).inserted }
                let merged = YtmSearchPage(
                    query: page.query,
                    selectedParams: page.selectedParams,
                    chips: page.chips,
                    topCard: page.topCard,
                    rows: page.rows + appended,
                    continuation: more.continuation
                )
                ytmSearchPage = merged
                ytmSearchCache["\(q.lowercased())|\(params ?? "all")"] = merged
            } catch {
                // Keep existing rows silently on pagination error
            }
        }
    }

    func openYtmSearchRow(_ row: YtmSearchRow, from rows: [YtmSearchRow] = []) {
        if let tr = row.track {
            let playable = rows.compactMap(\.track)
            if let idx = playable.firstIndex(where: { $0.id == tr.id }) {
                playFromSearch(playable, startIndex: idx)
            } else {
                playFromSearch([tr], startIndex: 0)
            }
            return
        }
        if let card = row.card {
            openSearchHit(card)
        }
    }

    func localSpotifyResults(_ query: String) -> SearchResponse {
        let shelves = spotifyHome.shelves
        let cards = spotifyLibrary.playlists + (providerArtists[.SPOTIFY] ?? []).map(\.card) + shelves.flatMap(\.cards)
        let tracks = [recentSearchEntriesSp.compactMap(\.track), recentlyPlayedSpotifyTracks,
                      spotifyHome.recentlyPlayed, spotifyLibrary.likedTracks, spotifyHome.recommendedTracks,
                      cards.compactMap(\.track)] + shelves.map(\.tracks)
        let shows = (spotifyPodcasts.followed ?? []) + (spotifyPodcasts.feed?.shows ?? [])
        let episodes = spotifyPodcasts.listeningHistory.map(\.episode) + spotifyPodcasts.latest +
            (spotifyPodcasts.feed?.episodes ?? [])
        return SearchResponse.localSpotify(query: query, tracks: tracks, cards: cards, shows: shows, episodes: episodes)
    }

    private func showLocalResults(_ query: String) {
        usingLocalSearch = true
        if searchResults?.query != query { searchResults = localSpotifyResults(query) }
    }

    private func submittedSpotifySearch(_ query: String) async throws -> SearchResponse {
        do { return try await spotify.search(query) }
        catch {
            try Task.checkCancellation()
            guard SpotifyRequestCooldown.canRetry(error),
                  let deadline = SpotifyRequestCooldown.deadline(for: error),
                  deadline.timeIntervalSinceNow <= 60 else { throw error }
            showLocalResults(query)
            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            try Task.checkCancellation()
            return try await spotify.search(query)
        }
    }

    func playFromSearch(_ tracks: [TrackItem], startIndex: Int = 0) {
        guard !tracks.isEmpty else { return }
        let idx = min(max(startIndex, 0), tracks.count - 1)
        let picked = tracks[idx]
        let mode = platform
        let current = mode == .SPOTIFY ? recentSearchEntriesSp : recentSearchEntriesYt
        let updated = Self.recordSearchTrack(current, track: picked)
        persistRecentEntries(mode: mode, entries: updated)
        if mode == .SPOTIFY { recentSearchEntriesSp = updated } else { recentSearchEntriesYt = updated }
        nowPlayingOpen = true
        playQueue(tracks, startIndex: idx)
        if tracks.count == 1 && settings.autoplay { remixQueue() }
    }

    func openSearchHit(_ card: CardItem) {
        if let tr = card.track {
            playFromSearch([tr], startIndex: 0)
            return
        }
        openCard(card)
    }

    // MARK: - Playback, Source Switching & Track Controls

    func playMixedPlaylist(_ rows: [PlaylistDraftItem], startingAt id: Int? = nil) {
        guard let session = MixedPlaylistQueue(rows, startingAt: id, shuffle: shuffleEnabled) else { return }
        mixedPlaylist = session
        playMixedItem(at: session.index, expanded: session.current.episode != nil)
    }

    func playMixedItem(at index: Int, expanded: Bool? = nil) {
        guard var session = mixedPlaylist, session.select(index) else { return }
        let open = expanded ?? (hasPodcastPlayer ? !podcastMinimized : nowPlayingOpen)
        cancelQueueMix()
        cancelMixState()
        mixedPlaylist = session
        queueVersion &+= 1
        if let track = session.current.track {
            dismissPodcastPlayer()
            queue = [track]
            queueIndex = 0
            nowPlayingOpen = open
            playCurrent()
        } else if let episode = session.current.episode {
            nowPlayingOpen = false
            startPodcast(episode, playlist: [episode])
            podcastMinimized = !open
        }
    }

    func playQueue(_ tracks: [TrackItem], startIndex: Int = 0) {
        guard !tracks.isEmpty else { return }
        mixedPlaylist = nil
        cancelQueueMix()
        cancelMixState()
        queue = tracks
        queueIndex = min(max(startIndex, 0), tracks.count - 1)
        queueVersion &+= 1
        playCurrent()
    }

    func appendToQueue(_ track: TrackItem) {
        if mixedPlaylist != nil {
            mixedPlaylist?.append(track)
            queueVersion &+= 1
            return
        }
        guard currentTrack != nil else { return }
        cancelQueueMix()
        cancelMixState()
        let insertIdx = min(max(queueIndex + 1, 0), queue.count)
        queue.insert(track, at: insertIdx)
        queueVersion &+= 1
        savePlaybackSession()
    }

    func isLiked(_ track: TrackItem) -> Bool {
        let tracks = track.isSpotify ? spotifyLibrary.likedTracks : ytmLibrary.liked
        return tracks.contains { $0.libraryKey == track.libraryKey }
    }

    func toggleLocalLike(_ track: TrackItem) {
        guard !track.id.isEmpty else { return }
        let current = track.isSpotify ? spotifyLibrary.likedTracks : ytmLibrary.liked
        let matching = current.filter { $0.libraryKey == track.libraryKey }
        var updated = current.filter { $0.libraryKey != track.libraryKey }
        var local = (track.isSpotify ? localLikedSp : localLikedYt).filter { $0.libraryKey != track.libraryKey }
        if matching.isEmpty {
            localUnlikedIds.remove(track.id)
            local.insert(track, at: 0)
            updated.insert(track, at: 0)
            listeningActivity.recordLibraryAction(.liked, track: track)
        } else {
            localUnlikedIds.formUnion(matching.map(\.id))
            localUnlikedIds.insert(track.id)
        }
        defaults.set(localUnlikedIds.sorted().joined(separator: "\n"), forKey: "local_unliked_ids")

        if track.isSpotify {
            localLikedSp = local
            spotifyLibrary.likedTracks = updated
            spotifyLibrary.likedTotal = max(updated.count, spotifyLibrary.likedTotal + (matching.isEmpty ? 1 : -1))
            defaults.set(try? JSONEncoder().encode(local), forKey: "local_liked_sp")
            persistAsync(spotifyLibrary, forKey: "cache_sp_lib")
        } else {
            localLikedYt = local
            ytmLibrary.liked = updated
            defaults.set(try? JSONEncoder().encode(local), forKey: "local_liked_yt")
            persistAsync(ytmLibrary, forKey: "cache_ytm_lib")
        }
    }

    func moveQueueTrack(from source: Int, to destination: Int, revision: UInt64) {
        guard revision == queueVersion, source != destination,
              queue.indices.contains(source), queue.indices.contains(destination) else { return }
        cancelQueueMix()
        cancelMixState()
        var reordered = queue
        let track = reordered.remove(at: source)
        reordered.insert(track, at: destination)
        queueIndex = Self.playingIndexAfterMove(queueIndex, from: source, to: destination)
        queue = reordered
        queueVersion &+= 1
        savePlaybackSession()
    }

    nonisolated static func playingIndexAfterMove(_ index: Int, from source: Int, to destination: Int) -> Int {
        if index == source { return destination }
        if source < index && index <= destination { return index - 1 }
        if destination <= index && index < source { return index + 1 }
        return index
    }

    func playTrack(_ track: TrackItem) {
        playQueue([track], startIndex: 0)
        if settings.autoplay { remixQueue() }
    }

    func remixQueue(_ mode: QueueMix? = nil, playWhenReady: Bool = false) {
        guard let seed = currentTrack else { return }
        if let mode { queueMix = mode }
        cancelQueueMix()
        let request = queueMixRequest
        let revision = queueVersion
        let mode = queueMix
        let played = Array(queue.prefix(queueIndex + 1))
        loadingQueueMix = true
        queueMixTask = Task {
            defer {
                if queueMixRequest == request { loadingQueueMix = false }
            }
            var candidates: [TrackItem] = []
            if mode == .similar || mode == .ai {
                candidates = (try? await SpotifyRequestCooldown.$intent.withValue(.playback) {
                    try await (seed.isSpotify ? spotify.radio(for: seed) : ytm.radio(for: seed))
                }) ?? []
            }
            guard !Task.isCancelled, queueVersion == revision else { return }
            if candidates.isEmpty || mode == .ai {
                let query = mode.query(for: seed)
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    queueMixMessage = "Bài này thiếu thông tin để tạo hàng chờ theo chế độ đã chọn."
                    return
                }
                let results = try? await (seed.isSpotify ? spotify.search(query) : ytm.search(query))
                let cards: [CardItem]
                switch mode {
                case .album: cards = results?.albums ?? []
                case .artist: cards = results?.artists ?? []
                default: cards = []
                }
                if let card = cards.first(where: { $0.title.caseInsensitiveCompare(mode == .album ? (seed.album ?? "") : seed.artist) == .orderedSame }) {
                    let detail = try? await (seed.isSpotify
                        ? spotify.collection(id: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb)
                        : ytm.collection(browseId: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb))
                    candidates += detail?.tracks ?? []
                }
                candidates += results?.tracks ?? []
            }
            guard !Task.isCancelled, queueVersion == revision, currentTrack?.id == seed.id else { return }
            let upcoming = mode.candidates(candidates, seed: seed, excluding: played)
            guard !upcoming.isEmpty else {
                queueMixMessage = "Không tìm thấy bài phù hợp để phối hàng chờ."
                return
            }
            cancelMixState()
            queue = played + upcoming
            queueVersion &+= 1
            if playWhenReady && settings.autoplay { nextTrack() }
        }
    }

    private func cancelQueueMix() {
        queueMixTask?.cancel()
        queueMixRequest = UUID()
        loadingQueueMix = false
        queueMixMessage = nil
    }

    func switchActiveSource(_ sourceId: AudioSourceId) {
        guard currentTrack != nil else { return }
        let resumeMs = positionMs > 1500 ? positionMs : 0
        playCurrent(sourceOverride: sourceId, seekToMsOnReady: resumeMs)
    }

    func probeCurrentTrackSources(force: Bool = false) {
        guard let track = currentTrack else { return }
        if !force && (probingSources || availableSources.count >= 3) { return }
        probeTask?.cancel()
        probeTask = Task {
            probingSources = true
            let probed = await resolver.probeAllSources(track: track, settings: settings)
            guard !Task.isCancelled else { return }
            if currentTrack?.id == track.id {
                var merged: [ResolvedAudio] = []
                var seen = Set<AudioSourceId>()
                for item in ([activeAudio].compactMap { $0 } + probed.candidates) {
                    if seen.insert(item.sourceId).inserted { merged.append(item) }
                }
                availableSources = merged
                if !probed.trace.isEmpty { resolveTrace = probed.trace }
            }
            probingSources = false
        }
    }

    private func recoverPlayback(after failedSource: AudioSourceId?, message: String) {
        guard let track = currentTrack else { return }
        resolver.invalidateCache(for: track.id)
        if failedSource == .YOUTUBE, activeAudio?.isHls != true {
            if let vid = activeAudio?.resolvedVideoId ?? track.youtubeVideoID {
                ytm.markPreferHls(videoId: vid)
            }
        }
        let resumeAt = max(positionMs, recoveryPositionMs ?? 0)
        let youtubeOnly = track.requiresExactYouTubeVideo || settings.qualityMode == .YTM_ONLY
        if let failedSource,
           let retry = playbackRecovery.next(after: failedSource, pinnedSource: activeSourceOverride,
                                             youtubeOnly: youtubeOnly) {
            recoveryPositionMs = resumeAt
            playCurrent(sourceOverride: activeSourceOverride, seekToMsOnReady: resumeAt, retry: retry)
            return
        }

        resolvingRecovery = false
        isResolving = false
        isBuffering = false
        isPlaying = false
        pendingResumeMs = resumeAt
        playerEngine.stopImmediately()
        activeAudio = nil
        playbackError = "Không thể tiếp tục phát: \(message)"
        savePlaybackSession()
    }

    private func playCurrent(sourceOverride: AudioSourceId = .AUTO, seekToMsOnReady: Int64 = 0,
                             retry: PlaybackRecovery.Attempt? = nil) {
        guard let track = currentTrack else { return }
        closePodcastPlayer()
        if retry == nil {
            playbackRecovery = PlaybackRecovery()
            recoveryPositionMs = nil
            let defaultVideo = (track.youtubeVideoOnly == true) && !track.isSpotify
            resetYouTubeVideoPlayer()
            youtubeVideoMode = defaultVideo
            if defaultVideo {
                loadYouTubeVideoForCurrentTrack()
            } else if !track.isSpotify {
                probeYouTubeCounterpartForCurrentTrack()
            }
        }
        resolvingRecovery = retry != nil
        playbackError = nil
        pendingResumeMs = nil
        activeSeek = nil
        activePlaySeq &+= 1
        let mySeq = activePlaySeq

        playTask?.cancel()
        prefetchNextTask?.cancel()
        probeTask?.cancel()
        translateTask?.cancel()
        cancelMixState()
        tailScanKey = nil
        tailBeat = nil

        // Keep iOS awake across the gap between stopping the previous AVPlayer and starting the new stream
        // so lock-screen Next/Prev, auto-advance, and locking the screen mid-load never stall.
        beginResolveBackgroundTask()
        playerEngine.stopImmediately()
        activeAudio = nil

        let fallbackDur = Int64(track.effectiveDurationSec) * 1000
        let keepLyrics = seekToMsOnReady > 0 && !lyrics.lines.isEmpty

        isPlaying = false
        isResolving = true
        isBuffering = true
        playbackClock.update(positionMs: seekToMsOnReady, durationMs: fallbackDur)
        qualityBadge = "Đang dò nguồn..."
        sourceLabel = sourceOverride != .AUTO ? sourceOverride.label : ""
        activeSourceOverride = sourceOverride
        probingSources = false
        if seekToMsOnReady == 0 && retry == nil {
            availableSources = []
            resolveTrace = []
            abLoopStartMs = nil
            abLoopEndMs = nil
            refreshArtworkPalette(track)
        }
        if !keepLyrics {
            lyrics = LyricsResponse()
            lyricsLoading = true
        }
        error = nil
        savePlaybackSession()

        playTask = Task {
            if !keepLyrics {
                Task {
                    let fetched = await lyricsEngine.fetch(track: track)
                    if !Task.isCancelled && self.activePlaySeq == mySeq && self.currentTrack?.id == track.id {
                        if fetched.source == "YouTube Captions",
                           let upgraded = await self.lyricsEngine.upgradeAsrLyricsFromAudio(track: track, fallbackAsrLines: fetched.lines),
                           !Task.isCancelled && self.activePlaySeq == mySeq && self.currentTrack?.id == track.id {
                            self.lyrics = upgraded
                            self.lyricsLoading = false
                            self.applyTranslationIfNeeded(trackId: track.id, base: upgraded, lang: self.settings.lyricsTranslateLang)
                        } else if !Task.isCancelled && self.activePlaySeq == mySeq && self.currentTrack?.id == track.id {
                            self.lyrics = fetched
                            self.lyricsLoading = false
                            self.applyTranslationIfNeeded(trackId: track.id, base: fetched, lang: self.settings.lyricsTranslateLang)
                            if fetched.isSynthesizedPlain, let plain = fetched.plain, !plain.isEmpty {
                                self.triggerBackgroundPlainAlignment(track: track, plain: plain, seq: mySeq)
                            } else if let remixText = self.remixReferenceTextIfNeeded(track: track, lyrics: fetched, audio: self.activeAudio) {
                                self.triggerBackgroundPlainAlignment(track: track, plain: remixText, seq: mySeq)
                            }
                        }
                    }
                }
            }

            do {
                let res: ResolveResult
                if let retry, !retry.excludedSources.isEmpty {
                    let alternatives = await resolver.probeAllSources(track: track, settings: settings,
                                                                     excluding: retry.excludedSources)
                    guard !alternatives.candidates.isEmpty else { throw URLError(.resourceUnavailable) }
                    res = alternatives
                } else {
                    res = try await resolver.resolve(track: track, settings: settings,
                                                     preferredSource: retry?.preferredSource ?? sourceOverride)
                }
                guard !Task.isCancelled && activePlaySeq == mySeq && currentTrack?.id == track.id else { return }
                let stream = res.selected
                let dur = stream.durationMs > 0 ? stream.durationMs : fallbackDur
                var merged: [ResolvedAudio] = []
                var seen = Set<AudioSourceId>()
                for cand in (res.candidates + availableSources) {
                    if seen.insert(cand.sourceId).inserted { merged.append(cand) }
                }
                isResolving = false
                resolvingRecovery = false
                let startMs = PlaybackDuration.resumePosition(seekToMsOnReady, durationMs: dur)
                if startMs != seekToMsOnReady { recoveryPositionMs = nil }
                playbackClock.update(positionMs: startMs, durationMs: dur)
                activeAudio = stream
                availableSources = merged
                if !res.trace.isEmpty { resolveTrace = res.trace }
                resolveMs = res.totalMs
                qualityBadge = stream.qualityBadge()
                sourceLabel = stream.sourceLabel
                if lyrics.isSynthesizedPlain, let plain = lyrics.plain, !plain.isEmpty {
                    triggerBackgroundPlainAlignment(track: track, plain: plain, seq: mySeq)
                } else if let remixText = remixReferenceTextIfNeeded(track: track, lyrics: lyrics, audio: stream) {
                    triggerBackgroundPlainAlignment(track: track, plain: remixText, seq: mySeq)
                }

                if let url = URL(string: stream.url) {
                    playerEngine.loadAndPlay(
                        url: url,
                        seekToMs: startMs,
                        speed: settings.playbackSpeed,
                        normalizeVolume: settings.normalizeVolume,
                        isHls: stream.isHls,
                        headers: stream.httpHeaders,
                        expectedDurationMs: dur,
                        track: track
                    )
                    // Keep the background assertion briefly until AVPlayer finishes initial buffering & audio starts.
                    let bgSeq = mySeq
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(4))
                        guard let self, self.activePlaySeq == bgSeq else { return }
                        self.endResolveBackgroundTask()
                    }
                    // Pre-resolve the next track's stream URL (metadata only, no audio bytes downloaded)
                    // 3s after playback starts so pressing Next or AutoMix starts almost instantly.
                    self.scheduleNextTrackUrlPrefetch(seq: mySeq)
                } else {
                    endResolveBackgroundTask()
                    recoverPlayback(after: stream.sourceId, message: "URL luồng âm thanh không hợp lệ.")
                }
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                if activePlaySeq == mySeq {
                    endResolveBackgroundTask()
                    qualityBadge = ""
                    recoverPlayback(after: retry?.preferredSource, message: error.localizedDescription)
                }
            }
        }
    }

    private func scheduleNextTrackUrlPrefetch(seq: UInt64) {
        prefetchNextTask?.cancel()
        prefetchNextTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.activePlaySeq == seq else { return }
            let nextIdx = self.queueIndex + 1
            if self.queue.indices.contains(nextIdx) {
                let nextTrack = self.queue[nextIdx]
                let currentSettings = self.settings
                await self.resolver.prefetch(track: nextTrack, settings: currentSettings)
            }
            // Prefetch synced MV counterpart metadata for the next 2 YouTube Music tracks in queue (0ms button on Next).
            for offset in 1...2 {
                guard !Task.isCancelled, self.activePlaySeq == seq else { return }
                let idx = self.queueIndex + offset
                guard self.queue.indices.contains(idx) else { break }
                let upcoming = self.queue[idx]
                guard !upcoming.isSpotify, upcoming.youtubeVideoOnly != true,
                      let vid = upcoming.youtubeVideoID else { continue }
                if self.cachedCounterpart(for: vid).hit { continue }
                let dur = upcoming.effectiveDurationSec
                let mvId = await self.ytm.findCounterpartMusicVideo(
                    videoId: vid,
                    title: upcoming.title,
                    artist: upcoming.artist,
                    durationSec: dur > 0 ? dur : nil,
                    maxDurationDiffSec: 3
                )
                guard !Task.isCancelled else { return }
                self.storeCounterpartCache(videoId: vid, mvId: mvId)
            }
        }
    }

    private var aligningTrackId: String? = nil

    /// Spotify tracks played via non-Spotify streams (NetEase/Qobuz/Tidal/YouTube) often have a different
    /// intro/timing than synced lyrics from Spotify/LRCLIB (especially Remix/speed-edits or when stream duration
    /// differs by >= 4s). Automatically use the exact lyric text as `referenceLyrics` to align against the actual
    /// audio once and cache `ref-aligned` in KV.
    private func remixReferenceTextIfNeeded(track: TrackItem, lyrics: LyricsResponse, audio: ResolvedAudio?) -> String? {
        guard track.isSpotify,
              let audio,
              lyrics.source != "Cloud Lyrics",
              !lyrics.lines.isEmpty else { return nil }
        let lowerTitle = track.title.lowercased()
        let isRemixOrEdit = ["remix", "vmix", "vinahouse", "sped up", "speed up", "slowed", "nightcore", "mix"]
            .contains { lowerTitle.contains($0) }
        let targetDurSec = track.effectiveDurationSec
        let streamDurSec = Int(audio.durationMs / 1000)
        let durMismatch = targetDurSec > 0 && streamDurSec > 0 && abs(streamDurSec - targetDurSec) >= 4
        guard isRemixOrEdit || durMismatch else { return nil }
        let text = lyrics.lines.filter { !$0.instrumental }.map(\.text).joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private func triggerBackgroundPlainAlignment(track: TrackItem, plain: String, seq: UInt64? = nil) {
        if aligningTrackId == track.id { return }
        aligningTrackId = track.id
        Task(priority: .utility) {
            defer {
                if self.aligningTrackId == track.id { self.aligningTrackId = nil }
            }
            // Wait up to 3s for LosslessResolver to populate `activeAudio` (with `resolvedVideoId`) for newly started tracks.
            if self.activeAudio == nil && self.currentTrack?.id == track.id {
                for _ in 0..<12 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if self.activeAudio != nil || self.currentTrack?.id != track.id { break }
                }
            }
            guard self.currentTrack?.id == track.id,
                  seq == nil || self.activePlaySeq == seq else { return }
            let audioSnap = self.activeAudio
            if let aligned = await self.lyricsEngine.alignPlainLyricsInBackground(
                track: track,
                plainLyrics: plain,
                activeAudio: audioSnap
            ), self.currentTrack?.id == track.id, seq == nil || self.activePlaySeq == seq {
                self.lyrics = aligned
                self.applyTranslationIfNeeded(trackId: track.id, base: aligned, lang: self.settings.lyricsTranslateLang)
            }
        }
    }

    private func applyTranslationIfNeeded(trackId: String?, base: LyricsResponse, lang: String) {
        translateTask?.cancel()
        guard let trackId, !base.lines.isEmpty, lang != "off" else {
            if lang == "off" && lyrics.lines.contains(where: { $0.translation != nil }) {
                translatingLyrics = false
                lyrics.lines = lyrics.lines.map { var c = $0; c.translation = nil; return c }
            }
            return
        }
        translateTask = Task {
            translatingLyrics = true
            let translated = await lyricsEngine.translateLines(base.lines, targetLang: lang)
            if !Task.isCancelled && currentTrack?.id == trackId {
                lyrics.lines = translated
            }
            translatingLyrics = false
        }
    }

    func loadBrowseIfNeeded() {
        if platform == .SPOTIFY {
            loadSpotifyBrowseIfNeeded()
        } else {
            loadYtmBrowseIfNeeded()
        }
    }

    func refreshBrowse() async {
        if platform == .SPOTIFY {
            await refreshSpotifyBrowse()
        } else {
            await loadYtmBrowse(force: true)?.value
        }
    }

    func cachedBrowsePage(uri: String) -> SpotifyBrowsePage? {
        uri.hasPrefix("ytm:genre:") ? ytmBrowsePageCache[uri] : spotifyBrowsePageCache[uri]
    }

    func fetchBrowsePage(uri: String, fallbackTitle: String) async throws -> SpotifyBrowsePage {
        if uri.hasPrefix("ytm:genre:") {
            let page = try await ytm.fetchMoodGenrePage(uri: uri, fallbackTitle: fallbackTitle)
            ytmBrowsePageCache[uri] = page
            if let art = page.shelves.flatMap(\.cards).first(where: { !($0.thumb ?? "").isEmpty })?.thumb {
                applyYtmGenreArtwork([uri: art])
            }
            return page
        }
        return try await fetchSpotifyBrowsePage(uri: uri, fallbackTitle: fallbackTitle)
    }

    func loadYtmBrowseIfNeeded() {
        let stale = ytmBrowseUpdatedAt.map { Date().timeIntervalSince($0) >= 900 } ?? true
        if ytmBrowseSections.isEmpty || stale {
            loadYtmBrowse(force: false)
        } else {
            let preview = ytmBrowseSections.flatMap { Array($0.categories.prefix(6)) }
            hydrateYtmBrowseArtwork(for: preview)
        }
    }

    @discardableResult
    func loadYtmBrowse(force: Bool = false) -> Task<Void, Never>? {
        if !force && ytmBrowseTask != nil { return ytmBrowseTask }
        if !force && !ytmBrowseSections.isEmpty,
           let updated = ytmBrowseUpdatedAt,
           Date().timeIntervalSince(updated) < 900 {
            return nil
        }
        ytmBrowseTask?.cancel()
        loadingYtmBrowse = true
        let existingArt: [String: String] = Dictionary(
            ytmBrowseSections.flatMap(\.categories)
                .filter { !$0.artworkURL.isEmpty }
                .map { ($0.uri, $0.artworkURL) },
            uniquingKeysWith: { first, _ in first }
        )
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.loadingYtmBrowse = false
                    self.ytmBrowseTask = nil
                }
            }
            if let fetched = try? await self.ytm.fetchMoodsAndGenres(),
               !Task.isCancelled, !fetched.isEmpty {
                let merged = fetched.map { sec in
                    SpotifyBrowseSection(
                        id: sec.id,
                        title: sec.title,
                        categories: sec.categories.map { cat in
                            let art = existingArt[cat.uri] ?? cat.artworkURL
                            return SpotifyBrowseCategory(uri: cat.uri, title: cat.title, colorHex: cat.colorHex, artworkURL: art)
                        }
                    )
                }
                self.ytmBrowseSections = merged
                self.ytmBrowseUpdatedAt = Date()
                self.persistAsync(merged, forKey: "cache_ytm_genres_vi")
                let preview = merged.flatMap { Array($0.categories.prefix(6)) }
                self.hydrateYtmBrowseArtwork(for: preview)
            }
        }
        ytmBrowseTask = task
        return task
    }

    /// Lazily fetches each YouTube Music category's own first playlist thumbnail so every card
    /// displays authentic YouTube Music cover artwork matched to that genre/mood, then caches it.
    func hydrateYtmBrowseArtwork(for categories: [SpotifyBrowseCategory]) {
        let missing = categories.filter {
            $0.uri.hasPrefix("ytm:genre:") && $0.artworkURL.isEmpty && !ytmArtHydrating.contains($0.uri)
        }
        guard !missing.isEmpty else { return }
        for cat in missing { ytmArtHydrating.insert(cat.uri) }
        Task { [weak self] in
            guard let self else { return }
            var found: [String: String] = [:]
            var emptyURIs: Set<String> = []
            var batchStart = 0
            while batchStart < missing.count {
                let slice = Array(missing[batchStart..<min(batchStart + 4, missing.count)])
                batchStart += 4
                await withTaskGroup(of: (String, SpotifyBrowsePage?).self) { group in
                    for cat in slice {
                        group.addTask {
                            let page = try? await self.ytm.fetchMoodGenrePage(uri: cat.uri, fallbackTitle: cat.title)
                            return (cat.uri, page)
                        }
                    }
                    for await (uri, page) in group {
                        if let page {
                            self.ytmBrowsePageCache[uri] = page
                            if page.shelves.isEmpty && page.subcategories.isEmpty {
                                emptyURIs.insert(uri)
                            } else if let art = page.shelves.flatMap(\.cards).first(where: { !($0.thumb ?? "").isEmpty })?.thumb {
                                found[uri] = art
                            }
                        }
                        self.ytmArtHydrating.remove(uri)
                    }
                }
                if !found.isEmpty || !emptyURIs.isEmpty {
                    self.applyYtmGenreArtwork(found, dropEmpty: emptyURIs)
                    found.removeAll()
                    emptyURIs.removeAll()
                }
            }
        }
    }

    private func applyYtmGenreArtwork(_ artByURI: [String: String], dropEmpty: Set<String> = []) {
        guard (!artByURI.isEmpty || !dropEmpty.isEmpty), !ytmBrowseSections.isEmpty else { return }
        var changed = false
        let updated = ytmBrowseSections.compactMap { sec -> SpotifyBrowseSection? in
            let cats = sec.categories.compactMap { cat -> SpotifyBrowseCategory? in
                if dropEmpty.contains(cat.uri) {
                    changed = true
                    return nil
                }
                guard cat.artworkURL.isEmpty, let art = artByURI[cat.uri], !art.isEmpty else { return cat }
                changed = true
                return SpotifyBrowseCategory(uri: cat.uri, title: cat.title, colorHex: cat.colorHex, artworkURL: art)
            }
            return cats.isEmpty ? nil : SpotifyBrowseSection(id: sec.id, title: sec.title, categories: cats)
        }
        if changed {
            ytmBrowseSections = updated
            persistAsync(updated, forKey: "cache_ytm_genres_vi")
        }
    }

    func loadSpotifyBrowseIfNeeded() {
        let stale = spotifyBrowseUpdatedAt.map { Date().timeIntervalSince($0) >= 900 } ?? true
        if spotifyBrowseSections.isEmpty || stale {
            loadSpotifyBrowse(force: false)
        }
    }

    @discardableResult
    func loadSpotifyBrowse(force: Bool = false) -> Task<Void, Never>? {
        if !force && spotifyBrowseTask != nil { return spotifyBrowseTask }
        if !force && !spotifyBrowseSections.isEmpty,
           let updated = spotifyBrowseUpdatedAt,
           Date().timeIntervalSince(updated) < 900 {
            return nil
        }
        spotifyBrowseTask?.cancel()
        loadingSpotifyBrowse = true
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.loadingSpotifyBrowse = false
                    self.spotifyBrowseTask = nil
                }
            }
            if let sections = try? await self.spotify.fetchBrowseAll(),
               !Task.isCancelled, !sections.isEmpty {
                self.spotifyBrowseSections = sections
                self.spotifyBrowseUpdatedAt = Date()
                self.persistAsync(sections, forKey: "cache_sp_genres_v2")
            }
        }
        spotifyBrowseTask = task
        return task
    }

    func refreshSpotifyBrowse() async {
        await loadSpotifyBrowse(force: true)?.value
    }

    func cachedSpotifyBrowsePage(uri: String) -> SpotifyBrowsePage? {
        spotifyBrowsePageCache[uri]
    }

    func fetchSpotifyBrowsePage(uri: String, fallbackTitle: String) async throws -> SpotifyBrowsePage {
        let page = try await spotify.fetchBrowsePage(uri: uri, fallbackTitle: fallbackTitle)
        spotifyBrowsePageCache[uri] = page
        return page
    }

    func stopPlayback() {
        endResolveBackgroundTask()
        mixedPlaylist = nil
        activePlaySeq &+= 1
        resolvingRecovery = false
        playbackError = nil
        playbackRecovery = PlaybackRecovery()
        recoveryPositionMs = nil
        playTask?.cancel()
        prefetchNextTask?.cancel()
        probeTask?.cancel()
        paletteTask?.cancel()
        translateTask?.cancel()
        cancelQueueMix()
        cancelMixState()
        setSleepTimerMinutes(0)
        playerEngine.stopImmediately(clearNowPlaying: true)

        queue = []
        queueIndex = 0
        queueVersion &+= 1
        pendingResumeMs = nil
        activeSeek = nil
        playbackClock.update(positionMs: 0, durationMs: 0)
        isPlaying = false
        isResolving = false
        isBuffering = false
        probingSources = false
        translatingLyrics = false
        nowPlayingOpen = false
        sourceSheetOpen = false
        lyrics = LyricsResponse()
        activeAudio = nil
        activeSourceOverride = .AUTO
        qualityBadge = ""
        sourceLabel = ""
        availableSources = []
        resolveTrace = []
        resolveMs = 0
        tailScanKey = nil
        tailBeat = nil
        abLoopStartMs = nil
        abLoopEndMs = nil
        refreshArtworkPalette(nil)
        defaults.removeObject(forKey: Self.playbackSessionKey)
        defaults.removeObject(forKey: Self.playbackPositionKey)
    }

    func preservePlaybackDuringLyricsTransition() {
        guard !isResolving, pendingResumeMs == nil, activeSeek == nil else { return }
        playerEngine.preservePlaybackDuringLyricsTransition()
    }

    func togglePlayPause() {
        if isResolving {
            guard resolvingRecovery else { return }
            activePlaySeq &+= 1
            playTask?.cancel()
            resolvingRecovery = false
            isResolving = false
            isBuffering = false
            pendingResumeMs = positionMs
            savePlaybackSession()
            return
        }
        if !playerEngine.hasCurrentItem {
            playCurrent(sourceOverride: activeSourceOverride, seekToMsOnReady: pendingResumeMs ?? 0)
            return
        }
        if playerEngine.playbackRequested {
            playerEngine.pause()
            isPlaying = false
            isBuffering = false
            savePlaybackSession()
        } else {
            closePodcastPlayer()
            playbackError = nil
            isPlaying = true
            playerEngine.play()
        }
    }

    func seekToFraction(_ frac: Float) {
        guard durationMs > 0 else { return }
        let clampedFrac = Double(min(max(frac, 0), 1))
        seekToMs(Int64(clampedFrac * Double(durationMs)))
    }

    func seekToMs(_ targetMs: Int64) {
        cancelMixState()
        playbackRecovery = PlaybackRecovery()
        recoveryPositionMs = nil
        let clamped = durationMs > 0 ? min(max(targetMs, 0), durationMs) : max(targetMs, 0)
        playbackClock.update(positionMs: clamped)
        if pendingResumeMs != nil {
            pendingResumeMs = clamped
        } else if playerEngine.hasCurrentItem {
            let request = UUID()
            activeSeek = request
            playerEngine.seek(toMs: clamped) { [weak self] in
                guard let self, self.activeSeek == request else { return }
                self.activeSeek = nil
            }
        }
        savePlaybackSession()
    }

    func nextTrack() {
        if let mixedPlaylist {
            playMixedItem(at: mixedPlaylist.index + 1)
            return
        }
        guard queueIndex + 1 < queue.count else { return }
        cancelQueueMix()
        cancelMixState()
        queueIndex += 1
        queueVersion &+= 1
        playCurrent()
    }

    func prevTrack() {
        if let mixedPlaylist {
            playMixedItem(at: mixedPlaylist.index - 1)
            return
        }
        guard queueIndex > 0 else { return }
        cancelQueueMix()
        cancelMixState()
        queueIndex -= 1
        queueVersion &+= 1
        playCurrent()
    }

    func toggleShuffle() {
        cancelMixState()
        shuffleEnabled.toggle()
        mixedPlaylist?.setShuffle(shuffleEnabled)
        queueVersion &+= 1
    }
    func toggleRepeatOne() {
        cancelMixState()
        repeatOne.toggle()
        queueVersion &+= 1
    }

    func setSleepTimerMinutes(_ minutes: Int) {
        sleepTimerTask?.cancel()
        sleepAfterCurrentTrack = false
        if minutes <= 0 {
            sleepTimerRemainingMs = 0
            return
        }
        sleepTimerRemainingMs = Int64(minutes) * 60_000
        sleepTimerTask = Task {
            while !Task.isCancelled && sleepTimerRemainingMs > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                let next = max(sleepTimerRemainingMs - 1000, 0)
                sleepTimerRemainingMs = next
                if next == 0 {
                    playerEngine.pause()
                    isPlaying = false
                }
            }
        }
    }

    func setSleepAfterCurrentTrack(_ enabled: Bool) {
        sleepTimerTask?.cancel()
        sleepTimerRemainingMs = 0
        sleepAfterCurrentTrack = enabled
    }

    func cycleAbLoop() {
        let pos = positionMs
        if abLoopStartMs == nil {
            abLoopStartMs = pos
            abLoopEndMs = nil
        } else if abLoopEndMs == nil, let start = abLoopStartMs, pos > start + 500 {
            abLoopEndMs = pos
            playerEngine.seek(toMs: start)
        } else {
            abLoopStartMs = nil
            abLoopEndMs = nil
        }
    }

    // MARK: - Offline Downloads + Cancel Dialog

    func resolveSpotifyUser() async {
        guard spotifySignedIn, spotifyUserID == nil else { return }
        let revision = libraryAccountRevisions[.SPOTIFY]
        guard let id = try? await spotify.currentSpotifyUserID(), !Task.isCancelled,
              revision == libraryAccountRevisions[.SPOTIFY] else { return }
        spotifyUserID = id
    }

    func ownsSpotifyPlaylist(_ card: CardItem) -> Bool {
        spotifySignedIn && SpotifyPlaylistPayload.owns(card.spotifyOwnerID, accountID: spotifyUserID)
    }

    private func requireSpotifyOwner(_ card: CardItem) throws {
        guard ownsSpotifyPlaylist(card) else { throw CocoaError(.fileWriteNoPermission) }
    }

    func cachedEditablePlaylists(on mode: PlatformMode) -> [CardItem] {
        let cards = mode == .SPOTIFY ? spotifyLibrary.playlists : ytmLibrary.playlists
        let regular = cards.filter { $0.isRegularPlaylist }
        guard mode == .SPOTIFY else { return regular }
        let owned = regular.filter { ownsSpotifyPlaylist($0) }
        if !owned.isEmpty { return owned }
        return regular.filter { card in
            if let owner = card.spotifyOwnerID?.lowercased(), owner == "spotify" { return false }
            if card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "spotify" { return false }
            return true
        }
    }

    func editablePlaylists(on mode: PlatformMode) async -> [CardItem] {
        if mode == .SPOTIFY { await resolveSpotifyUser() }
        var cards = mode == .SPOTIFY ? spotifyLibrary.playlists : ytmLibrary.playlists
        if cards.isEmpty || (mode == .SPOTIFY && cards.allSatisfy({ $0.spotifyOwnerID == nil })) {
            let fetched = await playlists(on: mode)
            if !fetched.isEmpty {
                cards = fetched
                if mode == .SPOTIFY {
                    spotifyLibrary.playlists = fetched
                } else {
                    ytmLibrary.playlists = fetched
                }
            }
        }
        let regular = cards.filter { $0.isRegularPlaylist }
        guard mode == .SPOTIFY else { return regular }
        let owned = regular.filter { ownsSpotifyPlaylist($0) }
        if !owned.isEmpty { return owned }
        return regular.filter { card in
            if let owner = card.spotifyOwnerID?.lowercased(), owner == "spotify" { return false }
            if card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "spotify" { return false }
            return true
        }
    }

    func playlists(on mode: PlatformMode) async -> [CardItem] {
        if mode == .SPOTIFY { return (await spotify.library()).playlists }
        return (await ytm.library()).playlists
    }

    func searchLibraryCatalog(_ query: String, on mode: PlatformMode) async throws -> SearchResponse {
        if mode == .SPOTIFY { return try await spotify.search(query) }
        return try await ytm.search(query)
    }

    func searchLibraryArtists(_ query: String, on mode: PlatformMode, continuation: String? = nil) async throws -> ArtistSearchPage {
        if mode == .SPOTIFY { return try await spotify.searchArtists(query, continuation: continuation) }
        return try await ytm.searchArtists(query, continuation: continuation)
    }

    func createPlaylist(title: String, on mode: PlatformMode) async throws -> CardItem {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw URLError(.badURL) }
        guard isLibrarySignedIn(on: mode) else { throw URLError(.userAuthenticationRequired) }
        let revision = libraryAccountRevisions[mode]
        if mode == .SPOTIFY {
            await resolveSpotifyUser()
            guard spotifyUserID != nil, revision == libraryAccountRevisions[mode] else {
                throw URLError(.userAuthenticationRequired)
            }
        }
        let id = mode == .SPOTIFY ? try await spotify.createPlaylist(title: title)
            : try await ytm.createPlaylist(title: title)
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        let card = CardItem(title: title, kind: "playlist", id: id, spotifyOwnerID: mode == .SPOTIFY ? spotifyUserID : nil)
        rememberPlaylist(card, on: mode)
        statusMessage = "Đã tạo playlist"
        return card
    }

    func addToPlaylist(_ playlist: CardItem, track: TrackItem) async throws {
        let mode = track.libraryPlatform
        let revision = libraryAccountRevisions[mode]
        if mode == .SPOTIFY {
            if spotifyUserID == nil { await resolveSpotifyUser() }
            if let owner = playlist.spotifyOwnerID, let account = spotifyUserID, !owner.isEmpty, owner != account {
                throw CocoaError(.fileWriteNoPermission)
            }
            try await spotify.addToPlaylist(playlist.id, track: track)
        } else {
            try await ytm.addToPlaylist(playlist, track: track)
        }
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        if collectionDetail?.kind == "playlist", collectionDetail?.platform == mode, collectionDetail?.id == playlist.id {
            collectionDetail?.tracks.append(track)
            if mode == .SPOTIFY { collectionDetail?.playlistOrder?.append("spotify:track:\(track.spotifyTrackId)") }
        }
        statusMessage = "Đã thêm bài hát vào playlist"
    }

    func addToPlaylist(_ playlist: CardItem, episode: SpotifyPodcastEpisode) async throws {
        let revision = libraryAccountRevisions[.SPOTIFY]
        if spotifyUserID == nil { await resolveSpotifyUser() }
        if let owner = playlist.spotifyOwnerID, let account = spotifyUserID, !owner.isEmpty, owner != account {
            throw CocoaError(.fileWriteNoPermission)
        }
        try await spotify.addToPlaylist(playlist.id, episode: episode)
        guard libraryAccountRevisions[.SPOTIFY] == revision else { throw CancellationError() }
        spotifyPodcasts.recordPlaylistAddition(playlist.id, episodeID: episode.id)
        if collectionDetail?.kind == "playlist", collectionDetail?.platform == .SPOTIFY, collectionDetail?.id == playlist.id {
            let episodes = collectionDetail?.playlistEpisodes ?? []
            collectionDetail?.playlistEpisodes = episodes + [episode]
            collectionDetail?.playlistOrder?.append("spotify:episode:\(episode.id)")
        }
        statusMessage = "Đã thêm tập vào playlist"
    }

    func playlistRecent(on mode: PlatformMode) -> [TrackItem] {
        mode == .SPOTIFY ? recentlyPlayedSpotifyTracks + spotifyHome.recentlyPlayed : recentlyPlayedYouTubeTracks
    }

    func playlistSuggestions(for tracks: [TrackItem], on mode: PlatformMode, rotation: Int) async -> [TrackItem] {
        let recent = playlistRecent(on: mode)
        let shelves = mode == .SPOTIFY ? spotifyHome.shelves : ytmHome.shelves
        let home = mode == .SPOTIFY ? spotifyHome.recommendedTracks : ytmHome.quickPicks
        let likes = mode == .SPOTIFY ? spotifyLibrary.likedTracks : ytmLibrary.liked
        let seeds = tracks.isEmpty ? recent : tracks
        let seed = seeds.isEmpty ? nil : seeds[rotation % seeds.count]
        var pool = home + recent + likes
        for shelf in shelves {
            pool += shelf.tracks + shelf.cards.compactMap(\.track)
        }
        if let seed, seed.libraryPlatform == mode {
            do {
                let radio = mode == .SPOTIFY ? try await spotify.radio(for: seed) : try await ytm.radio(for: seed)
                pool = radio + pool
            } catch let error as NSError where error.domain == "SpotifyEngine" && error.code == 429 {
                return PlaylistSuggestions.candidates(pool, excluding: tracks, mode: mode)
            } catch {
                if Task.isCancelled { return [] }
            }
        }
        var results = PlaylistSuggestions.candidates(pool, excluding: tracks, mode: mode)
        if results.count < 6 && !Task.isCancelled {
            let artist = seed?.artist.split(separator: ",").first.map(String.init)
            let query = artist ?? ["V-Pop", "Pop", "K-Pop"][rotation % 3]
            if let matches = try? await searchLibraryCatalog(query, on: mode) {
                results = PlaylistSuggestions.candidates(results + matches.tracks + matches.videos, excluding: tracks, mode: mode)
            }
            if results.isEmpty && !Task.isCancelled {
                await loadHome(force: false, on: mode)?.value
                let picks = mode == .SPOTIFY ? spotifyHome.recommendedTracks : ytmHome.quickPicks
                let refreshed = mode == .SPOTIFY ? spotifyHome.shelves : ytmHome.shelves
                let songs = refreshed.flatMap { $0.tracks + $0.cards.compactMap(\.track) }
                results = PlaylistSuggestions.candidates(picks + songs, excluding: tracks, mode: mode)
            }
        }
        return results
    }

    func playlistEpisodes(matching term: String) async throws -> [SpotifyPodcastEpisode] {
        try await spotify.searchPlaylistEpisodes(term)
    }

    func playlistContents(_ card: CardItem, on mode: PlatformMode) async throws -> CollectionDetail {
        if mode == .SPOTIFY {
            return try await spotify.collection(id: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb)
        }
        return try await ytm.collection(browseId: card.id, kind: card.kind, fallbackTitle: card.title, fallbackThumb: card.thumb)
    }

    func refreshPlaylist(_ detail: CollectionDetail) async throws {
        let revision = libraryAccountRevisions[detail.platform]
        let refreshed = try await playlistContents(detail.playlistCard, on: detail.platform)
        guard !Task.isCancelled, libraryAccountRevisions[detail.platform] == revision,
              collectionDetail == detail else { return }
        collectionDetail = refreshed
        error = nil
    }

    func uploadCover(_ data: Data, for detail: CollectionDetail) async throws {
        let revision = libraryAccountRevisions[.SPOTIFY]
        try requireSpotifyOwner(detail.playlistCard)
        try await spotify.uploadPlaylistCover(detail.id, jpeg: data)
        guard libraryAccountRevisions[.SPOTIFY] == revision else { throw CancellationError() }
    }

    func updatePlaylist(_ detail: CollectionDetail, title: String, description: String?, isPublic: Bool? = nil) async throws {
        let mode = detail.platform
        let revision = libraryAccountRevisions[mode]
        let key = LibraryEntryID.providerPlaylist(detail.playlistCard, on: mode)
        guard libraryWrites.insert(key).inserted else { throw CancellationError() }
        defer { libraryWrites.remove(key) }
        if mode == .SPOTIFY {
            try requireSpotifyOwner(detail.playlistCard)
            try await spotify.updatePlaylist(detail.id, title: title, description: description, isPublic: isPublic)
        } else {
            try await ytm.updatePlaylist(detail.id, title: title, description: description)
        }
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        var card = detail.playlistCard
        card.title = title
        rememberPlaylist(card, on: mode)
        if collectionDetail?.id == detail.id, collectionDetail?.platform == mode {
            collectionDetail?.title = title
            if let description { collectionDetail?.playlistDescription = description }
            if let isPublic { collectionDetail?.playlistPublic = isPublic }
        }
        statusMessage = "Đã lưu thay đổi trên \(mode == .SPOTIFY ? "Spotify" : "YouTube Music")"
    }

    func savePlaylistItems(_ items: [PlaylistDraftItem], original: CollectionDetail) async throws {
        let mode = original.platform
        let revision = libraryAccountRevisions[mode]
        let key = LibraryEntryID.providerPlaylist(original.playlistCard, on: mode)
        guard collectionDetail == original, isLibrarySignedIn(on: mode),
              libraryWrites.insert(key).inserted else { throw PlaylistEditError.changed }
        defer { libraryWrites.remove(key) }
        let tracks = items.compactMap(\.track)
        if mode == .SPOTIFY {
            try requireSpotifyOwner(original.playlistCard)
            let loaded = PlaylistDraftItem.items(tracks: original.tracks, episodes: original.playlistEpisodes ?? [],
                                                 order: original.playlistOrder)
            guard loaded.map(\.uri) == original.playlistOrder else { throw PlaylistEditError.changed }
            try await spotify.editPlaylistItems(original, desired: items.map(\.uri))
        } else {
            try await ytm.editPlaylistItems(original, tracks: tracks)
        }
        guard revision == libraryAccountRevisions[mode], collectionDetail == original else { return }
        var updated = original
        updated.tracks = tracks
        if mode == .SPOTIFY {
            updated.playlistEpisodes = items.compactMap(\.episode)
            updated.playlistOrder = items.map(\.uri)
        }
        collectionDetail = updated
    }

    func removePlaylistTrack(_ track: TrackItem, from detail: CollectionDetail) async throws {
        let mode = detail.platform
        let revision = libraryAccountRevisions[mode]
        let key = LibraryEntryID.providerPlaylist(detail.playlistCard, on: mode)
        guard libraryWrites.insert(key).inserted else { throw CancellationError() }
        defer { libraryWrites.remove(key) }
        if mode == .SPOTIFY {
            try requireSpotifyOwner(detail.playlistCard)
            try await spotify.removePlaylistTrack(track, from: detail.id)
        } else {
            try await ytm.removePlaylistTrack(track, from: detail.id)
        }
        guard libraryAccountRevisions[mode] == revision else { throw CancellationError() }
        if collectionDetail?.id == detail.id, collectionDetail?.platform == mode {
            collectionDetail?.tracks.removeAll { $0.libraryKey == track.libraryKey }
            if mode == .SPOTIFY { collectionDetail?.playlistOrder?.removeAll { $0 == "spotify:track:\(track.spotifyTrackId)" } }
        }
        statusMessage = "Đã bỏ bài hát khỏi playlist"
    }

    private func rememberPlaylist(_ card: CardItem, on mode: PlatformMode) {
        libraryRequests[mode] = nil
        let key = LibraryEntryID.providerPlaylist(card, on: mode)
        var playlists = mode == .SPOTIFY ? spotifyLibrary.playlists : ytmLibrary.playlists
        if let index = playlists.firstIndex(where: { LibraryEntryID.providerPlaylist($0, on: mode) == key }) {
            playlists[index].title = card.title
        } else {
            playlists.insert(card, at: 0)
        }
        if mode == .SPOTIFY {
            spotifyLibrary.playlists = playlists
            persistAsync(spotifyLibrary, forKey: "cache_sp_lib")
        } else {
            ytmLibrary.playlists = playlists
            persistAsync(ytmLibrary, forKey: "cache_ytm_lib")
        }
    }

    func downloadTrack(_ track: TrackItem) {
        if downloadProgress[track.id] != nil {
            requestCancelDownload(track)
            return
        }
        if downloadManager.localFile(for: track) != nil { return }
        downloadProgress[track.id] = -1
        error = nil

        let task = Task {
            do {
                let resolved: ResolvedAudio
                if let active = activeAudio, currentTrack?.id == track.id, !active.isLocal, !active.url.isEmpty,
                   !track.requiresExactYouTubeVideo || active.sourceId == .YOUTUBE {
                    resolved = active
                } else {
                    resolved = try await resolver.resolve(track: track, settings: settings).selected
                }
                _ = try await downloadManager.download(track: track, audio: resolved) { [weak self] frac in
                    Task { @MainActor in
                        guard let self, self.downloadProgress[track.id] != nil else { return }
                        self.downloadProgress[track.id] = frac
                    }
                }
                downloadTasks.removeValue(forKey: track.id)
                refreshDownloads()
                downloadProgress.removeValue(forKey: track.id)
                if cancelDownloadCandidate?.id == track.id { cancelDownloadCandidate = nil }
                showTransientStatus("Đã tải xong: \(track.title)")
            } catch {
                downloadTasks.removeValue(forKey: track.id)
                downloadProgress.removeValue(forKey: track.id)
                if cancelDownloadCandidate?.id == track.id { cancelDownloadCandidate = nil }
                if !(error is CancellationError) && !Task.isCancelled {
                    self.error = "Tải xuống thất bại: \(error.localizedDescription)"
                }
            }
        }
        downloadTasks[track.id] = task
    }

    func requestCancelDownload(_ track: TrackItem) {
        if downloadProgress[track.id] != nil {
            cancelDownloadCandidate = track
        }
    }

    func dismissCancelDownload() {
        cancelDownloadCandidate = nil
    }

    func confirmCancelDownload() {
        guard let track = cancelDownloadCandidate else { return }
        downloadManager.cancel(trackId: track.id)
        downloadTasks.removeValue(forKey: track.id)?.cancel()
        downloadProgress.removeValue(forKey: track.id)
        cancelDownloadCandidate = nil
        showTransientStatus("Đã huỷ tải xuống: \(track.title)")
    }

    func deleteDownload(_ trackId: String) {
        downloadManager.delete(trackId: trackId)
        refreshDownloads()
    }

    // MARK: - Podcast Offline Downloads

    func downloadPodcast(_ episode: SpotifyPodcastEpisode) {
        if podcastDownloadProgress[episode.id] != nil {
            cancelPodcastDownloadCandidate = episode
            return
        }
        if downloadManager.localPodcastFile(episodeId: episode.id) != nil { return }
        podcastDownloadProgress[episode.id] = -1
        error = nil

        let task = Task {
            do {
                let resolved = try await resolveDownloadablePodcastAudio(episode)
                _ = try await downloadManager.downloadPodcast(
                    episode: episode,
                    remoteURL: resolved.url,
                    headers: resolved.headers
                ) { [weak self] frac in
                    Task { @MainActor in
                        guard let self, self.podcastDownloadProgress[episode.id] != nil else { return }
                        self.podcastDownloadProgress[episode.id] = frac
                    }
                }
                podcastDownloadTasks.removeValue(forKey: episode.id)
                refreshDownloads()
                podcastDownloadProgress.removeValue(forKey: episode.id)
                showTransientStatus("Đã tải xong podcast: \(episode.title)")
            } catch is CancellationError {
                podcastDownloadTasks.removeValue(forKey: episode.id)
                podcastDownloadProgress.removeValue(forKey: episode.id)
            } catch {
                podcastDownloadTasks.removeValue(forKey: episode.id)
                podcastDownloadProgress.removeValue(forKey: episode.id)
                showTransientStatus("Không tải được tập này: \(error.localizedDescription)")
            }
        }
        podcastDownloadTasks[episode.id] = task
    }

    func dismissCancelPodcastDownload() {
        cancelPodcastDownloadCandidate = nil
    }

    func confirmCancelPodcastDownload() {
        guard let episode = cancelPodcastDownloadCandidate else { return }
        downloadManager.cancelPodcast(episodeId: episode.id)
        podcastDownloadTasks.removeValue(forKey: episode.id)?.cancel()
        podcastDownloadProgress.removeValue(forKey: episode.id)
        cancelPodcastDownloadCandidate = nil
        showTransientStatus("Đã huỷ tải xuống: \(episode.title)")
    }

    func deletePodcastDownload(_ episodeId: String) {
        downloadManager.deletePodcast(episodeId: episodeId)
        refreshDownloads()
    }

    private func resolveDownloadablePodcastAudio(_ episode: SpotifyPodcastEpisode) async throws -> (url: URL, headers: [String: String]) {
        // Tier 1: Direct publisher RSS audio URL (MP3/M4A)
        if let reading = try? await PublisherTranscript(episode).load(),
           let audioURL = reading.audioURL,
           !audioURL.absoluteString.lowercased().contains(".m3u8") {
            return (audioURL, [:])
        }
        // Tier 2: YouTube full-episode audio stream fallback
        if let show = episode.show, !show.title.isEmpty {
            let query = "\(show.title) \(episode.title)"
            if let res = try? await ytm.search(query) {
                let pool = res.videos + res.tracks
                if let match = pool.first(where: { PodcastCaptionMatch.title($0.title, for: episode) }),
                   let vid = match.youtubeVideoID,
                   let stream = try? await ytm.resolveAudioStream(videoId: vid),
                   !stream.isHls,
                   let url = URL(string: stream.url),
                   !stream.url.lowercased().contains(".m3u8") {
                    return (url, stream.httpHeaders)
                }
            }
        }
        throw NSError(
            domain: "PodcastDownload",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Tập podcast này không hỗ trợ tải nguồn âm thanh trực tiếp"]
        )
    }

    private func showTransientStatus(_ msg: String) {
        statusMessage = msg
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if statusMessage == msg { statusMessage = nil }
        }
    }
}

#if DEBUG
extension PlayerStore {
    var podcastAuditEngine: SpotifyEngine { spotify }

    var podcastAuditCurrentEpisodes: [SpotifyPodcastEpisode] {
        let active = [podcastEpisode, podcastPlaybackEpisode, podcastVideo?.episode]
        let collection = collectionDetail.flatMap { $0.platform == .SPOTIFY ? $0.playlistEpisodes : nil } ?? []
        return active.compactMap { $0 } + (podcastEpisodePlaylist ?? []) + (podcastShorts?.episodes ?? []) + collection
    }
}
#endif

package com.ytmrs.lossless.player

import android.app.Application
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.MoreExecutors
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.update.*
import com.ytmrs.lossless.ui.ArtworkPalette
import com.ytmrs.lossless.ui.basePaletteFor
import com.ytmrs.lossless.ui.extractArtworkPalette
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeoutOrNull
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.random.Random

enum class QueueRepeat(val label: String) {
    OFF("Mặc định"), TRACK("Lặp một bài"), PLAYLIST("Lặp danh sách")
}

data class AccountPlaylistCreation(
    val trackId: String,
    val created: CardItem? = null,
    val saving: Boolean = false,
    val completed: Boolean = false,
    val error: String? = null
)

enum class CollectionTrackStatus { WAITING, DOWNLOADING, SAVED, FAILED, CANCELLED }

internal val CollectionDetail.downloadKey: String
    get() = "$platform:$kind:$id"

data class CollectionDownload(
    val key: String,
    val title: String,
    val tracks: List<TrackItem>,
    val statuses: List<CollectionTrackStatus>,
    val paused: Boolean = false,
    val duplicates: Int = 0,
    val existing: Int = 0,
    val stopping: Boolean = false
) {
    val active get() = statuses.any { it == CollectionTrackStatus.WAITING || it == CollectionTrackStatus.DOWNLOADING }
}

internal fun pendingDownloads(
    singles: Map<String, TrackItem>,
    batches: List<CollectionDownload>
): LinkedHashMap<String, TrackItem> {
    val pending = LinkedHashMap(singles)
    for (batch in batches.asReversed()) {
        if (batch.paused || batch.stopping) continue
        batch.tracks.forEachIndexed { i, t ->
            if (batch.statuses[i] == CollectionTrackStatus.WAITING || batch.statuses[i] == CollectionTrackStatus.DOWNLOADING)
                pending.putIfAbsent(t.id, t)
        }
    }
    return pending
}

// Identity distinguishes repeated notices with the same text.
class StatusNotice(val text: String)

data class AppUiState(
    val platform: PlatformMode = PlatformMode.YOUTUBE,
    val tab: MainTab = MainTab.HOME,
    val loadingHome: Boolean = false,
    val loadingLibrary: Boolean = false,
    val loadingSearch: Boolean = false,
    val loadingCollection: Boolean = false,
    val error: String? = null,

    // Settings & Theme
    val settings: AppSettings = AppSettings(),
    val artworkPalette: ArtworkPalette = ArtworkPalette(),
    val settingsSection: String? = null,
    val settingsQuery: String = "",

    // Account state
    val ytmSignedIn: Boolean = false,
    val spotifySignedIn: Boolean = false,
    val activeLogin: PlatformMode? = null,
    val selectedYtmMood: String = "Tất cả",
    val selectedSpotifyFilter: String = "Tất cả",

    // Browse / Genres (Spotify 4-section & YTM Moods/Vietnamese Hub)
    val spotifyBrowseSections: List<SpotifyBrowseSection> = emptyList(),
    val ytmBrowseSections: List<SpotifyBrowseSection> = emptyList(),
    val loadingSpotifyBrowse: Boolean = false,
    val loadingYtmBrowse: Boolean = false,
    val browsePages: Map<String, SpotifyBrowsePage> = emptyMap(),
    val loadingBrowsePages: Set<String> = emptySet(),

    // Home, Library & Detail Navigation
    val ytmHome: YtmHomeResponse = YtmHomeResponse(),
    val spotifyHome: SpotifyHomeResponse = SpotifyHomeResponse(),
    val ytmLibrary: YtmLibraryResponse = YtmLibraryResponse(),
    val spotifyLibrary: SpotifyLibraryResponse = SpotifyLibraryResponse(),
    val collectionDetail: CollectionDetail? = null,
    val devicePlaylists: List<CollectionDetail> = emptyList(),
    val recentPlaylistIds: List<String> = emptyList(),
    val accountPlaylistCreation: AccountPlaylistCreation? = null,
    val downloadedTracks: List<TrackItem> = emptyList(),
    val transferDetails: Map<String, String> = emptyMap(),
    val downloadProgress: Map<String, Float> = emptyMap(),
    val downloadsOpen: Boolean = false,
    val collectionDownloads: List<CollectionDownload> = emptyList(),
    val focusedDownload: String? = null,
    val cancelCollectionDownload: String? = null,

    // Search & live suggestions (isolated per platform)
    val searchQuery: String = "",
    val recentSearchEntriesYt: List<RecentSearchEntry> = emptyList(),
    val recentSearchEntriesSp: List<RecentSearchEntry> = emptyList(),
    val suggest: SuggestResponse = SuggestResponse(),
    val searchResults: SearchResponse? = null,

    // Navigation overlays & Stream Diagnostics
    val activeAudio: ResolvedAudio? = null,
    val availableSources: List<ResolvedAudio> = emptyList(),
    val resolveTrace: List<ResolveTraceEntry> = emptyList(),
    val resolveMs: Long = 0L,
    val activeSourceOverride: AudioSourceId = AudioSourceId.AUTO,
    val probingSources: Boolean = false,
    val sourceSheetOpen: Boolean = false,
    val detailTrack: TrackItem? = null,
    val cancelDownloadCandidate: TrackItem? = null,
    val notice: StatusNotice? = null,

    // Playback state
    val queue: List<TrackItem> = emptyList(),
    val queueIndex: Int = -1,
    val queueVersion: Long = 0L,
    val smartQueuePreview: List<Int>? = null,
    val smartQueueRevision: Long = -1L,
    val loadingRecommendations: Boolean = false,
    val smartQueueBusy: Boolean = false,
    val smartUndoRevision: Long = -1L,
    val isPlaying: Boolean = false,
    val isResolving: Boolean = false,
    val isBuffering: Boolean = false,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val qualityBadge: String = "",
    val sourceLabel: String = "",
    val lyrics: LyricsResponse = LyricsResponse(),
    val availableLyrics: List<LyricsResponse> = emptyList(),
    val pinnedLyricsSource: LyricSourceId? = null,
    val translatingLyrics: Boolean = false,
    val nowPlayingOpen: Boolean = false,
    val shuffleEnabled: Boolean = false,
    val repeat: QueueRepeat = QueueRepeat.OFF,
    val likedIds: Set<String> = emptySet(),

    // AutoMix live engine state
    val mixState: MixLifecycleState = MixLifecycleState.IDLE,
    val mixProgress: Float? = null,
    val mixBpm: Float? = null,
    val mixIncomingTrack: TrackItem? = null,
    val previousTrackPalette: ArtworkPalette? = null,

    // Timers & A-B Loop
    val sleepTimerRemainingMs: Long = 0L,
    val sleepAfterCurrentTrack: Boolean = false,
    val abLoopStartMs: Long? = null,
    val abLoopEndMs: Long? = null,

    // Personal Playlists (.spotubeplaylist)
    val personalPlaylists: List<PersonalPlaylist> = emptyList(),
    val personalSort: LibrarySortOrder = LibrarySortOrder.RECENT,
    val personalPinnedIds: Set<String> = emptySet(),
    val personalPinnedOnly: Boolean = false,
    val openPersonalPlaylistId: String? = null,
    val personalPlaylistEditing: PersonalPlaylist? = null,
    val personalPlaylistCreating: Boolean = false,
    val personalDraftCover: String? = null,
    val addToPersonalTrack: TrackItem? = null,
    val sharePersonalPlaylistId: String? = null,

    // Spotify Podcasts (Local Redesign + Offline Downloads)
    val podcastFeed: SpotifyPodcastFeed = SpotifyPodcastFeed(),
    val podcastFollowingLoading: Boolean = false,
    val podcastFollowingFailed: Boolean = false,
    val podcastTranscriptSource: String = "",
    val podcastTranscriptLoading: Boolean = false,
    val podcastFollowing: List<SpotifyPodcastShow> = emptyList(),
    val podcastLoading: Boolean = false,
    val podcastShow: SpotifyPodcastShow? = null,
    val podcastShowEpisodes: List<SpotifyPodcastEpisode> = emptyList(),
    val podcastShowLoading: Boolean = false,
    val podcastShowFollowing: Boolean = false,
    val podcastActiveEpisode: SpotifyPodcastEpisode? = null,
    val podcastPlayerOpen: Boolean = false,
    val podcastShorts: List<SpotifyPodcastEpisode>? = null,
    val podcastShortsIndex: Int = 0,
    val podcastTranscriptCues: List<PodcastPreviewCue> = emptyList(),
    val podcastTranscriptOffsetSec: Double = 0.0,
    val podcastSpeed: Float = 1.0f,
    val podcastQueue: List<SpotifyPodcastEpisode> = emptyList(),
    val podcastRecent: List<SpotifyPodcastEpisode> = emptyList(),
    val podcastDownloadedEntries: List<DownloadedPodcastEntry> = emptyList(),
    val podcastDownloadedIds: Set<String> = emptySet(),
    val podcastDownloadProgress: Map<String, Float> = emptyMap(),

    // App Self-Update state
    val updateState: AppUpdateState = AppUpdateState.Idle,
    val lastUpdateCheckMs: Long = 0L
) {
    val statusMessage: String? get() = notice?.text
    val repeatOne: Boolean get() = repeat == QueueRepeat.TRACK

    val currentTrack: TrackItem?
        get() = queue.getOrNull(queueIndex)

    // Keep the navigation stack below the player, even when playback is paused.
    internal fun fromMediaSession(): AppUiState =
        if (currentTrack == null) this
        else copy(nowPlayingOpen = true, sourceSheetOpen = false, detailTrack = null)

    val isMixing: Boolean
        get() = mixState == MixLifecycleState.MIXING && mixProgress != null

    val progressFraction: Float
        get() = if (durationMs > 0L) (positionMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f) else 0f

    val recentSearchEntries: List<RecentSearchEntry>
        get() = if (platform == PlatformMode.SPOTIFY) recentSearchEntriesSp else recentSearchEntriesYt

    val activeBrowseSections: List<SpotifyBrowseSection>
        get() = if (platform == PlatformMode.SPOTIFY) spotifyBrowseSections else ytmBrowseSections

    val loadingActiveBrowse: Boolean
        get() = if (platform == PlatformMode.SPOTIFY) loadingSpotifyBrowse else loadingYtmBrowse
}

@OptIn(UnstableApi::class)
class PlayerViewModel(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("ytm_rs_android", Context.MODE_PRIVATE)
    internal val flowStore = FlowStore(app)
    private val character = SongCharacter()
    private val _songHint = MutableStateFlow<SongHint?>(null)
    internal val songHint = _songHint.asStateFlow()
    private var lastReading = 0L

    private fun refreshStage(st: AppUiState) {
        val track = st.currentTrack?.takeIf { st.podcastActiveEpisode == null }
        val base = st.settings.songStages[track?.id] ?: st.settings.flowStage
        StageBus.watching = track?.id?.takeIf { base.enabled || StageBus.screenOpen }
        val stamp = StageBus.timestamp
        if (stamp != lastReading && track != null && st.isPlaying && !st.isResolving &&
            StageBus.readingFor == track.id && System.nanoTime()-stamp in 0L..1500000000L) {
            lastReading = stamp
            val beat = st.activeAudio?.url?.let { AudioPcmAnalyzer.cachedHead(it,st.settings.onnxRhythmAnalysis) }
            _songHint.value = character.observe(track,stamp,StageBus.reading,beat)
        } else if (_songHint.value?.id != track?.id) {
            _songHint.value = character.observe(track,0L,0L,null)
        }
        val suggestion = _songHint.value
        StageBus.config = if (base.enabled && base.autoStyle && suggestion != null && suggestion.id == track?.id)
            suggestion.preset else base
    }
    private val queries = QueryCache<SearchResponse>(36, 120_000)
    private val suggestions = QueryCache<SuggestResponse>(32, 45_000)

    private fun invalidateQueries() {
        queries.clear()
        suggestions.clear()
        searchJob?.cancel()
        suggestJob?.cancel()
        _ui.update { it.copy(loadingSearch=false, searchResults=null, suggest=SuggestResponse()) }
    }

    internal suspend fun flowSearch(mode: PlatformMode, term: String): SearchResponse {
        return try {
            withTimeoutOrNull(6500L) {
                queries.get("flow/$mode/${term.trim().lowercase()}", { it.tracks.isNotEmpty() }) {
                    if (mode == PlatformMode.SPOTIFY) spotify.search(term) else ytm.search(term, songsOnly = true)
                }
            } ?: SearchResponse()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            SearchResponse()
        }
    }
    private val cacheJson = Json { ignoreUnknownKeys = true; isLenient = true; encodeDefaults = true }

    private val http = OkHttpClient.Builder()
        .dispatcher(okhttp3.Dispatcher().apply {
            maxRequests = 64
            maxRequestsPerHost = 12
        })
        .followRedirects(true)
        .followSslRedirects(true)
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .build()

    private val ytm = YtmEngine(http)
    private val spotify = SpotifyEngine(http, prefs)
    private val downloadManager = DownloadManager(app, http)
    private val nct = NctFlow(app)
    private val losslessResolver = LosslessResolver(ytm, downloadManager, http, nct)
    val nctConnected get() = nct.connected

    suspend fun connectNctError(account: String, password: String): String? {
        val error = nct.loginWithError(account, password)
        if (error == null) {
            losslessResolver.clearCache()
        }
        return error
    }

    suspend fun connectNct(account: String, password: String): Boolean =
        connectNctError(account, password) == null

    suspend fun disconnectNct() {
        nct.logout()
        losslessResolver.clearCache()
        updateSettings { it.copy(pinnedSource = it.pinnedSource?.takeUnless { id -> id == AudioSourceId.NCT }) }
    }
    private val lyricsEngine = LyricsEngine(http, ytm, app.cacheDir, spotify, downloadManager::getLocalFile)
    private val personalLibrarySp = PersonalLibrary(app.filesDir, PlatformMode.SPOTIFY)
    private val personalLibraryYt = PersonalLibrary(app.filesDir, PlatformMode.YOUTUBE)
    private val podcastEngine = SpotifyPodcastEngine(http, spotify, app.filesDir)
    private val podcastTranscripts = PodcastTranscriptEngine(http, spotify, ytm, app.cacheDir)
    private var podcastJob: Job? = null
    private var clipEndMs: Long? = null
    private var lastPodcastSave = 0L
    private var alignment = TranscriptAlignment()
    private val podcastDownloads = PodcastDownloadManager(app, http)

    private fun activePersonalLibrary(): PersonalLibrary =
        if (_ui.value.platform == PlatformMode.SPOTIFY) personalLibrarySp else personalLibraryYt

    private fun syncPersonalLibraryUi() {
        val lib = activePersonalLibrary()
        _ui.update { st ->
            val sorted = lib.sortedPlaylists(st.personalSort)
            st.copy(
                personalPlaylists = if (st.personalPinnedOnly) sorted.filter { it.id in lib.data.pinnedIds } else sorted,
                personalPinnedIds = lib.data.pinnedIds
            )
        }
    }

    private val _ui = MutableStateFlow(AppUiState(
        recentPlaylistIds = prefs.getString("recent_playlist_ids", null)?.split('\n').orEmpty()
    ))
    val ui: StateFlow<AppUiState> = _ui.asStateFlow()

    private var controller: MediaController? = null
    private val controllerReady = CompletableDeferred<MediaController>()
    private var homeJob: Job? = null
    private var suggestJob: Job? = null
    private var searchJob: Job? = null
    private var collectionJob: Job? = null
    private var libraryJob: Job? = null
    private var searchSubmitted = false
    private var playJob: Job? = null
    private var retriedStreamVersion = -1L
    private var handledEndVersion = -1L
    private var awaitingRadioAtEnd = false
    private val connectivity = getApplication<Application>().getSystemService(android.net.ConnectivityManager::class.java)
    private val radioNetworkCallback = object : android.net.ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: android.net.Network) {
            viewModelScope.launch {
                if (awaitingRadioAtEnd && _ui.value.settings.autoplay && controller?.playWhenReady == true) {
                    radioVersion = -1L
                    extendRadioQueue()
                }
            }
        }
    }
    private var smartQueueJob: Job? = null
    private var undoQueue: List<TrackItem>? = null
    private var preparedEdit: StudioMixConfig? = null
    private var playlistWrite: Job? = null
    private var pendingPlaylistAuth: String? = null
    private var manualSeek: Triple<Long, Long, Long>? = null
    private var manualOutroVersion: Long? = null
    private var suggestionsStart: Int? = null
    private var flowExclusions: List<TrackItem>? = null
    private var radioAttempts = 0
    private var radioJob: Job? = null
    private var radioVersion = -1L
    private var radioRetryAt = 0L
    private var prefetchJob: Job? = null
    private var prefetchedToken: MixPrepareToken? = null
    private var headScannedToken: MixPrepareToken? = null
    private var prepareRetryAt = 0L
    private var prepareJob: Job? = null
    private var tailScanJob: Job? = null
    private var headScanJob: Job? = null
    private var localPcmJob: Job? = null
    private var preparedLocalPcm: LocalPcmHead? = null
    private var headScanUrl: String? = null
    private var probeJob: Job? = null
    private var paletteJob: Job? = null
    private var translateJob: Job? = null
    private var updateCheckJob: Job? = null
    private var updateDownloadJob: Job? = null
    private var activeUpdateCall: okhttp3.Call? = null
    private var lastDownloadedApk: java.io.File? = null
    private val _pendingInstallConfirmIntent = MutableStateFlow<android.content.Intent?>(null)
    val pendingInstallConfirmIntent: StateFlow<android.content.Intent?> = _pendingInstallConfirmIntent.asStateFlow()
    private val downloadJobs = HashMap<String, Job>()
    private val singles = linkedMapOf<String, TrackItem>()
    private val playSeq = AtomicLong(0L)
    private var activePlaySeq = 0L
    private var activePrepareToken: MixPrepareToken? = null
    private var activePlan: AutoMixPlan? = null
    private var preparedNextIdx: Int = -1
    private var preparedStream: ResolvedAudio? = null
    private var preparedLyrics: LyricsResponse? = null
    private var preparedLyricsBundle: LyricsBundle? = null
    private val lyricsPins = HashMap<String, LyricSourceId>()
    private var tailScanTrackKey: String? = null
    private var tailBeatAnalysis: BeatAnalysis? = null
    private var promotedToken: MixPrepareToken? = null
    private var localLikedYt: List<TrackItem> = emptyList()
    private var localLikedSp: List<TrackItem> = emptyList()
    private var localUnlikedIds: Set<String> = emptySet()

    companion object {
        internal fun mergeLikedTracks(
            remote: List<TrackItem>,
            local: List<TrackItem>,
            unlikedIds: Set<String>
        ): List<TrackItem> {
            val out = ArrayList<TrackItem>(local.size + remote.size)
            val seen = HashSet<String>()
            for (t in local) {
                if (t.id.isNotBlank() && t.id !in unlikedIds && seen.add(t.id)) out.add(t)
            }
            for (t in remote) {
                if (t.id.isNotBlank() && t.id !in unlikedIds && seen.add(t.id)) out.add(t)
            }
            return out
        }

        internal fun recordSearchQuery(
            entries: List<RecentSearchEntry>,
            query: String,
            limit: Int = 20
        ): List<RecentSearchEntry> {
            val q = query.trim()
            if (q.isEmpty()) return entries
            val filtered = entries.filterNot { it.track == null && it.query.equals(q, ignoreCase = true) }
            return (listOf(RecentSearchEntry(query = q)) + filtered).take(limit)
        }

        internal fun recordSearchTrack(
            entries: List<RecentSearchEntry>,
            track: TrackItem,
            limit: Int = 20
        ): List<RecentSearchEntry> {
            if (track.id.isBlank()) return entries
            val filtered = entries.filterNot { it.track?.id == track.id }
            return (listOf(RecentSearchEntry(track = track)) + filtered).take(limit)
        }

        internal fun removeSearchEntry(
            entries: List<RecentSearchEntry>,
            entry: RecentSearchEntry
        ): List<RecentSearchEntry> {
            val tid = entry.track?.id
            return if (!tid.isNullOrBlank()) {
                entries.filterNot { it.track?.id == tid }
            } else {
                val q = entry.query.trim()
                entries.filterNot { it.track == null && it.query.trim().equals(q, ignoreCase = true) }
            }
        }

        internal fun shouldTickAutoMixForMedia(activeMediaId: String?, currentTrackId: String?): Boolean =
            !activeMediaId.isNullOrBlank() && activeMediaId == currentTrackId
    }

    init {
        viewModelScope.launch {
            _ui.map { it.notice }.distinctUntilChanged().collectLatest { notice ->
                if (notice != null) {
                    delay(2_000)
                    _ui.update { if (it.notice === notice) it.copy(notice = null) else it }
                }
            }
        }
        viewModelScope.launch(kotlinx.coroutines.Dispatchers.IO) {
            runCatching {
                nct.reconcileCache()
                nct.warmUp()
            }
        }
        restorePreferencesAndCaches()
        connectivity.registerDefaultNetworkCallback(radioNetworkCallback)
        connectController()
        startTicker()
        refreshDownloads()
        refreshAll()
        observeInstallCallbacks()
        scheduleInitialUpdateCheck()
    }

    private fun restorePreferencesAndCaches() {
        val savedPlatform = prefs.getString("catalog_platform", null)?.let { raw ->
            runCatching { PlatformMode.valueOf(raw) }.getOrNull()
        }
        val savedSpotifyFilter = prefs.getString("selected_spotify_filter", null)?.takeIf { it.isNotBlank() }
        if (savedPlatform != null || savedSpotifyFilter != null) {
            _ui.update { st ->
                val plat = savedPlatform ?: st.platform
                st.copy(
                    platform = plat,
                    selectedSpotifyFilter = savedSpotifyFilter ?: st.selectedSpotifyFilter,
                    artworkPalette = basePaletteFor(plat, st.settings.themePreset)
                )
            }
        }
        val ytmCookie = prefs.getString("ytm_cookie", null)?.takeIf { it.isNotBlank() }
        val spDc = prefs.getString("spotify_sp_dc", null)?.takeIf { it.isNotBlank() }
        ytm.cookie = ytmCookie
        spotify.spDc = spDc

        prefs.getString("device_playlists", null)?.let { saved ->
            runCatching { cacheJson.decodeFromString<List<CollectionDetail>>(saved) }.onSuccess { lists ->
                _ui.update { it.copy(devicePlaylists = lists) }
            }
        }
        AudioPcmAnalyzer.initialize(getApplication()) {
            AutoMixDeckBridge.isMixing() || AutoMixDeckBridge.isActiveDeckLowWater()
        }
        val loadedSettings = AppSettings.load(prefs)
        AudioPcmAnalyzer.setAdvancedVocalEnabled(loadedSettings.advancedVocalProtection)
        AudioFxBridge.apply(loadedSettings)
        AutoMixDeckBridge.configureHeadroom(loadedSettings)

        val recentYt = prefs.getString("recent_entries_yt", null)?.let {
            runCatching { cacheJson.decodeFromString<List<RecentSearchEntry>>(it) }.getOrNull()
        } ?: prefs.getString("recent_yt", "")
            ?.split("\n")?.map { it.trim() }?.filter { it.isNotEmpty() }
            ?.map { RecentSearchEntry(query = it) }.orEmpty()

        val recentSp = prefs.getString("recent_entries_sp", null)?.let {
            runCatching { cacheJson.decodeFromString<List<RecentSearchEntry>>(it) }.getOrNull()
        } ?: prefs.getString("recent_sp", "")
            ?.split("\n")?.map { it.trim() }?.filter { it.isNotEmpty() }
            ?.map { RecentSearchEntry(query = it) }.orEmpty()

        val cachedYtmHome = prefs.getString("cache_ytm_home", null)?.let {
            runCatching { cacheJson.decodeFromString<YtmHomeResponse>(it) }.getOrNull()
        } ?: YtmHomeResponse()
        val cachedSpHome = prefs.getString("cache_sp_home", null)?.let {
            runCatching { cacheJson.decodeFromString<SpotifyHomeResponse>(it) }.getOrNull()
        } ?: SpotifyHomeResponse()
        val cachedYtmLib = prefs.getString("cache_ytm_lib", null)?.let {
            runCatching { cacheJson.decodeFromString<YtmLibraryResponse>(it) }.getOrNull()
        } ?: YtmLibraryResponse()
        val cachedSpLib = prefs.getString("cache_sp_lib", null)?.let {
            runCatching { cacheJson.decodeFromString<SpotifyLibraryResponse>(it) }.getOrNull()
        } ?: SpotifyLibraryResponse()

        localLikedYt = prefs.getString("local_liked_yt", null)?.let {
            runCatching { cacheJson.decodeFromString<List<TrackItem>>(it) }.getOrNull()
        }.orEmpty()
        localLikedSp = prefs.getString("local_liked_sp", null)?.let {
            runCatching { cacheJson.decodeFromString<List<TrackItem>>(it) }.getOrNull()
        }.orEmpty()
        localUnlikedIds = prefs.getString("local_unliked_ids", "")
            ?.split("\n")?.map { it.trim() }?.filter { it.isNotEmpty() }?.toSet().orEmpty()

        val mergedYtmLiked = mergeLikedTracks(cachedYtmLib.liked, localLikedYt, localUnlikedIds)
        val mergedYtmLib = cachedYtmLib.copy(liked = mergedYtmLiked)
        val mergedSpLiked = mergeLikedTracks(cachedSpLib.likedTracks, localLikedSp, localUnlikedIds)
        val mergedSpLib = cachedSpLib.copy(
            likedTracks = mergedSpLiked,
            likedTotal = maxOf(cachedSpLib.likedTotal, mergedSpLiked.size)
        )
        val initialLikedIds = (mergedYtmLib.liked.map { it.id } + mergedSpLib.likedTracks.map { it.id }).toSet()

        _ui.update {
            it.copy(
                settings = loadedSettings,
                lastUpdateCheckMs = prefs.getLong("last_update_check_ms", 0L),
                artworkPalette = basePaletteFor(PlatformMode.YOUTUBE, loadedSettings.themePreset),
                ytmSignedIn = ytm.isSignedIn,
                spotifySignedIn = spotify.isSignedIn,
                recentSearchEntriesYt = recentYt,
                recentSearchEntriesSp = recentSp,
                ytmHome = cachedYtmHome,
                spotifyHome = cachedSpHome,
                ytmLibrary = mergedYtmLib,
                spotifyLibrary = mergedSpLib,
                likedIds = initialLikedIds
            )
        }
    }

    private fun connectController() {
        val ctx = getApplication<Application>()
        AutoMixDeckBridge.setOnPrimaryEnded { ended ->
            viewModelScope.launch {
                val st = _ui.value
                if (com.ytmrs.lossless.BuildConfig.DEBUG) android.util.Log.d("MixQueue",
                    "ended index=" + st.queueIndex + " version=" + st.queueVersion + " handled=" + handledEndVersion +
                        " primary=" + (ended === AutoMixDeckBridge.currentPrimary()) + " sameItem=" +
                        (ended.currentMediaItem?.mediaId == st.currentTrack?.id) + " mixing=" + AutoMixDeckBridge.isMixing())
                if (ended !== AutoMixDeckBridge.currentPrimary() || ended.playbackState != Player.STATE_ENDED ||
                    st.isResolving || ended.currentMediaItem?.mediaId != st.currentTrack?.id) return@launch
                if (AutoMixDeckBridge.isMixing()) tickAutoMixCoordinator(st, ended.currentPosition, st.durationMs)
                else dispatchTrackEnded()
            }
        }
        AutoMixDeckBridge.setQueueNavigation { forward ->
            if (forward) nextTrack() else prevTrack()
        }
        viewModelScope.launch {
            _ui.map {
                if (it.podcastActiveEpisode != null) Triple(it.podcastQueue.size + 1, 0, QueueRepeat.TRACK) to (it.positionMs > 3_000L)
                else Triple(it.queue.size, it.queueIndex, it.repeat) to (it.positionMs > 3_000L)
            }
                .distinctUntilChanged()
                .collect { (qInfo, pastThreeSec) ->
                    val (size, idx, rep) = qInfo
                    val hasNext = size > 0 && (idx < size - 1 || (rep == QueueRepeat.PLAYLIST && size > 1))
                    val hasPrev = size > 0 && (idx > 0 || pastThreeSec)
                    AutoMixDeckBridge.updateQueueCapabilities(hasNext, hasPrev)
                }
        }
        AutoMixDeckBridge.setOnMixInterrupted {
            viewModelScope.launch { cancelMixState() }
        }
        val token = SessionToken(ctx, ComponentName(ctx, PlaybackService::class.java))
        val future = MediaController.Builder(ctx, token).buildAsync()
        future.addListener(
            {
                runCatching { future.get() }.onSuccess { mc ->
                    controller = mc
                    // Defensive guard: if a leftover MediaSessionService somehow survived a task kill
                    // while the fresh UI has no active track, stop it immediately so audio is never orphaned.
                    if (_ui.value.currentTrack == null && (mc.isPlaying || mc.playWhenReady || mc.mediaItemCount > 0)) {
                        mc.playWhenReady = false
                        mc.stop()
                        mc.clearMediaItems()
                    }
                    mc.setPlaybackSpeed(_ui.value.settings.playbackSpeed)
                    mc.addListener(object : Player.Listener {
                        override fun onIsPlayingChanged(isPlaying: Boolean) {
                            if (isPlaying) handledEndVersion = -1L
                            if (_ui.value.isResolving && isPlaying) return
                            _ui.update { it.copy(isPlaying = isPlaying) }
                        }

                        override fun onPlaybackStateChanged(playbackState: Int) {
                            if (_ui.value.isResolving) return
                            val pod = _ui.value.podcastActiveEpisode
                            if (pod != null && mc.currentMediaItem?.mediaId == "pod:" + pod.id) {
                                _ui.update { it.copy(isBuffering = playbackState == Player.STATE_BUFFERING) }
                                if (playbackState == Player.STATE_ENDED && mc.playbackState == Player.STATE_ENDED) {
                                    prefs.edit().remove("podcastResume:" + pod.id).apply()
                                    if (clipEndMs != null || _ui.value.sleepAfterCurrentTrack) {
                                        clipEndMs = null
                                        mc.pause()
                                        _ui.update { it.copy(sleepAfterCurrentTrack = false) }
                                    } else nextTrack(true)
                                }
                                return
                            }
                            if (playbackState == Player.STATE_ENDED &&
                                (mc.playbackState != Player.STATE_ENDED || mc.currentMediaItem?.mediaId != _ui.value.currentTrack?.id)) return
                            if (playbackState == Player.STATE_ENDED && AutoMixDeckBridge.isMixing()) {
                                tickAutoMixCoordinator(_ui.value, controller?.currentPosition ?: 0L, _ui.value.durationMs)
                                return
                            }
                            val buffering = playbackState == Player.STATE_BUFFERING
                            val dur = mc.duration.takeIf { it > 0L }
                            _ui.update { st ->
                                st.copy(
                                    isBuffering = buffering,
                                    durationMs = dur ?: st.durationMs
                                )
                            }
                            if (playbackState == Player.STATE_READY) finishSeekMeasurement(mc)
                            if (playbackState == Player.STATE_ENDED) {
                                dispatchTrackEnded()
                            }
                        }

                        override fun onPositionDiscontinuity(
                            oldPosition: Player.PositionInfo,
                            newPosition: Player.PositionInfo,
                            reason: Int
                        ) {
                            if (reason == Player.DISCONTINUITY_REASON_SEEK && oldPosition.mediaItem == newPosition.mediaItem) {
                                if (AutoMixDeckBridge.isMixing()) cancelMixState()
                                val st = _ui.value
                                val dur = mc.duration.takeIf { it > 0 } ?: st.durationMs
                                if (manualSeek?.first != st.queueVersion) {
                                    markSeekOutro(st.queueVersion, newPosition.positionMs, dur)
                                }
                                if (mc.playbackState == Player.STATE_READY) finishSeekMeasurement(mc)
                            }
                        }

                        override fun onPlayerError(error: PlaybackException) {
                            val st = _ui.value
                            if (st.podcastActiveEpisode != null && mc.currentMediaItem?.mediaId == "pod:" + st.podcastActiveEpisode.id) {
                                _ui.update { it.copy(isResolving = false, isPlaying = false, isBuffering = false) }
                                showToast("Không phát được tập này. Kiểm tra nguồn hoặc bản tải.")
                                return
                            }
                            if (mc.currentMediaItem?.mediaId != st.currentTrack?.id || st.isResolving) return
                            manualSeek = null
                            losslessResolver.clearCache()
                            if (error.errorCode == PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS &&
                                retriedStreamVersion != st.queueVersion && st.activeAudio?.isLocal == false && mc.playWhenReady) {
                                retriedStreamVersion = st.queueVersion
                                playCurrent(sourceOverride = st.activeSourceOverride, seekToMsOnReady = mc.currentPosition.coerceAtLeast(0L))
                                return
                            }
                            cancelMixState()
                            _ui.update {
                                it.copy(
                                    isBuffering = false,
                                    isResolving = false,
                                    error = "Lỗi phát nhạc: ${error.localizedMessage ?: "không phát được luồng này"}"
                                )
                            }
                        }
                    })
                    controllerReady.complete(mc)
                }
            },
            MoreExecutors.directExecutor()
        )
    }

    @OptIn(UnstableApi::class)
    private fun startTicker() {
        viewModelScope.launch {
            while (isActive) {
                val st = _ui.value
                flowStore.observe(st)
                refreshStage(st)
                val mc = controller
                val tickMs = when {
                    clipEndMs != null -> 30L
                    AutoMixDeckBridge.isMixing() -> 25L
                    st.mixState == MixLifecycleState.READY && st.durationMs - st.positionMs <= 12_000L -> 15L
                    else -> 250L
                }
                if (mc != null && !st.isResolving) {
                    val active = AutoMixDeckBridge.currentPrimary() ?: mc
                    val mediaMatches = shouldTickAutoMixForMedia(active.currentMediaItem?.mediaId, st.currentTrack?.id)
                    if (st.podcastActiveEpisode != null && mc.currentMediaItem?.mediaId == "pod:" + st.podcastActiveEpisode.id) {
                        val pos = mc.currentPosition.coerceAtLeast(0L)
                        if (mc.isPlaying && kotlin.math.abs(pos - lastPodcastSave) >= 5000) {
                            lastPodcastSave = pos
                            prefs.edit().putLong("podcastResume:" + st.podcastActiveEpisode.id, pos).apply()
                        }
                        clipEndMs?.let { end ->
                            if (pos >= end) { clipEndMs = null; mc.pause(); mc.seekTo(end) }
                        }
                        _ui.update { it.copy(positionMs = pos, durationMs = mc.duration.takeIf { d -> d > 0 } ?: it.durationMs,
                            podcastTranscriptOffsetSec = alignment.offsetAt(pos / 1000.0)) }
                    } else if (mediaMatches) {
                        val pos = active.currentPosition.coerceAtLeast(0L)
                        val playerDur = active.duration.takeIf { it > 0L }
                        if (manualSeek != null && active.playbackState == Player.STATE_READY) finishSeekMeasurement(active)

                        // A-B Loop enforcement
                        val abA = st.abLoopStartMs
                        val abB = st.abLoopEndMs
                        if (abA != null && abB != null && abB > abA + 500L && pos >= abB && active.isPlaying) {
                            mc.seekTo(abA)
                        }

                        val fallbackDur = st.currentTrack?.effectiveDurationSec?.toLong()?.times(1000L) ?: 0L
                        val dur = playerDur ?: st.durationMs.takeIf { it > 0L } ?: fallbackDur
                        _ui.update { cur ->
                            cur.copy(
                                positionMs = if (dur > 0L) pos.coerceIn(0L, dur) else pos,
                                durationMs = dur
                            )
                        }

                        if (active.playbackState == Player.STATE_ENDED && active.playWhenReady &&
                            !AutoMixDeckBridge.isMixing()
                        ) dispatchTrackEnded()
                        if (active.isPlaying || (awaitingRadioAtEnd && active.playWhenReady)) extendRadioQueue()
                        tickAutoMixCoordinator(_ui.value, pos, dur)
                        if (com.ytmrs.lossless.BuildConfig.DEBUG && _ui.value.settings.sharedPcmMixer) {
                            AutoMixDeckBridge.pollTraceEvents()
                        }
                    } else if (AutoMixDeckBridge.isMixing()) {
                        tickAutoMixCoordinator(st, 0L, st.durationMs)
                    }
                }

                // Sleep timer countdown
                if (st.sleepTimerRemainingMs > 0L) {
                    val nextRem = (st.sleepTimerRemainingMs - tickMs).coerceAtLeast(0L)
                    if (nextRem == 0L) {
                        cancelMixState()
                        controller?.pause()
                        _ui.update { it.copy(sleepTimerRemainingMs = 0L, isPlaying = false) }
                    } else {
                        _ui.update { it.copy(sleepTimerRemainingMs = nextRem) }
                    }
                }
                delay(tickMs)
            }
        }
    }

    @OptIn(UnstableApi::class)
    private fun tickAutoMixCoordinator(st: AppUiState, posMs: Long, durMs: Long) {
        if (AutoMixDeckBridge.isMixing()) {
            AutoMixDeckBridge.tickMix(
                baseSpeed = st.settings.playbackSpeed,
                onProgress = { p ->
                    _ui.update { it.copy(mixState = MixLifecycleState.MIXING, mixProgress = p) }
                },
                onPromoteCompleted = { tok ->
                    promoteCompletedMix(tok)
                }
            )
            return
        }

        val curr = st.currentTrack ?: return
        val mode = st.settings.transitionMode
        if (st.repeatOne || st.sleepAfterCurrentTrack || !st.isPlaying || durMs <= 6_000L) {
            return
        }
        val remMs = (durMs - posMs).coerceAtLeast(0L)
        val pending = manualSeek
        if (pending != null && pending.first == st.queueVersion) {
            if (android.os.SystemClock.elapsedRealtime() - pending.third < 8_000L) return
            manualSeek = null
        }
        val seekIntoOutro = manualOutroVersion == st.queueVersion && remMs <= 12_000L
        if (seekIntoOutro && mode != TransitionMode.AUTOMIX) return

        val nextIdx = if (st.repeat == QueueRepeat.PLAYLIST && st.queueIndex == st.queue.lastIndex && st.queue.size > 1) 0 else st.queueIndex + 1
        val nextTrack = st.queue.getOrNull(nextIdx)?.takeIf { !st.shuffleEnabled }
        val sequentialAlbum = nextTrack != null && AutoMixPlanner.isSequentialAlbumPair(curr, nextTrack, st.shuffleEnabled)
        val tok = nextTrack?.let { MixPrepareToken(curr.id, it.id, st.queueVersion) }

        // Gate background prefetch + head decode until playback has settled and the active ring buffer
        // has healthy headroom above realtime consumption, preventing decoder/ONNX CPU starvation post-handoff.
        val deckHealthy = AutoMixDeckBridge.isActiveDeckHealthyForBackgroundWork()
        val settled = posMs >= 12_000L || (durMs <= 45_000L && posMs >= 4_000L)
        val inUrlPrefetchWindow = deckHealthy && posMs >= 3_000L
        val inHeadScanWindow = mode == TransitionMode.AUTOMIX && !sequentialAlbum &&
            deckHealthy && settled && remMs <= 45_000L && remMs > AutoMixPlanner.PREPARE_LEAD_MS
        if (nextTrack != null && tok != null && (inUrlPrefetchWindow && prefetchedToken != tok || inHeadScanWindow && headScannedToken != tok)) {
            val needHeadScan = inHeadScanWindow && headScannedToken != tok
            if (inUrlPrefetchWindow) prefetchedToken = tok
            if (needHeadScan) headScannedToken = tok
            prefetchJob?.cancel()
            prefetchJob = viewModelScope.launch {
                val resolved = runCatching { losslessResolver.resolve(nextTrack, st.settings) }.getOrNull()
                if (needHeadScan && _ui.value.queueVersion == tok.queueVersion) {
                    resolved?.selected?.let { scanUpcomingHead(it, st.settings.onnxRhythmAnalysis) }
                }
            }
        }
        if (mode == TransitionMode.OFF) {
            return
        }

        // Tail PCM scan (~30s before end) off main & UI threads once active ring has headroom.
        val tailKey = st.activeAudio?.url?.takeIf { it.isNotBlank() } ?: curr.id
        if (deckHealthy && remMs <= 30_000L && tailScanTrackKey != tailKey) {
            tailScanTrackKey = tailKey
            val stream = st.activeAudio
            if (stream != null && !stream.isHls) {
                tailScanJob?.cancel()
                tailScanJob = viewModelScope.launch {
                    val scanned = AudioPcmAnalyzer.analyzeTail(tailKey, stream.url, durMs, stream.isHls,
                        st.settings.onnxRhythmAnalysis) { legacy ->
                        if (tailScanTrackKey == tailKey) tailBeatAnalysis = legacy
                    }
                    if (tailScanTrackKey == tailKey) {
                        tailBeatAnalysis = scanned
                    }
                }
            }
        }

        if (nextTrack == null || tok == null) return
        if (sequentialAlbum && mode == TransitionMode.AUTOMIX) return
        if (remMs <= AutoMixPlanner.PREPARE_LEAD_MS && activePrepareToken != tok && android.os.SystemClock.elapsedRealtime() >= prepareRetryAt && st.abLoopStartMs == null) {
            prepareUpcomingTrackB(tok, nextIdx, nextTrack, st)
        }

        // Keep the outgoing level until deck B is genuinely ready.
        if (activePrepareToken == tok && AutoMixDeckBridge.isStandbyReadyFor(tok)) {
            val headKey = preparedStream?.url ?: nextTrack.id
            val headBeat = AudioPcmAnalyzer.cachedHead(headKey, st.settings.onnxRhythmAnalysis)
            val allowBeatSync = st.settings.sharedPcmMixer || st.settings.experimentalDualClockBeatMix
            val proposed = AutoMixPlanner.planAutoMix(
                mode = mode,
                crossfadeSecs = st.settings.crossfadeDurationSec,
                repeatOne = st.repeatOne,
                sequentialAlbum = AutoMixPlanner.isSequentialAlbumPair(curr, nextTrack, st.shuffleEnabled),
                tailA = tailBeatAnalysis,
                headB = headBeat,
                remainingAMs = durMs,
                allowBeatSync = allowBeatSync
            )
            val beat = tailBeatAnalysis
            val edit = preparedEdit?.takeIf { mode == TransitionMode.AUTOMIX }
            val scheduled = if (edit != null) {
                edit.toPlan(proposed, 16000, 8000)
            } else if (proposed.kind == MixPlanKind.BEAT_MATCH && beat != null && beat.beatPeriodMs > 0) {
                val firstBeat = beat.sliceStartMs + beat.beatPhaseMs
                val nominalStart = durMs - proposed.blendMs
                val phase = Math.floorMod(nominalStart - firstBeat, beat.beatPeriodMs.toLong())
                proposed.copy(blendMs = (proposed.blendMs + phase).coerceAtMost(durMs).toInt())
            } else proposed
            val plan = if (seekIntoOutro) {
                AutoMixPlanner.fitAfterSeek(scheduled, remMs - (beat?.trailingSilenceMs ?: 0))
            } else scheduled
            if (!AutoMixDeckBridge.alignStandbyCue(tok, plan.entrySkipMs.toLong())) return
            activePlan = plan
            // Prime as soon as the cue is aligned. The standby sink caps its
            // ring at the preroll target and remains silent until handoff.
            if (st.settings.sharedPcmMixer && plan.blendMs > 0) {
                AutoMixDeckBridge.prerollStandbyPcm(tok, plan.entrySkipMs.toLong())
            }
            if (plan.blendMs > 0 && remMs <= plan.blendMs.toLong() + 1800L) {
                if (mode == TransitionMode.AUTOMIX && tailBeatAnalysis == null && tailScanJob?.isActive == true && remMs > 5500L) {
                    return
                }
                val (outTrim, inTrim) = AutoMixPlanner.loudnessMatchTrims(tailBeatAnalysis?.endRmsDb, headBeat?.startRmsDb)
                val techProfile = AutoMixPlanner.profileFor(plan, tailBeatAnalysis, headBeat)
                val vocalDuckDb = if (edit != null && edit.vocalDuckDb < -0.1f) edit.vocalDuckDb
                    else if (st.settings.advancedVocalProtection) techProfile.vocalDuckDb else 0f
                val targetActivePosUs = (durMs - (tailBeatAnalysis?.trailingSilenceMs ?: 0) - plan.blendMs).coerceAtLeast(0L) * 1000L
                val useSharedEngine = st.settings.sharedPcmMixer && remMs <= plan.blendMs.toLong() + 1200L &&
                    AutoMixDeckBridge.beginSharedMix(
                        token = tok,
                        plan = plan,
                        leadMs = (remMs - plan.blendMs).coerceAtLeast(0L),
                        bassSwap = edit?.bassSwap ?: (techProfile.bassSwap || plan.matched || plan.kind == MixPlanKind.CROSSFADE),
                        filterSweep = edit?.filterSweep ?: (techProfile.filterSweep || plan.kind == MixPlanKind.PHRASE_MIX),
                        vocalDuckDb = vocalDuckDb,
                        outgoingTrimGain = outTrim,
                        incomingTrimGain = inTrim,
                        targetActivePosUs = targetActivePosUs,
                        timeline = if (edit == null && plan.kind == MixPlanKind.PHRASE_MIX) {
                            AutoMixStrategies.buildStrategyTimeline(
                                strategy = DjStrategy.PHRASE_BLEND,
                                tailA = tailBeatAnalysis,
                                headB = headBeat,
                                blendMsHint = plan.blendMs,
                                entrySkipMs = plan.entrySkipMs,
                                tempoRatio = plan.initialTempoRatio,
                                fixedDurationMs = plan.blendMs
                            ).takeIf { it.eligible }
                        } else null,
                        echoOut = edit?.echoOut ?: techProfile.echoOut
                    )
                val local = preparedLocalPcm
                val sharedLocal = !st.settings.sharedPcmMixer && local != null && st.settings.experimentalLocalPcmMixer &&
                    st.settings.playbackSpeed == 1f && !plan.matched && remMs >= plan.blendMs + 350L &&
                    AutoMixDeckBridge.beginLocalPcmMix(tok, plan, local, durMs)
                val started = useSharedEngine || sharedLocal ||
                    (!st.settings.sharedPcmMixer && remMs <= plan.blendMs && AutoMixDeckBridge.beginMix(tok, plan, st.settings.playbackSpeed))
                if (started) {
                    if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                        val gate = AutoMixPlanner.beatEligibility(tailBeatAnalysis, headBeat)
                        val (outRate, underruns) = AutoMixDeckBridge.mixerDiagnostics()
                        android.util.Log.d("MixPlanner", org.json.JSONObject()
                            .put("revision", tok.queueVersion)
                            .put("strategy", plan.kind.name)
                            .put("sharedMixerEngine", useSharedEngine)
                            .put("sharedPcm", useSharedEngine || sharedLocal)
                            .put("sharedRate", outRate)
                            .put("sharedUnderruns", underruns)
                            .put("beatEligible", gate.eligible)
                            .put("dualClockBeatEnabled", st.settings.experimentalDualClockBeatMix)
                            .put("fixedFadeRejection", AutoMixPlanner.fixedFadeRejection(tailBeatAnalysis, headBeat))
                            .put("outgoingRmsDb", tailBeatAnalysis?.endRmsDb)
                            .put("incomingRmsDb", headBeat?.startRmsDb)
                            .put("naturalFadeMs", tailBeatAnalysis?.naturalFadeMs)
                            .put("pitchLockedRatio", plan.initialTempoRatio)
                            .put("missingAnalysis", gate.missingAnalysis)
                            .put("missingTempo", gate.missingTempo)
                            .put("weakTailGrid", gate.weakOutgoingGrid)
                            .put("weakHeadGrid", gate.weakIncomingGrid)
                            .put("outsideStretchLimit", gate.stretchOutsideLimit)
                            .put("tonalConflict", gate.tonalConflict)
                            .put("unstableTempo", gate.unstableTempo)
                            .put("tailConfidence", tailBeatAnalysis?.confidence)
                            .put("headConfidence", headBeat?.confidence)
                            .put("cueMs", plan.entrySkipMs)
                            .put("overlapMs", plan.blendMs).toString())
                    }
                    _ui.update { cur ->
                        cur.copy(
                            mixState = MixLifecycleState.MIXING,
                            mixProgress = 0.001f,
                            mixBpm = plan.effectiveBBpm ?: tailBeatAnalysis?.bpm,
                            mixIncomingTrack = nextTrack,
                            previousTrackPalette = cur.artworkPalette
                        )
                    }
                }
            }
        }
    }

    @OptIn(UnstableApi::class)
    private fun scanUpcomingHead(stream: ResolvedAudio, learned: Boolean) {
        if (stream.isHls || AudioPcmAnalyzer.hasHeadAnalysis(stream.url, learned) ||
            (headScanUrl == stream.url && headScanJob?.isActive == true)
        ) return
        headScanJob?.cancel()
        headScanUrl = stream.url
        headScanJob = viewModelScope.launch {
            AudioPcmAnalyzer.analyzeHead(stream.url, stream.url, isHls = false, learned = learned)
        }
    }

    private fun prepareUpcomingTrackB(
        tok: MixPrepareToken,
        nextIdx: Int,
        nextTrack: TrackItem,
        st: AppUiState
    ) {
        prepareJob?.cancel()
        activePrepareToken = tok
        preparedNextIdx = nextIdx
        preparedStream = null
        preparedLyrics = null
        preparedLyricsBundle = null
        preparedLocalPcm = null
        localPcmJob?.cancel()
        promotedToken = null
        _ui.update { it.copy(mixState = MixLifecycleState.PREPARING) }

        prepareRetryAt = android.os.SystemClock.elapsedRealtime() + 15_000L
        prepareJob = viewModelScope.launch {
            prefetchJob?.join()
            val lyricsDeferred = launch {
                runCatching {
                    lyricsEngine.fetchAll(nextTrack, st.settings, lyricsPins[nextTrack.id])
                }.onSuccess { bundle ->
                    if (activePrepareToken == tok && _ui.value.queueVersion == tok.queueVersion) {
                        preparedLyricsBundle = bundle
                        preparedLyrics = bundle.selected
                    }
                }
            }
            val resolved = runCatching { losslessResolver.resolve(nextTrack, st.settings, AudioSourceId.AUTO) }.getOrNull()
            if (resolved == null || activePrepareToken != tok || _ui.value.queueVersion != tok.queueVersion) {
                lyricsDeferred.cancel()
                if (activePrepareToken == tok) {
                    activePrepareToken = null
                    _ui.update { it.copy(mixState = MixLifecycleState.IDLE) }
                }
                return@launch
            }
            val stream = resolved.selected
            preparedEdit = if (st.activeAudio?.isLocal == true && stream.isLocal) {
                val a = Uri.parse(st.activeAudio.url).path?.let { java.io.File(it) }
                val b = Uri.parse(stream.url).path?.let { java.io.File(it) }
                if (a != null && b != null) readStudioEdit(studioKey(a, b)) else null
            } else null
            preparedStream = stream
            if (!st.settings.sharedPcmMixer && st.settings.experimentalLocalPcmMixer && st.settings.protectMixHeadroom &&
                st.activeAudio?.isLocal == true && stream.isLocal
            ) {
                localPcmJob = viewModelScope.launch {
                    val pcm = AudioPcmAnalyzer.prepareLocalPcmHead(stream.url)
                    if (activePrepareToken == tok && _ui.value.queueVersion == tok.queueVersion) preparedLocalPcm = pcm
                }
            }
            val headBeat = if (st.settings.transitionMode == TransitionMode.AUTOMIX) {
                scanUpcomingHead(stream, st.settings.onnxRhythmAnalysis)
                AudioPcmAnalyzer.cachedHead(stream.url, st.settings.onnxRhythmAnalysis)
            } else null

            val planHint = AutoMixPlanner.planAutoMix(
                mode = st.settings.transitionMode,
                crossfadeSecs = st.settings.crossfadeDurationSec,
                repeatOne = _ui.value.repeatOne,
                sequentialAlbum = false,
                tailA = tailBeatAnalysis,
                headB = headBeat,
                remainingAMs = 16_000L,
                allowBeatSync = st.settings.sharedPcmMixer || st.settings.experimentalDualClockBeatMix
            )
            val meta = MediaMetadata.Builder()
                .setTitle(nextTrack.title)
                .setArtist(nextTrack.artist)
                .setAlbumTitle(nextTrack.album)
                .setArtworkUri(YtmEngine.upscaleThumb(nextTrack.thumb, 720)?.let(Uri::parse))
                .build()
            val itemBuilder = MediaItem.Builder()
                .setUri(stream.url)
                .setMediaId(nextTrack.id)
                .setMediaMetadata(meta)
            if (stream.isHls) itemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)

            AutoMixDeckBridge.prepareStandby(
                token = tok,
                item = itemBuilder.build(),
                seekMs = planHint.entrySkipMs.toLong(),
                onReady = {
                    if (activePrepareToken == tok && _ui.value.queueVersion == tok.queueVersion &&
                        _ui.value.mixState == MixLifecycleState.PREPARING
                    ) {
                        _ui.update { it.copy(mixState = MixLifecycleState.READY) }
                    }
                },
                onFailed = {
                    if (activePrepareToken == tok) {
                        activePrepareToken = null
                        _ui.update { it.copy(mixState = MixLifecycleState.IDLE) }
                    }
                }
            )
        }
    }

    private fun promoteCompletedMix(tok: MixPrepareToken) {
        if (promotedToken == tok) return
        val st = _ui.value
        val nextTrack = st.queue.getOrNull(preparedNextIdx)
        val stream = preparedStream
        if (st.queueVersion != tok.queueVersion || nextTrack == null || nextTrack.id != tok.toId || stream == null) {
            cancelMixState()
            return
        }
        promotedToken = tok
        val newDur = stream.durationMs.takeIf { it > 0L } ?: (nextTrack.effectiveDurationSec.toLong() * 1000L)
        val bundle = preparedLyricsBundle
        val lyr = preparedLyrics ?: bundle?.selected ?: LyricsResponse()
        activePrepareToken = null
        activePlan = null
        preparedStream = null
        preparedLyrics = null
        preparedLyricsBundle = null
        tailScanTrackKey = null
        tailBeatAnalysis = null
        preparedLocalPcm = null

        _ui.update { cur ->
            val promotedPos = AutoMixDeckBridge.currentPrimary()
                ?.takeIf { shouldTickAutoMixForMedia(it.currentMediaItem?.mediaId, nextTrack.id) }
                ?.currentPosition?.coerceAtLeast(0L)
                ?: 0L
            cur.copy(
                queueIndex = preparedNextIdx,
                queueVersion = cur.queueVersion + 1L,
                isPlaying = true,
                isResolving = false,
                isBuffering = false,
                durationMs = newDur,
                positionMs = promotedPos,
                activeAudio = stream,
                qualityBadge = stream.qualityBadge(),
                sourceLabel = stream.sourceLabel,
                lyrics = lyr,
                availableLyrics = bundle?.available.orEmpty(),
                pinnedLyricsSource = lyricsPins[nextTrack.id],
                mixState = MixLifecycleState.COMPLETED,
                mixProgress = null,
                mixBpm = null,
                mixIncomingTrack = null,
                previousTrackPalette = null
            )
        }
        refreshArtworkPalette(nextTrack.thumb)
        if (lyr.lines.isEmpty() && lyr.plain.isNullOrBlank()) {
            viewModelScope.launch {
                runCatching {
                    lyricsEngine.fetchAll(nextTrack, _ui.value.settings, lyricsPins[nextTrack.id])
                }.onSuccess { fetchedBundle ->
                    if (_ui.value.currentTrack?.id == nextTrack.id) {
                        _ui.update {
                            it.copy(
                                lyrics = fetchedBundle.selected,
                                availableLyrics = fetchedBundle.available,
                                pinnedLyricsSource = lyricsPins[nextTrack.id]
                            )
                        }
                        applyTranslationIfNeeded(nextTrack.id, fetchedBundle.selected, _ui.value.settings.lyricsTranslateLang)
                    }
                }
            }
        } else {
            applyTranslationIfNeeded(nextTrack.id, lyr, _ui.value.settings.lyricsTranslateLang)
        }
        _ui.update { if (it.mixState == MixLifecycleState.COMPLETED) it.copy(mixState = MixLifecycleState.IDLE) else it }
    }

    @OptIn(UnstableApi::class)
    fun cancelMixState() {
        prefetchJob?.cancel()
        prefetchedToken = null
        headScannedToken = null
        preparedEdit = null
        prepareRetryAt = 0L
        prepareJob?.cancel()
        tailScanJob?.cancel()
        headScanJob?.cancel()
        headScanUrl = null
        localPcmJob?.cancel()
        preparedLocalPcm = null
        activePrepareToken = null
        activePlan = null
        preparedNextIdx = -1
        preparedStream = null
        preparedLyrics = null
        preparedLyricsBundle = null
        promotedToken = null
        AutoMixDeckBridge.cancelMix(_ui.value.settings.playbackSpeed)
        _ui.update {
            it.copy(
                mixState = if (it.isMixing) MixLifecycleState.CANCELLED else MixLifecycleState.IDLE,
                mixProgress = null,
                mixBpm = null,
                mixIncomingTrack = null,
                previousTrackPalette = null
            )
        }
        _ui.update { if (it.mixState == MixLifecycleState.CANCELLED) it.copy(mixState = MixLifecycleState.IDLE) else it }
    }

    fun setTransitionMode(mode: TransitionMode) {
        updateSettings { it.copy(transitionMode = mode) }
        if (mode == TransitionMode.OFF) {
            cancelMixState()
        }
    }

    fun toggleAutoMixFromUpNext() {
        val nextMode = if (_ui.value.settings.transitionMode == TransitionMode.AUTOMIX) {
            TransitionMode.OFF
        } else {
            TransitionMode.AUTOMIX
        }
        setTransitionMode(nextMode)
    }

    private fun dispatchTrackEnded() {
        val st = _ui.value
        if (handledEndVersion == st.queueVersion || st.currentTrack == null || st.isResolving) return
        handledEndVersion = st.queueVersion
        handleTrackEnded()
    }

    private fun handleTrackEnded() {
        val st = _ui.value
        if (st.sleepAfterCurrentTrack) {
            radioJob?.cancel()
            awaitingRadioAtEnd = false
            controller?.pause()
            _ui.update { it.copy(sleepAfterCurrentTrack = false, isPlaying = false, loadingRecommendations = false) }
            return
        }
        if (st.repeatOne) {
            controller?.seekTo(0L)
            controller?.play()
            return
        }
        if (st.queueIndex < st.queue.lastIndex || st.repeat == QueueRepeat.PLAYLIST) {
            nextTrack(afterEnd = true)
            return
        }
        _ui.update { it.copy(isPlaying = false) }
        awaitingRadioAtEnd = st.settings.autoplay
        if (radioJob?.isActive != true) {
            radioAttempts = 0
            radioRetryAt = 0L
        }
        extendRadioQueue()
    }

    private suspend fun recommendations(seed: TrackItem, queued: Set<String>): List<TrackItem> {
        val identity = LosslessMatching.norm(seed.title)
        val seedArtist = LosslessMatching.norm(seed.artist)
        val candidates = linkedMapOf<String, TrackItem>()
        fun add(tracks: List<TrackItem>) {
            for (track in tracks) {
                if (track.id.isBlank() || track.title.isBlank() || track.id in queued) continue
                if (LosslessMatching.norm(track.title) == identity && LosslessMatching.norm(track.artist) == seedArtist) continue
                candidates.putIfAbsent(track.id, track)
                if (candidates.size == 50) return
            }
        }
        suspend fun <T> request(action: suspend () -> T): T? = try {
            action()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        if (seed.isSpotify) {
            add(request { spotify.similarMix(seed) }.orEmpty())
        } else {
            val videoId = seed.id.removePrefix("yt:").takeIf { it.matches(Regex("[A-Za-z0-9_-]{11}")) }
                ?: request { ytm.search(seed.title + " " + seed.artist, songsOnly = true).tracks }
                    ?.firstOrNull {
                        LosslessMatching.norm(it.title) == identity && LosslessMatching.norm(it.artist) == seedArtist
                    }?.id
            if (videoId != null) add(request { ytm.radio(videoId) }.orEmpty())
            if (candidates.size < 8 && seed.artist.isNotBlank()) {
                val results = request { ytm.search(seed.artist, songsOnly = true) }
                add(results?.tracks.orEmpty())
                if (candidates.size < 8) {
                    val artistResults = request { ytm.search(seed.artist) }
                    add(artistResults?.tracks.orEmpty())
                    val artist = artistResults?.artists?.firstOrNull {
                        LosslessMatching.norm(it.title) == seedArtist && it.id.startsWith("UC")
                    }
                    if (artist != null) add(request { ytm.collection(artist.id, "artist", artist.title, artist.thumb).tracks }.orEmpty())
                }
                if (candidates.size < 8 && videoId == null) {
                    val radioSeed = candidates.values.firstOrNull {
                        LosslessMatching.norm(it.artist) == seedArtist ||
                            LosslessMatching.norm(it.title).startsWith("$seedArtist ")
                    }
                    if (radioSeed != null) add(request { ytm.radio(radioSeed.id) }.orEmpty())
                }
            }
        }
        return candidates.values.toList()
    }

    private fun extendRadioQueue() {
        val st = _ui.value
        val seed = st.currentTrack ?: return
        if (!st.settings.autoplay || st.sleepAfterCurrentTrack || st.repeat != QueueRepeat.OFF ||
            st.queueIndex < st.queue.lastIndex - (if (flowExclusions != null) 2 else 0)) return
        val daily = flowExclusions
        val time = android.os.SystemClock.elapsedRealtime()
        if (radioVersion != st.queueVersion) radioAttempts = 0
        if (radioVersion == st.queueVersion && (radioJob?.isActive == true || time < radioRetryAt || radioAttempts >= 4)) return
        radioJob?.cancel()
        radioVersion = st.queueVersion
        radioAttempts++
        _ui.update { it.copy(loadingRecommendations = true) }
        radioRetryAt = time + 30_000L
        radioJob = viewModelScope.launch {
            val queued = st.queue.mapTo(HashSet()) { it.id }
            val raw = recommendations(seed, queued)
            val results = if (daily == null) raw else {
                val mode = if (seed.isSpotify) PlatformMode.SPOTIFY else PlatformMode.YOUTUBE
                val taste = flowStore.read(mode)
                val excluded = daily + st.queue
                val batch = taste.continueRadio(raw, excluded, st.likedIds, queued.size)
                if (batch.size >= 6) batch else {
                    val terms = taste.queries(queued.size + radioAttempts, 0)
                    val extra = terms.getOrNull((radioAttempts - 1) % terms.size)
                        ?.let { flowSearch(mode, it).tracks }.orEmpty()
                    taste.continueRadio(raw + extra, excluded, st.likedIds, queued.size)
                }
            }
            val now = _ui.value
            if (isActive && radioVersion == st.queueVersion) _ui.update { it.copy(loadingRecommendations = false) }
            if (!isActive || now.queueVersion != st.queueVersion || !now.settings.autoplay || now.repeat != QueueRepeat.OFF ||
                now.sleepAfterCurrentTrack || now.currentTrack?.id != seed.id) return@launch
            val queuedIds = now.queue.mapTo(HashSet()) { it.id }
            val related = results.filter { it.id.isNotBlank() && it.title.isNotBlank() && queuedIds.add(it.id) }
            if (related.isEmpty()) {
                if (awaitingRadioAtEnd && radioAttempts >= 4) {
                    _ui.update { it.copy(notice = StatusNotice("Chưa tìm được bài tiếp theo. Kiểm tra kết nối hoặc chọn bài khác.")) }
                }
                return@launch
            }
            if (com.ytmrs.lossless.BuildConfig.DEBUG) android.util.Log.d("MixQueue",
                "radio_appended count=" + related.size + " whileResolving=" + now.isResolving + " positionMs=" + now.positionMs)
            if (suggestionsStart == null) suggestionsStart = now.queue.size
            if (awaitingRadioAtEnd && controller?.playWhenReady == true && controller?.playbackState == Player.STATE_ENDED) playQueue(now.queue + related, now.queue.size, keepSuggestions = true, afterEnd = true)
            else _ui.update { it.copy(queue = it.queue + related, queueVersion = it.queueVersion + 1L) }
        }
    }

    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        val prev = _ui.value.settings
        val next = transform(prev).clamped()
        AppSettings.save(prefs, next)
        AudioFxBridge.apply(next)
        AutoMixDeckBridge.configureHeadroom(next)
        if (prev.onnxRhythmAnalysis != next.onnxRhythmAnalysis) {
            tailScanJob?.cancel()
            tailScanTrackKey = null
            tailBeatAnalysis = null
            headScanJob?.cancel()
            headScanUrl = null
            prefetchJob?.cancel()
            prefetchedToken = null
        }
        if (prev.qualityMode != next.qualityMode || prev.pinnedSource != next.pinnedSource) {
            cancelMixState()
            prefetchJob?.cancel()
            prefetchedToken = null
        }
        if (prev.autoplay != next.autoplay) {
            radioJob?.cancel()
            radioVersion = -1L
            awaitingRadioAtEnd = false
            if (!next.autoplay) {
                suggestionsStart?.let { first ->
                    cancelMixState()
                    _ui.update { st -> st.copy(queue = st.queue.take(maxOf(first, st.queueIndex + 1)), queueVersion = st.queueVersion + 1L) }
                }
                suggestionsStart = null
            }
        }
        if (prev.playbackSpeed != next.playbackSpeed) {
            // Pending cues and overlap frames were computed for the old speed.
            cancelMixState()
            controller?.setPlaybackSpeed(next.playbackSpeed)
        }
        _ui.update { st ->
            val updatedPalette = if (prev.dynamicColor != next.dynamicColor || prev.themePreset != next.themePreset) {
                basePaletteFor(st.platform, next.themePreset)
            } else {
                st.artworkPalette
            }
            st.copy(settings = next, artworkPalette = updatedPalette,
                loadingRecommendations = next.autoplay && st.loadingRecommendations)
        }
        refreshStage(_ui.value)
        if (!prev.autoplay && next.autoplay && _ui.value.queue.size == 1) extendRadioQueue()
        if ((prev.dynamicColor != next.dynamicColor && next.dynamicColor) ||
            (prev.themePreset != next.themePreset && next.dynamicColor)
        ) {
            refreshArtworkPalette(_ui.value.currentTrack?.thumb)
        }
        if (prev.lyricsTranslateLang != next.lyricsTranslateLang) {
            applyTranslationIfNeeded(_ui.value.currentTrack?.id, _ui.value.lyrics, next.lyricsTranslateLang)
        }
        if (prev.audioTranscription != next.audioTranscription || prev.lyricsSourceOrder != next.lyricsSourceOrder || prev.disabledLyricsSources != next.disabledLyricsSources) {
            val track = _ui.value.currentTrack
            if (track != null) {
                viewModelScope.launch {
                    runCatching {
                        lyricsEngine.fetchAll(track, next, lyricsPins[track.id])
                    }.onSuccess { bundle ->
                        if (_ui.value.currentTrack?.id == track.id) {
                            _ui.update {
                                it.copy(
                                    lyrics = bundle.selected,
                                    availableLyrics = bundle.available,
                                    pinnedLyricsSource = lyricsPins[track.id]
                                )
                            }
                            applyTranslationIfNeeded(track.id, bundle.selected, _ui.value.settings.lyricsTranslateLang)
                        }
                    }
                }
            }
        }
    }

    fun selectLyricsSource(sourceId: LyricSourceId) {
        val st = _ui.value
        val track = st.currentTrack ?: return
        val enabled = st.settings.lyricsSourceOrder.filter { it !in st.settings.disabledLyricsSources }
        if (enabled.firstOrNull() == sourceId) {
            lyricsPins.remove(track.id)
        } else {
            lyricsPins[track.id] = sourceId
        }
        val existing = st.availableLyrics.firstOrNull { it.sourceId == sourceId }
        if (existing != null) {
            _ui.update { it.copy(lyrics = existing, pinnedLyricsSource = lyricsPins[track.id]) }
            applyTranslationIfNeeded(track.id, existing, st.settings.lyricsTranslateLang)
        } else {
            viewModelScope.launch {
                runCatching {
                    lyricsEngine.fetchAll(track, st.settings, lyricsPins[track.id])
                }.onSuccess { bundle ->
                    if (_ui.value.currentTrack?.id == track.id) {
                        _ui.update {
                            it.copy(
                                lyrics = bundle.selected,
                                availableLyrics = bundle.available,
                                pinnedLyricsSource = lyricsPins[track.id]
                            )
                        }
                        applyTranslationIfNeeded(track.id, bundle.selected, _ui.value.settings.lyricsTranslateLang)
                    }
                }
            }
        }
    }

    private fun refreshArtworkPalette(thumbUrl: String?) {
        val st = _ui.value
        paletteJob?.cancel()
        val resolvedUrl = YtmEngine.upscaleThumb(thumbUrl, 720)
        if (!st.settings.dynamicColor || resolvedUrl.isNullOrBlank()) {
            _ui.update { it.copy(artworkPalette = basePaletteFor(it.platform, it.settings.themePreset)) }
            return
        }
        paletteJob = viewModelScope.launch {
            val extracted = extractArtworkPalette(getApplication(), resolvedUrl)
            if (isActive && _ui.value.settings.dynamicColor) {
                _ui.update { it.copy(artworkPalette = extracted ?: basePaletteFor(it.platform, it.settings.themePreset)) }
            }
        }
    }

    fun refreshDownloads() {
        viewModelScope.launch {
            val list = downloadManager.listDownloaded()
            _ui.update { it.copy(downloadedTracks = list) }
        }
    }

    fun switchPlatform(to: PlatformMode) {
        if (_ui.value.platform == to) return
        prefs.edit().putString("catalog_platform", to.name).apply()
        libraryJob?.cancel()
        homeJob?.cancel()
        suggestJob?.cancel()
        searchJob?.cancel()
        collectionJob?.cancel()
        searchSubmitted = false
        _ui.update {
            val fallbackPal = basePaletteFor(to, it.settings.themePreset)
            it.copy(
                platform = to,
                loadingLibrary = false,
                downloadsOpen = false,
                loadingHome = false,
                loadingSearch = false,
                loadingCollection = false,
                suggest = SuggestResponse(),
                searchResults = null,
                collectionDetail = null,
                artworkPalette = if (it.settings.dynamicColor && it.currentTrack != null) it.artworkPalette else fallbackPal,
                error = null
            )
        }
        loadHomeIfNeeded()
        loadLibraryIfNeeded()
        syncPersonalLibraryUi()
    }

    fun selectTab(tab: MainTab) {
        collectionJob?.cancel()
        _ui.update { it.copy(tab = tab, downloadsOpen = false, collectionDetail = null, loadingCollection = false, error = null) }
        when (tab) {
            MainTab.HOME -> loadHomeIfNeeded()
            MainTab.GENRES -> loadBrowseIfNeeded()
            MainTab.LIBRARY -> {
                refreshDownloads()
                loadLibraryIfNeeded()
            }
            else -> {}
        }
    }

    fun openSettingsSection(section: String?) {
        _ui.update { it.copy(settingsSection = section) }
    }

    fun onSettingsQueryChanged(q: String) {
        _ui.update { it.copy(settingsQuery = q, settingsSection = null) }
    }

    fun openFromMediaSession() {
        _ui.update { it.fromMediaSession() }
    }

    fun setNowPlayingOpen(open: Boolean) {
        _ui.update { it.copy(nowPlayingOpen = open) }
    }

    fun openLogin(platform: PlatformMode) {
        _ui.update { it.copy(activeLogin = platform) }
    }

    fun dismissLogin() {
        _ui.update { it.copy(activeLogin = null) }
    }

    fun onGoogleSignedIn(cookie: String) {
        invalidateQueries()
        losslessResolver.clearCache()
        ytm.cookie = cookie
        prefs.edit().putString("ytm_cookie", cookie).apply()
        _ui.update { it.copy(ytmSignedIn = ytm.isSignedIn, activeLogin = null, error = null) }
        loadHome(force = true)
        loadLibrary(force = true)
    }

    fun signOutGoogle() {
        invalidateQueries()
        losslessResolver.clearCache()
        ytm.cookie = null
        prefs.edit().remove("ytm_cookie").apply()
        val fallbackLib = YtmLibraryResponse(liked = localLikedYt.filter { it.id !in localUnlikedIds })
        runCatching { prefs.edit().putString("cache_ytm_lib", cacheJson.encodeToString(fallbackLib)).apply() }
        _ui.update { st ->
            val likedIds = (fallbackLib.liked.map { it.id } + st.spotifyLibrary.likedTracks.map { it.id }).toSet()
            st.copy(ytmSignedIn = false, ytmLibrary = fallbackLib, likedIds = likedIds)
        }
        if (_ui.value.platform == PlatformMode.YOUTUBE) {
            loadHome(force = true)
        }
    }

    fun onSpotifySignedIn(spDc: String) {
        invalidateQueries()
        losslessResolver.clearCache()
        resetPodcastAccount()
        spotify.spDc = spDc
        spotify.invalidateSession()
        prefs.edit().putString("spotify_sp_dc", spDc).apply()
        _ui.update { it.copy(spotifySignedIn = true, activeLogin = null, error = null) }
        loadHome(force = true)
        loadLibrary(force = true)
    }

    fun signOutSpotify() {
        invalidateQueries()
        resetPodcastAccount()
        losslessResolver.clearCache()
        spotify.spDc = null
        spotify.invalidateSession()
        prefs.edit().remove("spotify_sp_dc").apply()
        val localSp = localLikedSp.filter { it.id !in localUnlikedIds }
        val fallbackLib = SpotifyLibraryResponse(likedTotal = localSp.size, likedTracks = localSp)
        runCatching { prefs.edit().putString("cache_sp_lib", cacheJson.encodeToString(fallbackLib)).apply() }
        _ui.update { st ->
            val likedIds = (st.ytmLibrary.liked.map { it.id } + fallbackLib.likedTracks.map { it.id }).toSet()
            st.copy(spotifySignedIn = false, spotifyLibrary = fallbackLib, likedIds = likedIds)
        }
        if (_ui.value.platform == PlatformMode.SPOTIFY) {
            loadHome(force = true)
        }
    }

    fun selectYtmMood(mood: String) {
        if (_ui.value.selectedYtmMood == mood) return
        _ui.update { it.copy(selectedYtmMood = mood) }
        val apiMood = when (mood) {
            "Thư giãn" -> "Relax"
            "Nạp năng lượng" -> "Energize"
            "Tập thể dục" -> "Workout"
            "Tập trung" -> "Focus"
            "Đi làm" -> "Commute"
            else -> "All"
        }
        loadHome(force = true, moodOverride = apiMood)
    }

    fun selectSpotifyFilter(filter: String) {
        prefs.edit().putString("selected_spotify_filter", filter).apply()
        _ui.update { it.copy(selectedSpotifyFilter = filter) }
    }

    fun refreshAll() {
        if (_ui.value.platform == PlatformMode.SPOTIFY && _ui.value.selectedSpotifyFilter == "Podcast") {
            loadPodcastFeed(force = true)
            return
        }
        loadHome(force = true)
        loadLibrary(force = true)
    }

    fun clearSearchHistory() {
        prefs.edit()
            .remove("recent_entries_yt")
            .remove("recent_entries_sp")
            .remove("recent_yt")
            .remove("recent_sp")
            .apply()
        _ui.update { it.copy(recentSearchEntriesYt = emptyList(), recentSearchEntriesSp = emptyList()) }
    }

    fun removeRecentSearchEntry(entry: RecentSearchEntry) {
        val mode = _ui.value.platform
        _ui.update { st ->
            val current = if (mode == PlatformMode.SPOTIFY) st.recentSearchEntriesSp else st.recentSearchEntriesYt
            val updated = removeSearchEntry(current, entry)
            persistRecentEntries(mode, updated)
            st.copy(
                recentSearchEntriesYt = if (mode == PlatformMode.YOUTUBE) updated else st.recentSearchEntriesYt,
                recentSearchEntriesSp = if (mode == PlatformMode.SPOTIFY) updated else st.recentSearchEntriesSp
            )
        }
    }

    private fun persistRecentEntries(mode: PlatformMode, entries: List<RecentSearchEntry>) {
        val key = if (mode == PlatformMode.SPOTIFY) "recent_entries_sp" else "recent_entries_yt"
        runCatching {
            prefs.edit().putString(key, cacheJson.encodeToString(entries)).apply()
        }
    }

    fun clearAppCache() {
        invalidateQueries()
        losslessResolver.clearCache()
        prefs.edit()
            .remove("cache_ytm_home")
            .remove("cache_sp_home")
            .remove("cache_ytm_lib")
            .remove("cache_sp_lib")
            .apply()
        refreshAll()
    }

    private fun loadHomeIfNeeded() {
        val st = _ui.value
        val empty = if (st.platform == PlatformMode.SPOTIFY) {
            st.spotifyHome.shelves.isEmpty() && st.spotifyHome.recommendedTracks.isEmpty()
        } else {
            st.ytmHome.shelves.isEmpty() && st.ytmHome.quickPicks.isEmpty()
        }
        if (empty || (st.platform == PlatformMode.SPOTIFY && st.spotifySignedIn &&
            (homeFetchedAt == 0L || android.os.SystemClock.elapsedRealtime() - homeFetchedAt > 120_000))) loadHome(force = false)
    }

    fun loadHome(force: Boolean = true, moodOverride: String? = null) {
        val mode = _ui.value.platform
        val mood = moodOverride ?: when (_ui.value.selectedYtmMood) {
            "Thư giãn" -> "Relax"
            "Nạp năng lượng" -> "Energize"
            "Tập thể dục" -> "Workout"
            "Tập trung" -> "Focus"
            "Đi làm" -> "Commute"
            else -> "All"
        }
        if (!force && homeJob?.isActive == true) return
        homeJob?.cancel()
        homeJob = viewModelScope.launch {
            _ui.update { it.copy(loadingHome = true, error = null) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.home(mood)
                    PlatformMode.SPOTIFY -> spotify.home()
                }
            }.onSuccess { result ->
                if (!isActive) return@onSuccess
                if (result is SpotifyHomeResponse) homeFetchedAt = android.os.SystemClock.elapsedRealtime()
                _ui.update { st ->
                    when (result) {
                        is YtmHomeResponse -> {
                            st.copy(ytmHome = result, loadingHome = false)
                        }
                        is SpotifyHomeResponse -> {
                            st.copy(spotifyHome = result, loadingHome = false)
                        }
                        else -> st.copy(loadingHome = false)
                    }
                }
                runCatching {
                    val entry = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                        when(result) {
                            is YtmHomeResponse -> "cache_ytm_home" to cacheJson.encodeToString(result)
                            is SpotifyHomeResponse -> "cache_sp_home" to cacheJson.encodeToString(result)
                            else -> null
                        }
                    }
                    if (entry != null && isActive) prefs.edit().putString(entry.first,entry.second).apply()
                }
            }.onFailure { e ->
                if (!isActive) return@onFailure
                _ui.update { it.copy(loadingHome = false, error = e.message ?: "Không tải được trang chủ") }
            }
        }
    }

    private fun loadLibraryIfNeeded() {
        val st = _ui.value
        val empty = if (st.platform == PlatformMode.SPOTIFY) {
            st.spotifyLibrary.likedTracks.isEmpty() && st.spotifyLibrary.playlists.isEmpty()
        } else {
            st.ytmLibrary.liked.isEmpty() && st.ytmLibrary.playlists.isEmpty()
        }
        if (empty) loadLibrary(force = false)
    }

    fun loadLibrary(force: Boolean = true) {
        val mode = _ui.value.platform
        if (!force && libraryJob?.isActive == true) return
        libraryJob?.cancel()
        libraryJob = viewModelScope.launch {
            _ui.update { it.copy(loadingLibrary = true) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> {
                        val remoteLib = if (ytm.isSignedIn) ytm.library() else YtmLibraryResponse()
                        ensureActive()
                        val merged = remoteLib.copy(
                            liked = mergeLikedTracks(remoteLib.liked, localLikedYt, localUnlikedIds)
                        )
                        runCatching {
                            prefs.edit().putString("cache_ytm_lib", cacheJson.encodeToString(merged)).apply()
                        }
                        _ui.update { st ->
                            val likedSet = (merged.liked.map { it.id } + st.spotifyLibrary.likedTracks.map { it.id }).toSet()
                            st.copy(ytmLibrary = merged, likedIds = likedSet)
                        }
                    }
                    PlatformMode.SPOTIFY -> {
                        val remoteLib = if (spotify.isSignedIn) spotify.library() else SpotifyLibraryResponse()
                        ensureActive()
                        val mergedTracks = mergeLikedTracks(remoteLib.likedTracks, localLikedSp, localUnlikedIds)
                        val merged = remoteLib.copy(
                            likedTracks = mergedTracks,
                            likedTotal = maxOf(remoteLib.likedTotal, mergedTracks.size)
                        )
                        runCatching {
                            prefs.edit().putString("cache_sp_lib", cacheJson.encodeToString(merged)).apply()
                        }
                        _ui.update { st ->
                            val likedSet = (st.ytmLibrary.liked.map { it.id } + merged.likedTracks.map { it.id }).toSet()
                            st.copy(spotifyLibrary = merged, likedIds = likedSet)
                        }
                    }
                }
            }
            if (isActive) _ui.update { it.copy(loadingLibrary = false) }
        }
    }

    private fun saveDevicePlaylist(playlist: CollectionDetail) {
        val current = _ui.value.devicePlaylists
        val idx = current.indexOfFirst { it.id == playlist.id }
        val lists = if (idx >= 0) current.toMutableList().apply { set(idx, playlist) }
        else listOf(playlist) + current
        prefs.edit().putString("device_playlists", cacheJson.encodeToString(lists)).apply()
        _ui.update { st -> st.copy(devicePlaylists = lists,
            collectionDetail = if (st.collectionDetail?.id == playlist.id) playlist else st.collectionDetail) }
    }

    fun createDevicePlaylist(track: TrackItem, name: String) {
        val title = name.trim().takeIf { it.isNotEmpty() } ?: return
        val platform = if (track.isSpotify) PlatformMode.SPOTIFY else PlatformMode.YOUTUBE
        val playlist = CollectionDetail(
            id = "device:" + java.util.UUID.randomUUID(), kind = "playlist", title = title,
            platform = platform, thumb = track.thumb, tracks = listOf(track)
        )
        saveDevicePlaylist(playlist)
        playlistSaved(playlist.id, "Đã tạo và thêm bài vào " + title)
    }

    fun addToDevicePlaylist(track: TrackItem, id: String) {
        val platform = if (track.isSpotify) PlatformMode.SPOTIFY else PlatformMode.YOUTUBE
        val playlist = _ui.value.devicePlaylists.firstOrNull { it.platform == platform && it.id == id } ?: return
        if (playlist.tracks.any { it.id == track.id }) {
            _ui.update { it.copy(notice = StatusNotice("Bài hát đã có trong " + playlist.title)) }
            return
        }
        saveDevicePlaylist(playlist.copy(thumb = playlist.thumb ?: track.thumb, tracks = playlist.tracks + track))
        playlistSaved(id, "Đã thêm vào " + playlist.title)
    }

    private fun playlistSaved(id: String, message: String) {
        val recent = (listOf(id) + _ui.value.recentPlaylistIds.filterNot { it == id }).take(12)
        prefs.edit().putString("recent_playlist_ids", recent.joinToString("\n")).apply()
        _ui.update { it.copy(recentPlaylistIds = recent, notice = StatusNotice(message)) }
    }

    fun addToAccountPlaylist(track: TrackItem, card: CardItem) {
        if (playlistWrite?.isActive == true) {
            _ui.update { it.copy(notice = StatusNotice("Đang lưu thay đổi playlist khác, hãy thử lại...")) }
            return
        }
        playlistWrite = viewModelScope.launch {
            runCatching {
                if (track.isSpotify) spotify.editPlaylist(card.id, track)
                else {
                    val videoId = track.id.removePrefix("yt:")
                    require(!track.isSpotify && videoId.matches(Regex("[A-Za-z0-9_-]{11}"))) {
                        "Bài hát chưa có mã YouTube Music hợp lệ"
                    }
                    ytm.editPlaylist(card.id, buildJsonObject {
                        put("action", "ACTION_ADD_VIDEO")
                        put("addedVideoId", videoId)
                    })
                }
            }.onSuccess {
                _ui.update { st ->
                    val detail = st.collectionDetail?.takeIf { it.id == card.id }?.let { cur ->
                        if (cur.tracks.any { it.id == track.id }) cur else cur.copy(tracks = cur.tracks + track)
                    } ?: st.collectionDetail
                    st.copy(collectionDetail = detail)
                }
                playlistSaved(card.id, "Đã thêm vào " + card.title)
            }.onFailure { err -> _ui.update { it.copy(notice = StatusNotice(err.message ?: "Không thể thêm vào playlist")) } }
        }
    }

    fun dismissAccountPlaylistCreation() {
        if (_ui.value.accountPlaylistCreation?.saving == true) return
        pendingPlaylistAuth = null
        _ui.update { it.copy(accountPlaylistCreation = null) }
    }

    fun createAccountPlaylist(track: TrackItem, name: String) {
        val title = name.trim()
        if (title.isEmpty() || _ui.value.accountPlaylistCreation?.saving == true) return
        val saved = _ui.value.accountPlaylistCreation?.takeIf { it.trackId == track.id }
        val initial = AccountPlaylistCreation(track.id, created = saved?.created)
        if (playlistWrite?.isActive == true) {
            _ui.update { it.copy(accountPlaylistCreation = initial.copy(error = "Đang lưu một thay đổi playlist. Hãy thử lại.")) }
            return
        }
        fun auth() = if (track.isSpotify) spotify.spDc else ytm.cookie
        val authAtStart = auth()
        if (authAtStart.isNullOrBlank() || (initial.created != null && pendingPlaylistAuth != authAtStart)) {
            _ui.update { it.copy(accountPlaylistCreation = initial.copy(error = "Phiên đăng nhập đã thay đổi. Hãy mở lại hộp thêm bài.")) }
            return
        }
        pendingPlaylistAuth = authAtStart
        _ui.update { it.copy(accountPlaylistCreation = initial.copy(saving = true)) }
        playlistWrite = viewModelScope.launch {
            var created = initial.created
            try {
                if (track.isSpotify) {
                    require(track.spotifyTrackId.matches(Regex("[A-Za-z0-9]{22}"))) { "Bài hát chưa có mã Spotify hợp lệ" }
                }
                val card = created ?: if (track.isSpotify) spotify.createPlaylist(title) else ytm.createPlaylist(title, track)
                created = card
                check(auth() == authAtStart) { "Phiên đăng nhập đã thay đổi" }
                if (initial.created == null) rememberAccountPlaylist(card, track.isSpotify, track.thumb)
                if (track.isSpotify && (initial.created == null || !spotify.firstPlaylistTrackMatches(card.id, track))) {
                    check(auth() == authAtStart) { "Phiên đăng nhập đã thay đổi" }
                    spotify.editPlaylist(card.id, track)
                }
                check(auth() == authAtStart) { "Phiên đăng nhập đã thay đổi" }
                playlistSaved(card.id, "Đã tạo và thêm bài vào " + card.title)
                _ui.update { it.copy(accountPlaylistCreation = initial.copy(created = card, completed = true)) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                _ui.update { it.copy(accountPlaylistCreation = initial.copy(created = created,
                    error = error.message ?: "Chưa lưu được playlist. Hãy thử lại.")) }
            }
        }
    }

    private fun rememberAccountPlaylist(card: CardItem, isSpotify: Boolean, fallbackThumb: String? = null) {
        val current = _ui.value
        val enriched = card.copy(
            thumb = card.thumb ?: fallbackThumb,
            subtitle = card.subtitle.ifBlank { "1 bài hát" }
        )
        if (isSpotify) {
            val library = current.spotifyLibrary.copy(
                playlists = listOf(enriched) + current.spotifyLibrary.playlists.filterNot { it.id == enriched.id }
            )
            prefs.edit().putString("cache_sp_lib", cacheJson.encodeToString(library)).apply()
            _ui.update { it.copy(spotifyLibrary = library) }
        } else {
            val library = current.ytmLibrary.copy(
                playlists = listOf(enriched) + current.ytmLibrary.playlists.filterNot { it.id == enriched.id }
            )
            prefs.edit().putString("cache_ytm_lib", cacheJson.encodeToString(library)).apply()
            _ui.update { it.copy(ytmLibrary = library) }
        }
    }

    fun movePlaylistTrack(id: String, from: Int, to: Int) {
        if (from == to) return
        val playlist = _ui.value.collectionDetail?.takeIf { it.id == id } ?: return
        if (from !in playlist.tracks.indices || to !in playlist.tracks.indices) return
        val tracks = playlist.tracks.toMutableList()
        tracks.add(to, tracks.removeAt(from))
        val changed = playlist.copy(tracks = tracks)
        if (id.startsWith("device:")) {
            saveDevicePlaylist(changed)
            return
        }
        if (playlistWrite?.isActive == true || kotlin.math.abs(from - to) != 1) return
        playlistWrite = viewModelScope.launch {
            runCatching {
                if (playlist.platform == PlatformMode.SPOTIFY) spotify.editPlaylist(id, from = from, to = to, rows = playlist.tracks)
                else {
                    val later = playlist.tracks[maxOf(from, to)].playlistEntryId
                        ?: error("Hãy tải lại playlist trước khi sắp xếp thứ tự")
                    val earlier = playlist.tracks[minOf(from, to)].playlistEntryId
                        ?: error("Hãy tải lại playlist trước khi sắp xếp thứ tự")
                    ytm.editPlaylist(id, buildJsonObject {
                        put("action", "ACTION_MOVE_VIDEO_BEFORE")
                        put("setVideoId", later)
                        put("movedSetVideoIdSuccessor", earlier)
                    })
                }
            }.onSuccess { _ui.update { if (it.collectionDetail == playlist) it.copy(collectionDetail = changed) else it } }
                .onFailure { err -> _ui.update { it.copy(notice = StatusNotice(err.message ?: "Không thể đổi vị trí bài hát")) } }
        }
    }

    fun openCard(card: CardItem) {
        _ui.value.devicePlaylists.firstOrNull { it.id == card.id && it.platform == _ui.value.platform }?.let { playlist ->
            collectionJob?.cancel()
            _ui.update { it.copy(collectionDetail = playlist, loadingCollection = false) }
            return
        }
        card.track?.let {
            playTrack(it)
            return
        }
        if (card.id.isBlank()) {
            selectTab(MainTab.SEARCH)
            submitSearch(card.title)
            return
        }
        val mode = _ui.value.platform
        collectionJob?.cancel()
        _ui.update {
            it.copy(
                loadingCollection = true,
                error = null,
                collectionDetail = CollectionDetail(
                    id = card.id,
                    kind = card.kind,
                    title = card.title,
                    subtitle = card.subtitle,
                    thumb = card.thumb,
                    platform = mode
                )
            )
        }
        collectionJob = viewModelScope.launch {
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.collection(card.id, card.kind, card.title, card.thumb)
                    PlatformMode.SPOTIFY -> spotify.collection(card.id, card.kind, card.title, card.thumb)
                }
            }.onSuccess { detail ->
                if (_ui.value.platform == mode && _ui.value.collectionDetail?.id == card.id) {
                    _ui.update { it.copy(collectionDetail = detail, loadingCollection = false) }
                }
            }.onFailure { e ->
                if (e is CancellationException) return@onFailure
                if (_ui.value.platform == mode && _ui.value.collectionDetail?.id == card.id) {
                    _ui.update { it.copy(loadingCollection = false, error = e.message) }
                }
            }
        }
    }

    fun closeCollection() {
        collectionJob?.cancel()
        _ui.update { it.copy(collectionDetail = null, loadingCollection = false) }
    }

    fun onSearchQueryChanged(q: String) {
        suggestJob?.cancel()
        searchJob?.cancel()
        searchSubmitted = false
        _ui.update { it.copy(searchQuery = q, loadingSearch = false, searchResults = null, error = null) }
        if (q.trim().isEmpty()) {
            _ui.update { it.copy(suggest = SuggestResponse(), searchResults = null) }
            return
        }
        val mode = _ui.value.platform
        suggestJob = viewModelScope.launch {
            delay(120)
            runCatching {
                suggestions.get("$mode/${q.trim().lowercase()}", { it.suggestions.isNotEmpty() || it.hits.isNotEmpty() }) {
                    when (mode) {
                        PlatformMode.YOUTUBE -> ytm.suggestions(q)
                        PlatformMode.SPOTIFY -> spotify.suggestions(q)
                    }
                }
            }.onSuccess { res ->
                if (_ui.value.platform == mode && _ui.value.searchQuery == q) {
                    _ui.update { it.copy(suggest = res) }
                }
            }.onFailure { e ->
                if (e is CancellationException) return@onFailure
                if (_ui.value.platform == mode &&
                    _ui.value.searchQuery == q &&
                    _ui.value.suggest.suggestions.isEmpty() &&
                    _ui.value.suggest.hits.isEmpty()
                ) {
                    _ui.update { it.copy(error = e.message) }
                }
            }
        }
    }

    fun retrySearch() {
        if (searchSubmitted || _ui.value.searchResults != null) {
            submitSearch(_ui.value.searchQuery)
        } else {
            onSearchQueryChanged(_ui.value.searchQuery)
        }
    }

    fun submitSearch(query: String = _ui.value.searchQuery) {
        val q = query.trim()
        if (q.isEmpty()) return
        val mode = _ui.value.platform
        suggestJob?.cancel()
        searchJob?.cancel()
        searchSubmitted = true
        _ui.update { st ->
            st.copy(
                searchQuery = q,
                loadingSearch = true,
                suggest = SuggestResponse(),
                error = null
            )
        }
        searchJob = viewModelScope.launch {
            runCatching {
                queries.get("search/$mode/${q.lowercase()}", { it.tracks.isNotEmpty() || it.artists.isNotEmpty() }) {
                    when (mode) {
                        PlatformMode.YOUTUBE -> ytm.searchResults(q)
                        PlatformMode.SPOTIFY -> spotify.search(q)
                    }
                }
            }.onSuccess { res ->
                if (_ui.value.platform == mode && _ui.value.searchQuery.trim() == q && searchSubmitted) {
                    _ui.update { st ->
                        val current = if (mode == PlatformMode.SPOTIFY) st.recentSearchEntriesSp else st.recentSearchEntriesYt
                        val updatedRecent = recordSearchQuery(current, q)
                        persistRecentEntries(mode, updatedRecent)
                        st.copy(
                            searchResults = res,
                            loadingSearch = false,
                            error = null,
                            recentSearchEntriesYt = if (mode == PlatformMode.YOUTUBE) updatedRecent else st.recentSearchEntriesYt,
                            recentSearchEntriesSp = if (mode == PlatformMode.SPOTIFY) updatedRecent else st.recentSearchEntriesSp
                        )
                    }
                }
            }.onFailure { e ->
                if (e is CancellationException) return@onFailure
                if (_ui.value.platform == mode && _ui.value.searchQuery.trim() == q && searchSubmitted) {
                    _ui.update { it.copy(loadingSearch = false, error = e.message) }
                }
            }
        }
    }

    fun playFromSearch(tracks: List<TrackItem>, startIndex: Int = 0) {
        if (tracks.isEmpty()) return
        val idx = startIndex.coerceIn(0, tracks.lastIndex)
        val picked = tracks[idx]
        val mode = _ui.value.platform
        _ui.update { st ->
            val current = if (mode == PlatformMode.SPOTIFY) st.recentSearchEntriesSp else st.recentSearchEntriesYt
            val updated = recordSearchTrack(current, picked)
            persistRecentEntries(mode, updated)
            st.copy(
                nowPlayingOpen = true,
                recentSearchEntriesYt = if (mode == PlatformMode.YOUTUBE) updated else st.recentSearchEntriesYt,
                recentSearchEntriesSp = if (mode == PlatformMode.SPOTIFY) updated else st.recentSearchEntriesSp
            )
        }
        playQueue(tracks, idx)
    }

    fun openSearchHit(card: CardItem) {
        card.track?.let {
            playFromSearch(listOf(it), 0)
            return
        }
        openCard(card)
    }

    fun playQueue(tracks: List<TrackItem>, startIndex: Int = 0, keepSuggestions: Boolean = false,
                  afterEnd: Boolean = false, flowDaily: List<TrackItem>? = null) {
        if (tracks.isEmpty()) return
        awaitingRadioAtEnd = false
        if (!keepSuggestions) {
            suggestionsStart = null
            flowExclusions = flowDaily
        }
        cancelMixState()
        val idx = startIndex.coerceIn(0, tracks.lastIndex)
        _ui.update { it.copy(queue = tracks, queueIndex = idx, queueVersion = it.queueVersion + 1L, loadingRecommendations = false) }
        if (tracks.size == 1) extendRadioQueue()
        playCurrent(retryResolution = afterEnd)
    }

    private fun readStudioEdit(key: String): StudioMixConfig? =
        StudioMixConfig.deserialize(prefs.getString(key, null))

    suspend fun loadStudioPair(index: Int): StudioPair {
        val snapshot = _ui.value
        val first = snapshot.queue.getOrNull(index) ?: error("Không còn bài đang chọn")
        val next = snapshot.queue.getOrNull(index + 1) ?: error("Chưa có bài kế tiếp")
        require(!AutoMixPlanner.isSequentialAlbumPair(first, next, false)) { "Ứng dụng giữ chuyển tiếp gốc của album này" }
        return kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            val a = downloadManager.getLocalFile(first.id) ?: error("Cần tải bài đầu về thiết bị để chỉnh chuyển tiếp")
            val b = downloadManager.getLocalFile(next.id) ?: error("Cần tải bài kế tiếp về thiết bị để chỉnh chuyển tiếp")
            fun duration(file: java.io.File): Long {
                val reader = android.media.MediaMetadataRetriever()
                try {
                    reader.setDataSource(file.path)
                    return reader.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                        ?: error("Không đọc được thời lượng")
                } finally { reader.release() }
            }
            val dur = duration(a)
            val durB = duration(b)
            require(minOf(dur, durB) > 8000L) { "Cần hai bài dài hơn 8 giây" }
            val asset = studioKey(a, b)
            val tail = AudioPcmAnalyzer.analyzeTail(asset + "A", Uri.fromFile(a).toString(), dur, false, _ui.value.settings.onnxRhythmAnalysis)
                ?: error("Chưa giải mã được đoạn cuối")
            val head = AudioPcmAnalyzer.analyzeHead(asset + "B", Uri.fromFile(b).toString(), false, _ui.value.settings.onnxRhythmAnalysis)
                ?: error("Chưa giải mã được đoạn đầu")
            val maxCue = minOf(8000L, durB / 3).toInt()
            val maxOverlap = minOf(12000L, dur - 1500L, ((durB - maxCue - 1500L) / 1.04).toLong()).toInt()
            val auto = AutoMixPlanner.planAutoMix(
                TransitionMode.AUTOMIX, 5, false, false, tail, head, dur,
                allowBeatSync = _ui.value.settings.sharedPcmMixer || _ui.value.settings.experimentalDualClockBeatMix
            )
            val plan = auto.copy(blendMs = auto.blendMs.coerceIn(500, maxOverlap), entrySkipMs = auto.entrySkipMs.coerceIn(0, maxCue))
            val savedCfg = readStudioEdit(asset)
            val saved = savedCfg?.toPlan(plan, maxOverlap, maxCue)
            val baseCfg = StudioMixConfig(
                overlapMs = plan.blendMs,
                cueInMs = plan.entrySkipMs,
                beatSync = plan.matched,
                bassSwap = plan.matched || plan.kind == MixPlanKind.CROSSFADE,
                filterSweep = plan.kind == MixPlanKind.PHRASE_MIX
            )
            StudioPair(asset, a, b, first.title, next.title, dur, maxOverlap, maxCue, tail, head, plan, saved, baseCfg, savedCfg)
        }
    }

    fun saveStudio(pair: StudioPair, plan: AutoMixPlan?, config: StudioMixConfig? = null) {
        val key = studioKey(pair.first, pair.second)
        if (key != pair.assetKey) {
            _ui.update { it.copy(notice = StatusNotice("Tệp nguồn đã thay đổi. Hãy mở lại phần chỉnh chuyển tiếp.")) }
            return
        }
        if (plan == null) prefs.edit().remove(key).apply()
        else {
            val eff = (config ?: StudioMixConfig(overlapMs = plan.blendMs, cueInMs = plan.entrySkipMs, beatSync = plan.matched))
            prefs.edit().putString(key, eff.serialize()).apply()
        }
        if (!_ui.value.isMixing) cancelMixState()
    }

    suspend fun listenStudio(pair: StudioPair, plan: AutoMixPlan, config: StudioMixConfig? = null) {
        val st = _ui.value
        check(!st.isMixing && !st.isResolving) { "Đợi chuyển bài xong để nghe thử" }
        val wasPlaying = controller?.isPlaying == true
        controller?.pause()
        try {
            previewStudio(getApplication(), pair, plan, st.settings.protectMixHeadroom, config)
        } finally {
            if (wasPlaying && _ui.value.queueVersion == st.queueVersion && _ui.value.currentTrack?.id == st.currentTrack?.id) controller?.play()
        }
    }

    fun dismissSmartPreview() {
        smartQueueJob?.cancel()
        _ui.update { it.copy(smartQueuePreview = null, smartQueueBusy = false) }
    }

    fun previewSmartQueue(userLocks: Set<Int>, journey: EnergyJourney) {
        dismissSmartPreview()
        val st = _ui.value
        if (st.queueIndex < 0 || st.shuffleEnabled || st.isMixing) return
        // Keep the playing and immediately following occurrences fixed while the deck is preparing.
        val first = st.queueIndex + 1
        val last = minOf(st.queue.lastIndex, first + 15)
        if (last - first < 2) return
        _ui.update { it.copy(smartQueueBusy = true, smartQueueRevision = st.queueVersion) }
        smartQueueJob = viewModelScope.launch {
            try {
                val proposal = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    val subset = st.queue.subList(first, last + 1)
                    val edges = subset.map { track ->
                        val file = downloadManager.getLocalFile(track.id)
                        if (file == null) null else {
                            val url = Uri.fromFile(file).toString()
                            val key = url + "#" + file.length() + "-" + file.lastModified()
                            val head = AudioPcmAnalyzer.analyzeHead(key, url, false)
                            val tail = AudioPcmAnalyzer.analyzeTail(key, url, track.effectiveDurationSec * 1000L, false)
                            if (head == null || tail == null) null else TrackEdges(
                                head = head, tail = tail, durationMs = track.effectiveDurationSec * 1000L,
                                artist = track.artist, genre = "", album = track.album.orEmpty()
                            )
                        }
                    }
                    val locked = userLocks.mapTo(mutableSetOf()) { it - first }
                    for (i in 1 until subset.size) {
                        if (AutoMixPlanner.isSequentialAlbumPair(subset[i-1], subset[i], false)) {
                            locked.add(i - 1)
                            locked.add(i)
                        }
                    }
                    if (last < st.queue.lastIndex && AutoMixPlanner.isSequentialAlbumPair(st.queue[last], st.queue[last + 1], false)) {
                        locked.add(last - first)
                    }
                    SmartQueue.order(edges, locked, journey).map { it + first }
                }
                if (_ui.value.queueVersion == st.queueVersion) _ui.update { it.copy(smartQueuePreview = proposal) }
            } finally {
                if (isActive) _ui.update { it.copy(smartQueueBusy = false) }
            }
        }
    }

    fun applySmartQueue(undo: Boolean = false) {
        val st = _ui.value
        if (st.isMixing || st.shuffleEnabled) return
        val tracks = if (undo) {
            if (st.smartUndoRevision != st.queueVersion) return
            undoQueue ?: return
        } else {
            if (st.smartQueueRevision != st.queueVersion) return
            val indices = st.smartQueuePreview ?: return
            if (indices == indices.sorted()) return
            st.queue.toMutableList().apply {
                for ((offset, source) in indices.withIndex()) this[st.queueIndex + 1 + offset] = st.queue[source]
            }
        }
        undoQueue = if (undo) null else st.queue
        cancelMixState()
        suggestionsStart = null
        _ui.update { it.copy(queue = tracks, queueVersion = st.queueVersion + 1, smartQueuePreview = null,
            smartUndoRevision = if (undo) -1 else st.queueVersion + 1) }
    }

    fun enqueueNext(track: TrackItem) {
        val st = _ui.value
        if (st.queueIndex !in st.queue.indices || st.podcastActiveEpisode != null ||
            st.isMixing || st.shuffleEnabled || st.currentTrack?.id == track.id) return
        val next = st.queueIndex + 1
        if (st.queue.getOrNull(next)?.id != track.id) {
            val tracks = st.queue.toMutableList().apply { add(next, track) }
            cancelMixState()
            dismissSmartPreview()
            suggestionsStart = suggestionsStart?.let { if (it >= next) it + 1 else null }
            _ui.update { it.copy(queue = tracks, queueVersion = it.queueVersion + 1L) }
        }
        showToast("Phát tiếp theo · ${track.title}")
    }

    fun moveQueueTrack(from: Int, to: Int) {
        val st = _ui.value
        if (from !in st.queue.indices || to !in st.queue.indices || from == to) return
        suggestionsStart = null
        val tracks = st.queue.toMutableList()
        tracks.add(to, tracks.removeAt(from))
        val index = when {
            st.queueIndex == from -> to
            from < st.queueIndex && to >= st.queueIndex -> st.queueIndex - 1
            from > st.queueIndex && to <= st.queueIndex -> st.queueIndex + 1
            else -> st.queueIndex
        }
        cancelMixState()
        _ui.update { it.copy(queue = tracks, queueIndex = index, queueVersion = it.queueVersion + 1L) }
    }

    fun playTrack(track: TrackItem) {
        playQueue(listOf(track), 0)
    }

    fun openSourceSwitcher(open: Boolean) {
        _ui.update { it.copy(sourceSheetOpen = open) }
    }

    fun openTrackDetail(track: TrackItem?) {
        _ui.update { it.copy(detailTrack = track) }
    }

    fun dismissStatusMessage() {
        _ui.update { it.copy(notice = null) }
    }

    fun setPlaybackSourceMode(mode: AudioQualityMode, pinned: AudioSourceId? = null) {
        val cleanPinned = if (mode == AudioQualityMode.YTM_ONLY) null else pinned?.takeIf {
            it != AudioSourceId.AUTO && it != AudioSourceId.YOUTUBE && it != AudioSourceId.OFFLINE
        }
        updateSettings { it.copy(qualityMode = mode, pinnedSource = cleanPinned) }
        if (_ui.value.currentTrack == null) {
            _ui.update { it.copy(activeSourceOverride = AudioSourceId.AUTO) }
            return
        }
        val resumeMs = _ui.value.positionMs.takeIf { it > 1500L } ?: 0L
        val override = when {
            mode == AudioQualityMode.YTM_ONLY -> AudioSourceId.YOUTUBE
            cleanPinned != null -> cleanPinned
            else -> AudioSourceId.AUTO
        }
        playCurrent(sourceOverride = override, seekToMsOnReady = resumeMs)
    }

    fun switchActiveSource(sourceId: AudioSourceId) {
        if (sourceId == AudioSourceId.NCT && !nctConnected) {
            _ui.update { it.copy(notice = StatusNotice("Đăng nhập NCT Flow trong Cài đặt → Tài khoản & Nguồn nhạc")) }
            return
        }
        when (sourceId) {
            AudioSourceId.AUTO -> setPlaybackSourceMode(AudioQualityMode.AUTO_LOSSLESS, null)
            AudioSourceId.YOUTUBE -> setPlaybackSourceMode(AudioQualityMode.YTM_ONLY, null)
            AudioSourceId.OFFLINE -> {
                if (_ui.value.currentTrack == null) return
                val resumeMs = _ui.value.positionMs.takeIf { it > 1500L } ?: 0L
                playCurrent(sourceOverride = AudioSourceId.OFFLINE, seekToMsOnReady = resumeMs)
            }
            else -> setPlaybackSourceMode(AudioQualityMode.AUTO_LOSSLESS, sourceId)
        }
    }

    fun probeCurrentTrackSources(force: Boolean = false) {
        val track = _ui.value.currentTrack ?: return
        if (!force && (_ui.value.probingSources || _ui.value.availableSources.size >= 3)) return
        probeJob?.cancel()
        probeJob = viewModelScope.launch {
            _ui.update { it.copy(probingSources = true) }
            runCatching {
                losslessResolver.probeAllSources(track, _ui.value.settings)
            }.onSuccess { probed ->
                if (_ui.value.currentTrack?.id == track.id) {
                    _ui.update { st ->
                        val mergedCandidates = (listOfNotNull(st.activeAudio) + probed.candidates)
                            .distinctBy { it.sourceId }
                        st.copy(
                            probingSources = false,
                            availableSources = mergedCandidates,
                            resolveTrace = probed.trace.ifEmpty { st.resolveTrace }
                        )
                    }
                } else {
                    _ui.update { it.copy(probingSources = false) }
                }
            }.onFailure {
                _ui.update { it.copy(probingSources = false) }
            }
        }
    }

    private fun playCurrent(
        sourceOverride: AudioSourceId = AudioSourceId.AUTO,
        seekToMsOnReady: Long = 0L,
        retryResolution: Boolean = false
    ) {
        val track = _ui.value.currentTrack ?: return
        podcastJob?.cancel()
        clipEndMs = null
        _ui.update { it.copy(podcastActiveEpisode = null, podcastPlayerOpen = false, podcastTranscriptCues = emptyList()) }
        val mySeq = playSeq.incrementAndGet()
        activePlaySeq = mySeq

        playJob?.cancel()
        probeJob?.cancel()
        translateJob?.cancel()
        cancelMixState()
        tailScanTrackKey = null
        tailBeatAnalysis = null

        // STOP the previous track IMMEDIATELY so pressing Play while switching
        // never resumes old audio!
        controller?.let { mc ->
            mc.pause()
            mc.stop()
            mc.clearMediaItems()
        }

        val fallbackDur = track.effectiveDurationSec.toLong() * 1000L
        val keepLyrics = seekToMsOnReady > 0L && _ui.value.lyrics.lines.isNotEmpty()
        _ui.update {
            it.copy(
                isPlaying = false,
                isResolving = true,
                isBuffering = true,
                positionMs = seekToMsOnReady,
                durationMs = fallbackDur,
                qualityBadge = "Đang dò nguồn...",
                activeAudio = null,
                sourceLabel = if (sourceOverride != AudioSourceId.AUTO) sourceOverride.label else "",
                activeSourceOverride = sourceOverride,
                probingSources = false,
                availableSources = if (seekToMsOnReady > 0L) it.availableSources else emptyList(),
                resolveTrace = if (seekToMsOnReady > 0L) it.resolveTrace else emptyList(),
                lyrics = if (keepLyrics) it.lyrics else LyricsResponse(),
                availableLyrics = if (keepLyrics) it.availableLyrics else emptyList(),
                pinnedLyricsSource = lyricsPins[track.id],
                abLoopStartMs = if (seekToMsOnReady > 0L) it.abLoopStartMs else null,
                abLoopEndMs = if (seekToMsOnReady > 0L) it.abLoopEndMs else null,
                error = null
            )
        }

        if (seekToMsOnReady == 0L) {
            refreshArtworkPalette(track.thumb)
        }

        playJob = viewModelScope.launch {
            if (!keepLyrics) {
                launch {
                    delay(180L)
                    runCatching {
                        lyricsEngine.fetchAll(track, _ui.value.settings, lyricsPins[track.id]) { early ->
                            _ui.update { current ->
                                if (current.currentTrack?.id == track.id && activePlaySeq == mySeq &&
                                    current.lyrics.lines.isEmpty() && current.lyrics.plain.isNullOrBlank())
                                    current.copy(lyrics=early, availableLyrics=listOf(early)) else current
                            }
                        }
                    }.onSuccess { bundle ->
                        if (activePlaySeq == mySeq && _ui.value.currentTrack?.id == track.id) {
                            _ui.update {
                                it.copy(
                                    lyrics = bundle.selected,
                                    availableLyrics = bundle.available,
                                    pinnedLyricsSource = lyricsPins[track.id]
                                )
                            }
                            applyTranslationIfNeeded(track.id, bundle.selected, _ui.value.settings.lyricsTranslateLang)
                        }
                    }
                }
            }

            val settings = _ui.value.settings
            val mc = controller ?: withTimeoutOrNull(10_000L) { controllerReady.await() }
            if (mc == null) {
                if (activePlaySeq == mySeq) {
                    _ui.update {
                        it.copy(isResolving = false, isBuffering = false, qualityBadge = "",
                            error = "Không kết nối được với trình phát")
                    }
                }
                return@launch
            }
            runCatching { losslessResolver.resolve(track, settings, sourceOverride) }
                .recoverCatching { failure ->
                    if (failure is CancellationException || !retryResolution || !isActive || mySeq != activePlaySeq) throw failure
                    delay(1000)
                    losslessResolver.resolve(track, settings, sourceOverride)
                }
                .onSuccess { res ->
                    if (activePlaySeq != mySeq || _ui.value.currentTrack?.id != track.id) return@onSuccess
                    val stream = res.selected
                    val dur = stream.durationMs.takeIf { it > 0L } ?: fallbackDur
                    _ui.update { st ->
                        val merged = (res.candidates + st.availableSources).distinctBy { it.sourceId }
                        st.copy(
                            isResolving = false,
                            durationMs = dur,
                            activeAudio = stream,
                            availableSources = merged,
                            resolveTrace = res.trace.ifEmpty { st.resolveTrace },
                            resolveMs = res.totalMs,
                            qualityBadge = stream.qualityBadge(),
                            sourceLabel = stream.sourceLabel
                        )
                    }
                    val meta = MediaMetadata.Builder()
                        .setTitle(track.title)
                        .setArtist(track.artist)
                        .setAlbumTitle(track.album)
                        .setArtworkUri(YtmEngine.upscaleThumb(track.thumb, 720)?.let(Uri::parse))
                        .build()
                    val itemBuilder = MediaItem.Builder()
                        .setUri(stream.url)
                        .setMediaId(track.id)
                        .setMediaMetadata(meta)
                    if (stream.isHls) {
                        itemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)
                    }
                    mc.setMediaItem(itemBuilder.build())
                    mc.setPlaybackSpeed(_ui.value.settings.playbackSpeed)
                    mc.prepare()
                    if (seekToMsOnReady > 0L) {
                        mc.seekTo(seekToMsOnReady)
                    }
                    mc.play()
                    if (stream.sourceId == AudioSourceId.NCT && stream.lossless && stream.bitDepth == null) {
                        launch(kotlinx.coroutines.Dispatchers.IO) {
                            val fmt = nct.probeFlacFormat(stream.url) ?: return@launch
                            if (activePlaySeq == mySeq && _ui.value.currentTrack?.id == track.id) {
                                _ui.update { st ->
                                    val updated = st.activeAudio?.takeIf { it.url == stream.url }?.copy(
                                        bitDepth = fmt.bitDepth,
                                        sampleRate = fmt.sampleRate,
                                        channels = fmt.channels
                                    ) ?: return@update st
                                    st.copy(
                                        activeAudio = updated,
                                        qualityBadge = updated.qualityBadge(),
                                        availableSources = st.availableSources.map {
                                            if (it.sourceId == AudioSourceId.NCT && it.url == stream.url) updated else it
                                        }
                                    )
                                }
                            }
                        }
                    }
                }
                .onFailure { e ->
                    if (activePlaySeq != mySeq) return@onFailure
                    _ui.update {
                        it.copy(
                            isResolving = false,
                            isBuffering = false,
                            qualityBadge = "",
                            error = "Không phát được: ${e.message ?: "lỗi kết nối"}"
                        )
                    }
                }
        }
    }

    private fun applyTranslationIfNeeded(trackId: String?, base: LyricsResponse, lang: String) {
        translateJob?.cancel()
        val hasLines = base.lines.isNotEmpty()
        val hasPlain = !base.plain.isNullOrBlank()
        if (trackId == null || (!hasLines && !hasPlain) || lang == "off") {
            if (lang == "off" && (base.lines.any { it.translation != null } || base.plainTranslation != null)) {
                _ui.update { st ->
                    st.copy(
                        translatingLyrics = false,
                        lyrics = st.lyrics.copy(
                            lines = st.lyrics.lines.map { it.copy(translation = null) },
                            plainTranslation = null
                        )
                    )
                }
            } else {
                _ui.update { it.copy(translatingLyrics = false) }
            }
            return
        }
        val cacheKey = "${trackId}_${base.sourceId?.key ?: base.source.orEmpty()}"
        translateJob = viewModelScope.launch {
            _ui.update { it.copy(translatingLyrics = true) }
            if (hasLines) {
                val translated = runCatching {
                    lyricsEngine.translateLines(base.lines, lang, cacheKey)
                }.getOrNull()
                _ui.update { st ->
                    if (st.currentTrack?.id == trackId && st.lyrics.sourceId == base.sourceId && translated != null) {
                        st.copy(translatingLyrics = false, lyrics = st.lyrics.copy(lines = translated))
                    } else {
                        st.copy(translatingLyrics = false)
                    }
                }
            } else {
                val plainTr = runCatching {
                    lyricsEngine.translatePlain(base.plain.orEmpty(), lang, cacheKey)
                }.getOrNull()
                _ui.update { st ->
                    if (st.currentTrack?.id == trackId && st.lyrics.sourceId == base.sourceId) {
                        st.copy(translatingLyrics = false, lyrics = st.lyrics.copy(plainTranslation = plainTr))
                    } else {
                        st.copy(translatingLyrics = false)
                    }
                }
            }
        }
    }

    fun togglePlayPause() {
        val st = _ui.value
        if (st.isResolving) return // Ignore while resolving so old track cannot restart
        val mc = controller ?: return
        if (mc.mediaItemCount == 0) {
            playCurrent()
            return
        }
        if (mc.playbackState == Player.STATE_ENDED) mc.seekTo(0L)
        if (mc.isPlaying) mc.pause() else mc.play()
    }

    fun seekToFraction(frac: Float) {
        val dur = _ui.value.durationMs
        if (dur > 0L) seekToMs((frac.coerceIn(0f, 1f) * dur).toLong())
    }

    fun seekToMs(targetMs: Long) {
        val player = controller ?: return
        val st = _ui.value
        val duration = player.duration.takeIf { it > 0L } ?: st.durationMs
        val target = if (duration > 0L) targetMs.coerceIn(0L, duration) else targetMs.coerceAtLeast(0L)
        if (st.podcastActiveEpisode != null) {
            clipEndMs = null
            player.seekTo(target)
            _ui.update { it.copy(positionMs = target) }
            return
        }
        cancelMixState()
        markSeekOutro(st.queueVersion, target, duration)
        manualSeek = if (target != player.currentPosition)
            Triple(st.queueVersion, target, android.os.SystemClock.elapsedRealtime()) else null
        player.seekTo(target)
        _ui.update { it.copy(positionMs = target) }
    }

    private fun markSeekOutro(revision: Long, target: Long, duration: Long) {
        manualOutroVersion = revision.takeIf { duration > 0L && duration - target <= 12_000L }
    }

    private fun finishSeekMeasurement(player: Player) {
        val (revision, target, start) = manualSeek ?: return
        if (_ui.value.queueVersion != revision) {
            manualSeek = null
            return
        }
        if (kotlin.math.abs(player.currentPosition - target) > 1_000L) return
        manualSeek = null
        if (com.ytmrs.lossless.BuildConfig.DEBUG) {
            android.util.Log.d("MixAudio", "event=seek_ready targetMs=$target positionMs=${player.currentPosition} " +
                "elapsedMs=${android.os.SystemClock.elapsedRealtime() - start} local=${_ui.value.activeAudio?.isLocal == true}")
        }
    }

    fun nextTrack(afterEnd: Boolean = false) {
        if (_ui.value.podcastActiveEpisode != null) {
            val next = _ui.value.podcastQueue.firstOrNull()
            if (next != null) playPodcastEpisode(next)
            else if (afterEnd) _ui.update { it.copy(isPlaying = false) }
            return
        }
        cancelMixState()
        val st = _ui.value
        if (st.queue.isEmpty()) return
        val next = if (st.queueIndex < st.queue.lastIndex) st.queueIndex + 1
            else if (st.repeat == QueueRepeat.PLAYLIST) 0 else return
        if (!afterEnd) flowStore.observe(st, skip = true)
        val queue = if (st.shuffleEnabled) st.queue.toMutableList().apply {
            java.util.Collections.swap(this, next, Random.nextInt(next, size))
        } else st.queue
        playQueue(queue, next, keepSuggestions = !st.shuffleEnabled, afterEnd = afterEnd, flowDaily = flowExclusions)
    }

    fun prevTrack() {
        if (_ui.value.podcastActiveEpisode != null) { seekToMs(0); return }
        cancelMixState()
        val st = _ui.value
        if (st.queueIndex > 0) {
            _ui.update { it.copy(queueIndex = st.queueIndex - 1, queueVersion = it.queueVersion + 1L) }
            playCurrent()
        } else {
            controller?.seekTo(0L)
            _ui.update { it.copy(positionMs = 0L) }
        }
    }

    fun toggleShuffle() {
        cancelMixState()
        _ui.update { it.copy(shuffleEnabled = !it.shuffleEnabled, queueVersion = it.queueVersion + 1L) }
    }

    fun cycleRepeat() {
        cancelMixState()
        _ui.update { it.copy(repeat = when (it.repeat) {
            QueueRepeat.OFF -> QueueRepeat.TRACK
            QueueRepeat.TRACK -> QueueRepeat.PLAYLIST
            QueueRepeat.PLAYLIST -> QueueRepeat.OFF
        }, queueVersion = it.queueVersion + 1L) }
    }

    fun setSleepTimerMinutes(minutes: Int) {
        if (minutes <= 0) {
            _ui.update { it.copy(sleepTimerRemainingMs = 0L, sleepAfterCurrentTrack = false) }
        } else {
            _ui.update { it.copy(sleepTimerRemainingMs = minutes * 60_000L, sleepAfterCurrentTrack = false) }
        }
    }

    fun setSleepAfterCurrentTrack(enabled: Boolean) {
        _ui.update { it.copy(sleepAfterCurrentTrack = enabled, sleepTimerRemainingMs = 0L) }
    }

    fun cycleAbLoop() {
        val st = _ui.value
        val pos = st.positionMs
        when {
            st.abLoopStartMs == null -> _ui.update { it.copy(abLoopStartMs = pos, abLoopEndMs = null) }
            st.abLoopEndMs == null && pos > st.abLoopStartMs + 500L -> {
                _ui.update { it.copy(abLoopEndMs = pos) }
                controller?.seekTo(st.abLoopStartMs)
            }
            else -> _ui.update { it.copy(abLoopStartMs = null, abLoopEndMs = null) }
        }
    }

    fun toggleLike(track: TrackItem) {
        val nowLiked = track.id !in _ui.value.likedIds
        localUnlikedIds = if (nowLiked) localUnlikedIds - track.id else localUnlikedIds + track.id
        prefs.edit().putString("local_unliked_ids", localUnlikedIds.joinToString("\n")).apply()

        if (track.isSpotify) {
            localLikedSp = if (nowLiked) {
                listOf(track) + localLikedSp.filter { it.id != track.id }
            } else {
                localLikedSp.filter { it.id != track.id }
            }
            runCatching { prefs.edit().putString("local_liked_sp", cacheJson.encodeToString(localLikedSp)).apply() }
            _ui.update { st ->
                val updatedList = if (nowLiked) {
                    listOf(track) + st.spotifyLibrary.likedTracks.filter { it.id != track.id }
                } else {
                    st.spotifyLibrary.likedTracks.filter { it.id != track.id }
                }
                val newTotal = if (nowLiked) {
                    maxOf(st.spotifyLibrary.likedTotal + if (st.spotifyLibrary.likedTracks.any { it.id == track.id }) 0 else 1, updatedList.size)
                } else {
                    maxOf(0, minOf(st.spotifyLibrary.likedTotal, updatedList.size).let {
                        if (st.spotifyLibrary.likedTotal > updatedList.size) st.spotifyLibrary.likedTotal - 1 else updatedList.size
                    })
                }
                val updatedLib = st.spotifyLibrary.copy(likedTotal = newTotal, likedTracks = updatedList)
                runCatching { prefs.edit().putString("cache_sp_lib", cacheJson.encodeToString(updatedLib)).apply() }
                st.copy(
                    likedIds = if (nowLiked) st.likedIds + track.id else st.likedIds - track.id,
                    spotifyLibrary = updatedLib,
                    notice = StatusNotice(if (nowLiked) "Đã thêm vào Bài hát đã thích" else "Đã bỏ khỏi Bài hát đã thích")
                )
            }
        } else {
            localLikedYt = if (nowLiked) {
                listOf(track) + localLikedYt.filter { it.id != track.id }
            } else {
                localLikedYt.filter { it.id != track.id }
            }
            runCatching { prefs.edit().putString("local_liked_yt", cacheJson.encodeToString(localLikedYt)).apply() }
            _ui.update { st ->
                val updatedList = if (nowLiked) {
                    listOf(track) + st.ytmLibrary.liked.filter { it.id != track.id }
                } else {
                    st.ytmLibrary.liked.filter { it.id != track.id }
                }
                val updatedLib = st.ytmLibrary.copy(liked = updatedList)
                runCatching { prefs.edit().putString("cache_ytm_lib", cacheJson.encodeToString(updatedLib)).apply() }
                st.copy(
                    likedIds = if (nowLiked) st.likedIds + track.id else st.likedIds - track.id,
                    ytmLibrary = updatedLib,
                    notice = StatusNotice(if (nowLiked) "Đã thêm vào Bài hát đã thích" else "Đã bỏ khỏi Bài hát đã thích")
                )
            }
        }

        viewModelScope.launch {
            if (track.isSpotify) {
                if (spotify.isSignedIn) spotify.setLiked(track.spotifyTrackId, nowLiked)
            } else {
                if (ytm.isSignedIn) ytm.setLiked(track.id, nowLiked)
            }
        }
    }

    fun openDownloads() {
        _ui.update { it.copy(downloadsOpen = true) }
        refreshDownloads()
    }

    fun closeDownloads() {
        _ui.update { it.copy(downloadsOpen = false, cancelCollectionDownload = null) }
    }

    fun downloadCollection(detail: CollectionDetail) {
        val tracks = detail.tracks.distinctBy { it.id }
        if (tracks.isEmpty()) return
        enqueueCollectionDownload(detail.downloadKey, detail.title, tracks, detail.tracks.size - tracks.size)
    }

    fun retryCollectionDownload(key: String) {
        val batch = _ui.value.collectionDownloads.firstOrNull { it.key == key && !it.active } ?: return
        enqueueCollectionDownload(key, batch.title, batch.tracks, batch.duplicates)
    }

    private fun enqueueCollectionDownload(key: String, title: String, tracks: List<TrackItem>, duplicates: Int) {
        _ui.update { state ->
            if (state.collectionDownloads.any { it.key == key && it.active }) {
                return@update state.copy(downloadsOpen = true, focusedDownload = key)
            }
            val statuses = tracks.map {
                if (downloadManager.available(it.id, state.settings.strictFlac)) CollectionTrackStatus.SAVED else CollectionTrackStatus.WAITING
            }
            val batch = CollectionDownload(key, title, tracks, statuses, duplicates = duplicates,
                existing = statuses.count { it == CollectionTrackStatus.SAVED })
            val others = state.collectionDownloads.filterNot { it.key == key }
            state.copy(
                downloadsOpen = true,
                focusedDownload = key,
                cancelCollectionDownload = null,
                collectionDownloads = listOf(batch) + others.filter { it.active } + others.filterNot { it.active }.take(9)
            )
        }
        pumpDownloads()
    }

    fun setDownloadOptions(limit: Int, strict: Boolean) {
        updateSettings { it.copy(parallelDownloads = limit.coerceIn(2, 6), strictFlac = strict) }
        pumpDownloads()
    }

    // Main-thread scheduler. One physical task per ID, even for overlapping lists.
    private fun pumpDownloads() {
        val pending = pendingDownloads(singles, _ui.value.collectionDownloads)
        for ((id, job) in downloadJobs.toMap()) {
            if (id !in pending && job.isActive) {
                job.cancel()
                downloadManager.cancel(id)
            }
        }
        for ((id, track) in pending) {
            if (id in downloadJobs) {
                if (downloadJobs[id]?.isActive == true) markTransfer(id, CollectionTrackStatus.DOWNLOADING)
                continue
            }
            if (downloadJobs.values.count { it.isActive } >= _ui.value.settings.parallelDownloads) break
            if (downloadManager.available(id, _ui.value.settings.strictFlac)) {
                singles.remove(id)
                markTransfer(id, CollectionTrackStatus.SAVED)
            } else {
                markTransfer(id, CollectionTrackStatus.DOWNLOADING)
                startTrackDownload(track, notify = id in singles)
            }
        }
    }

    private fun markTransfer(id: String, status: CollectionTrackStatus) {
        _ui.update { state ->
            state.copy(collectionDownloads = state.collectionDownloads.map { batch ->
                val i = batch.tracks.indexOfFirst { it.id == id }
                if (i < 0 || batch.stopping ||
                    (batch.paused && status != CollectionTrackStatus.SAVED) ||
                    batch.statuses[i] !in listOf(CollectionTrackStatus.WAITING, CollectionTrackStatus.DOWNLOADING)) batch
                else batch.withStatus(i, status)
            })
        }
    }

    fun pauseCollection(key: String, paused: Boolean) {
        updateCollectionDownload(key) { batch ->
            batch.copy(paused = paused, statuses = batch.statuses.map {
                if (paused && it == CollectionTrackStatus.DOWNLOADING) CollectionTrackStatus.WAITING else it
            })
        }
        pumpDownloads()
    }

    private fun CollectionDownload.withStatus(index: Int, status: CollectionTrackStatus) =
        copy(statuses = statuses.toMutableList().apply { this[index] = status })

    private fun updateCollectionDownload(key: String, update: (CollectionDownload) -> CollectionDownload) {
        _ui.update { state ->
            state.copy(collectionDownloads = state.collectionDownloads.map { if (it.key == key) update(it) else it })
        }
    }

    fun requestCancelCollectionDownload(key: String?) {
        _ui.update { it.copy(cancelCollectionDownload = key) }
    }

    fun confirmCancelCollectionDownload() {
        val key = _ui.value.cancelCollectionDownload ?: return
        requestCancelCollectionDownload(null)
        updateCollectionDownload(key) { batch ->
            if (!batch.active) batch else batch.copy(stopping = true, paused = false, statuses = batch.statuses.map {
                if (it == CollectionTrackStatus.WAITING || it == CollectionTrackStatus.DOWNLOADING) CollectionTrackStatus.CANCELLED else it
            })
        }
        pumpDownloads()
    }

    fun downloadTrack(track: TrackItem) {
        if (track.id in _ui.value.downloadProgress) {
            requestCancelDownload(track)
            return
        }
        singles[track.id] = track
        pumpDownloads()
    }

    private suspend fun downloadWithFallback(track: TrackItem) {
        val settings = _ui.value.settings
        val tried = mutableSetOf<String>()
        var failure: Exception? = null
        fun detail(value: String) {
            _ui.update { it.copy(transferDetails = it.transferDetails + (track.id to value)) }
        }
        suspend fun attempt(audio: ResolvedAudio): Boolean {
            kotlinx.coroutines.currentCoroutineContext().ensureActive()
            if (audio.isLocal || audio.url.isBlank() || !tried.add(audio.url)) return false
            if (settings.strictFlac && (!audio.lossless || audio.isHls)) return false
            if (settings.qualityMode == AudioQualityMode.YTM_ONLY && audio.sourceId != AudioSourceId.YOUTUBE) return false
            val name = audio.sourceLabel.ifBlank { audio.sourceId.label }
            detail(name)
            _ui.update { it.copy(downloadProgress = it.downloadProgress + (track.id to -1f)) }
            var prev = 0L
            var last = System.nanoTime()
            return try {
                downloadManager.download(track, audio, strict = settings.strictFlac, onBytes = { bytes, total ->
                    val now = System.nanoTime()
                    val speed = (bytes - prev) * 1e9 / (now - last).coerceAtLeast(1) / 1024
                    val size = if (total > 0) "/%.1f".format(total / 1048576.0) else ""
                    val rate = if (total == bytes) "" else " · %.0f KiB/s".format(speed)
                    detail("$name · %.1f".format(bytes / 1048576.0) + size + " MiB$rate")
                    prev = bytes
                    last = now
                }) { frac ->
                    _ui.update { it.copy(downloadProgress = it.downloadProgress + (track.id to frac)) }
                }
                true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                kotlinx.coroutines.currentCoroutineContext().ensureActive()
                failure = e
                false
            }
        }

        val active = _ui.value.activeAudio?.takeIf { _ui.value.currentTrack?.id == track.id }
        if (active != null && attempt(active)) return
        val primary = runCatching { losslessResolver.resolve(track, settings) }.getOrNull()
        kotlinx.coroutines.currentCoroutineContext().ensureActive()
        if (primary != null) {
            for (audio in listOf(primary.selected) + primary.candidates) if (attempt(audio)) return
        }
        if (settings.qualityMode != AudioQualityMode.YTM_ONLY) {
            val alternatives = losslessResolver.probeAllSources(track, settings)
            for (audio in listOf(alternatives.selected) + alternatives.candidates) if (attempt(audio)) return
        }
        throw failure ?: IllegalStateException(if (settings.strictFlac) "Không có FLAC hợp lệ" else "Không có nguồn tải")
    }

    private fun startTrackDownload(track: TrackItem, notify: Boolean) {
        val id = track.id
        _ui.update { it.copy(downloadProgress = it.downloadProgress + (id to -1f),
            transferDetails = it.transferDetails - id, error = null) }
        val job = viewModelScope.launch(start = CoroutineStart.LAZY) {
            try {
                downloadWithFallback(track)
                refreshDownloads()
                markTransfer(id, CollectionTrackStatus.SAVED)
                if (notify) {
                    val message = "Đã tải xong: ${track.title}"
                    _ui.update { it.copy(notice = StatusNotice(message)) }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (isActive) {
                    markTransfer(id, CollectionTrackStatus.FAILED)
                    val reason = if (_ui.value.settings.strictFlac) "Không tải được FLAC hợp lệ" else "Đã thử các nguồn khả dụng"
                    _ui.update { it.copy(transferDetails = it.transferDetails + (id to reason)) }
                    if (notify) _ui.update { it.copy(error = "Tải xuống thất bại: ${e.message}") }
                }
            }
        }
        downloadJobs[id] = job
        job.invokeOnCompletion {
            viewModelScope.launch {
                downloadJobs.remove(id)
                singles.remove(id)
                _ui.update { st -> st.copy(downloadProgress = st.downloadProgress - id,
                    cancelDownloadCandidate = st.cancelDownloadCandidate?.takeUnless { it.id == id }) }
                pumpDownloads()
            }
        }
        job.start()
    }

    fun requestCancelDownload(track: TrackItem) {
        if (track.id in _ui.value.downloadProgress) {
            _ui.update { it.copy(cancelDownloadCandidate = track) }
        }
    }

    fun dismissCancelDownload() {
        _ui.update { it.copy(cancelDownloadCandidate = null) }
    }

    fun confirmCancelDownload() {
        val track = _ui.value.cancelDownloadCandidate ?: return
        singles.remove(track.id)
        markTransfer(track.id, CollectionTrackStatus.CANCELLED)
        downloadJobs[track.id]?.cancel()
        downloadManager.cancel(track.id)
        _ui.update { st ->
            st.copy(
                cancelDownloadCandidate = null,
                notice = StatusNotice("Đã huỷ tải xuống: ${track.title}")
            )
        }
    }

    fun deleteDownload(trackId: String) {
        viewModelScope.launch {
            downloadManager.delete(trackId)
            refreshDownloads()
        }
    }

    fun dismissError() {
        _ui.update { it.copy(error = null) }
    }

    private fun observeInstallCallbacks() {
        viewModelScope.launch {
            UpdateInstallBus.events.collect { ev ->
                val activeRelease = when (val st = _ui.value.updateState) {
                    is AppUpdateState.Installing -> st.release
                    is AppUpdateState.NeedsPermission -> st.release
                    is AppUpdateState.Available -> st.release
                    else -> null
                }
                when (ev) {
                    is InstallCallbackEvent.PendingUserAction -> {
                        _pendingInstallConfirmIntent.value = ev.confirmIntent
                        if (activeRelease != null) {
                            _ui.update {
                                it.copy(
                                    updateState = AppUpdateState.Installing(
                                        release = activeRelease,
                                        awaitingSystemConfirm = true
                                    )
                                )
                            }
                        }
                    }
                    is InstallCallbackEvent.Success -> {
                        lastDownloadedApk?.delete()
                        lastDownloadedApk = null
                        _pendingInstallConfirmIntent.value = null
                        _ui.update {
                            it.copy(
                                updateState = AppUpdateState.UpToDate(System.currentTimeMillis()),
                                notice = StatusNotice("Cập nhật ứng dụng thành công")
                            )
                        }
                    }
                    is InstallCallbackEvent.Aborted -> {
                        _pendingInstallConfirmIntent.value = null
                        _ui.update {
                            it.copy(
                                updateState = activeRelease?.let { rel -> AppUpdateState.Available(rel, dismissed = true) }
                                    ?: AppUpdateState.Error(ev.message, null)
                            )
                        }
                    }
                    is InstallCallbackEvent.Failed -> {
                        _pendingInstallConfirmIntent.value = null
                        _ui.update {
                            it.copy(updateState = AppUpdateState.Error(ev.message, activeRelease))
                        }
                    }
                }
            }
        }
    }

    private fun scheduleInitialUpdateCheck() {
        viewModelScope.launch {
            delay(2_500L)
            val st = _ui.value
            val now = System.currentTimeMillis()
            if (AppUpdater.shouldAutoCheck(now, st.lastUpdateCheckMs, st.settings.autoCheckUpdates)) {
                checkForUpdates(manual = false)
            }
        }
    }

    fun checkForUpdates(manual: Boolean = true) {
        val currentState = _ui.value.updateState
        if (currentState is AppUpdateState.Checking ||
            currentState is AppUpdateState.Downloading ||
            currentState is AppUpdateState.Verifying ||
            currentState is AppUpdateState.Installing
        ) return

        updateCheckJob?.cancel()
        updateCheckJob = viewModelScope.launch {
            _ui.update { it.copy(updateState = AppUpdateState.Checking) }
            val result = runCatching {
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    AppUpdater.fetchLatestRelease(http)
                }
            }
            val now = System.currentTimeMillis()
            result.onSuccess { rel ->
                prefs.edit().putLong("last_update_check_ms", now).apply()
                if (rel == null) {
                    _ui.update {
                        it.copy(
                            lastUpdateCheckMs = now,
                            updateState = AppUpdateState.UpToDate(now)
                        )
                    }
                } else {
                    _ui.update {
                        it.copy(
                            lastUpdateCheckMs = now,
                            updateState = AppUpdateState.Available(rel, dismissed = false)
                        )
                    }
                    if (!manual && _ui.value.settings.autoInstallUpdates) {
                        startUpdateDownload(rel)
                    }
                }
            }.onFailure { e ->
                if (e is CancellationException) return@onFailure
                if (manual) {
                    _ui.update {
                        it.copy(
                            updateState = AppUpdateState.Error(
                                "Không thể kiểm tra cập nhật: ${e.message ?: "lỗi mạng"}",
                                null
                            )
                        )
                    }
                } else {
                    _ui.update { it.copy(updateState = AppUpdateState.Idle) }
                }
            }
        }
    }

    fun startUpdateDownload(release: ReleaseInfo) {
        if (updateDownloadJob?.isActive == true) return
        updateDownloadJob = viewModelScope.launch {
            val ctx = getApplication<Application>()
            val destDir = java.io.File(ctx.cacheDir, "updates")
            _ui.update { it.copy(updateState = AppUpdateState.Downloading(release, 0)) }
            val downloaded = runCatching {
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    val file = AppUpdater.downloadAndVerifyFile(
                        http = http,
                        release = release,
                        destDir = destDir,
                        onProgress = { pct ->
                            _ui.update { st ->
                                if (st.updateState is AppUpdateState.Downloading) {
                                    st.copy(updateState = AppUpdateState.Downloading(release, pct))
                                } else st
                            }
                        },
                        onCallCreated = { call -> activeUpdateCall = call }
                    )
                    _ui.update { it.copy(updateState = AppUpdateState.Verifying(release)) }
                    val verifyRes = AppUpdater.verifyDownloadedApk(ctx, file)
                    verifyRes.getOrElse { err ->
                        file.delete()
                        throw err
                    }
                    file
                }
            }
            activeUpdateCall = null
            downloaded.onSuccess { apkFile ->
                lastDownloadedApk = apkFile
                if (!AppUpdater.canRequestPackageInstalls(ctx)) {
                    _ui.update {
                        it.copy(updateState = AppUpdateState.NeedsPermission(release, apkFile.absolutePath))
                    }
                    return@onSuccess
                }
                launchPackageInstaller(ctx, release, apkFile)
            }.onFailure { e ->
                if (e is CancellationException) {
                    _ui.update { it.copy(updateState = AppUpdateState.Available(release, dismissed = true)) }
                    return@onFailure
                }
                _ui.update {
                    it.copy(
                        updateState = AppUpdateState.Error(
                            e.message ?: "Tải hoặc xác minh bản cập nhật thất bại",
                            release
                        )
                    )
                }
            }
        }
    }

    private fun launchPackageInstaller(ctx: Application, release: ReleaseInfo, apkFile: java.io.File) {
        if (_ui.value.updateState is AppUpdateState.Installing) return
        _ui.update { it.copy(updateState = AppUpdateState.Installing(release, awaitingSystemConfirm = false)) }
        viewModelScope.launch {
            val res = runCatching {
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    AppUpdater.commitPackageInstallerSession(
                        context = ctx,
                        apkFile = apkFile,
                        autoInstall = _ui.value.settings.autoInstallUpdates
                    )
                }
            }
            res.onFailure { e ->
                _ui.update {
                    it.copy(
                        updateState = AppUpdateState.Error(
                            "Không thể khởi chạy trình cài đặt: ${e.message ?: "lỗi hệ thống"}",
                            release
                        )
                    )
                }
            }
        }
    }

    fun cancelUpdateDownload() {
        activeUpdateCall?.cancel()
        activeUpdateCall = null
        updateDownloadJob?.cancel()
        updateDownloadJob = null
        val cur = _ui.value.updateState
        if (cur is AppUpdateState.Downloading) {
            _ui.update { it.copy(updateState = AppUpdateState.Available(cur.release, dismissed = true)) }
        }
    }

    fun dismissUpdateDialog() {
        when (val st = _ui.value.updateState) {
            is AppUpdateState.Available -> _ui.update { it.copy(updateState = st.copy(dismissed = true)) }
            is AppUpdateState.Error -> _ui.update {
                it.copy(updateState = st.release?.let { r -> AppUpdateState.Available(r, dismissed = true) } ?: AppUpdateState.Idle)
            }
            is AppUpdateState.NeedsPermission -> _ui.update {
                it.copy(updateState = AppUpdateState.Available(st.release, dismissed = true))
            }
            else -> {}
        }
    }

    fun retryUpdate() {
        when (val st = _ui.value.updateState) {
            is AppUpdateState.Error -> {
                val rel = st.release
                if (rel != null) startUpdateDownload(rel) else checkForUpdates(manual = true)
            }
            is AppUpdateState.Available -> startUpdateDownload(st.release)
            else -> checkForUpdates(manual = true)
        }
    }

    fun onReturnFromInstallPermissionSettings() {
        val st = _ui.value.updateState as? AppUpdateState.NeedsPermission ?: return
        val ctx = getApplication<Application>()
        if (AppUpdater.canRequestPackageInstalls(ctx)) {
            val file = java.io.File(st.apkPath)
            if (file.isFile) {
                launchPackageInstaller(ctx, st.release, file)
            } else {
                startUpdateDownload(st.release)
            }
        }
    }

    fun consumePendingInstallConfirmIntent() {
        _pendingInstallConfirmIntent.value = null
    }

    override fun onCleared() {
        downloadJobs.keys.toList().forEach { downloadManager.cancel(it) }
        AutoMixDeckBridge.setOnPrimaryEnded(null)
        AutoMixDeckBridge.setQueueNavigation(null)
        connectivity.unregisterNetworkCallback(radioNetworkCallback)
        controller?.release()
        super.onCleared()
    }

    // Browse / Genres with 15-min SharedPreferences cache
    private val browseCacheTtlMs = 15L * 60L * 1000L

    fun loadBrowseIfNeeded() {
        val plat = _ui.value.platform
        val cur = if (plat == PlatformMode.SPOTIFY) _ui.value.spotifyBrowseSections else _ui.value.ytmBrowseSections
        if (cur.isNotEmpty()) return
        val key = if (plat == PlatformMode.SPOTIFY) "browse_cache_sp_v1" else "browse_cache_yt_v1"
        val tsKey = "${key}_ts"
        val cachedRaw = prefs.getString(key, null)
        val cachedAt = prefs.getLong(tsKey, 0L)
        if (!cachedRaw.isNullOrBlank() && System.currentTimeMillis() - cachedAt < browseCacheTtlMs) {
            val decoded = runCatching { cacheJson.decodeFromString<List<SpotifyBrowseSection>>(cachedRaw) }.getOrNull()
            if (!decoded.isNullOrEmpty()) {
                _ui.update {
                    if (plat == PlatformMode.SPOTIFY) it.copy(spotifyBrowseSections = decoded)
                    else it.copy(ytmBrowseSections = decoded)
                }
                return
            }
        }
        refreshBrowse(plat)
    }

    fun refreshBrowse(plat: PlatformMode = _ui.value.platform) {
        val isSp = plat == PlatformMode.SPOTIFY
        if (isSp && _ui.value.loadingSpotifyBrowse) return
        if (!isSp && _ui.value.loadingYtmBrowse) return
        _ui.update {
            if (isSp) it.copy(loadingSpotifyBrowse = true) else it.copy(loadingYtmBrowse = true)
        }
        viewModelScope.launch {
            val fetched = runCatching {
                if (isSp) spotify.fetchBrowseAll() else ytm.fetchMoodsAndGenres()
            }.getOrDefault(emptyList())
            if (fetched.isNotEmpty()) {
                val key = if (isSp) "browse_cache_sp_v1" else "browse_cache_yt_v1"
                runCatching {
                    prefs.edit()
                        .putString(key, cacheJson.encodeToString(fetched))
                        .putLong("${key}_ts", System.currentTimeMillis())
                        .apply()
                }
            }
            _ui.update {
                if (isSp) it.copy(
                    spotifyBrowseSections = fetched.ifEmpty { it.spotifyBrowseSections },
                    loadingSpotifyBrowse = false
                ) else it.copy(
                    ytmBrowseSections = fetched.ifEmpty { it.ytmBrowseSections },
                    loadingYtmBrowse = false
                )
            }
        }
    }

    fun loadBrowsePage(uri: String, fallbackTitle: String = "", force: Boolean = false) {
        if (!force && uri in _ui.value.browsePages) return
        if (uri in _ui.value.loadingBrowsePages) return
        _ui.update { it.copy(loadingBrowsePages = it.loadingBrowsePages + uri) }
        viewModelScope.launch {
            val page = runCatching {
                if (uri.startsWith("ytm:genre:")) ytm.fetchMoodGenrePage(uri, fallbackTitle)
                else spotify.fetchBrowsePage(uri, fallbackTitle)
            }.getOrNull()
            _ui.update { cur ->
                val nextPages = if (page != null) cur.browsePages + (uri to page) else cur.browsePages
                cur.copy(browsePages = nextPages, loadingBrowsePages = cur.loadingBrowsePages - uri)
            }
        }
    }

    private val pendingArtwork = mutableSetOf<String>()
    private val artworkSlots = Semaphore(4)

    fun hydrateBrowseArtwork(categories: List<SpotifyBrowseCategory>) {
        val pending = categories.filter { it.artworkUrl.isBlank() &&
            (it.uri.startsWith("ytm:genre:") || it.uri.startsWith("spotify:page:") || it.uri.startsWith("spotify:genre:")) &&
            pendingArtwork.add(it.uri) }
        pending.forEach { cat ->
            viewModelScope.launch {
                try {
                    val thumb = artworkSlots.withPermit {
                        if (cat.uri == "ytm:genre:vn_hub|") {
                            val result = ytm.search("nhạc Việt hot nhất")
                            result.playlists.firstNotNullOfOrNull { it.thumb?.takeIf(String::isNotBlank) }
                                ?: result.tracks.firstNotNullOfOrNull { it.thumb?.takeIf(String::isNotBlank) }
                        } else {
                            val page = if (cat.uri.startsWith("spotify:")) spotify.fetchBrowsePage(cat.uri, cat.title)
                                else ytm.fetchMoodGenrePage(cat.uri, cat.title)
                            page.shelves.firstNotNullOfOrNull { s -> s.cards.firstOrNull { !it.thumb.isNullOrBlank() }?.thumb }
                        }
                    }
                    if (thumb.isNullOrBlank()) return@launch
                    _ui.update { cur ->
                        fun updateArt(sections: List<SpotifyBrowseSection>) = sections.map { sec ->
                            sec.copy(categories = sec.categories.map { c ->
                                if (c.uri == cat.uri && c.artworkUrl.isBlank()) c.copy(artworkUrl = thumb) else c
                            })
                        }
                        cur.copy(ytmBrowseSections = updateArt(cur.ytmBrowseSections),
                            spotifyBrowseSections = updateArt(cur.spotifyBrowseSections))
                    }
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // Keep the category usable with its background color until a later retry.
                } finally {
                    pendingArtwork.remove(cat.uri)
                }
            }
        }
    }

    // Personal Library CRUD (.spotubeplaylist)
    fun showToast(message: String) { _ui.update { it.copy(notice = StatusNotice(message)) } }
    fun refreshPersonalPlaylists() = syncPersonalLibraryUi()
    fun nextPersonalPlaylistTitle(): String = activePersonalLibrary().nextTitle()
    fun setPersonalSort(sort: LibrarySortOrder) { _ui.update { it.copy(personalSort = sort) }; syncPersonalLibraryUi() }
    fun togglePersonalPinnedOnly() { _ui.update { it.copy(personalPinnedOnly = !it.personalPinnedOnly) }; syncPersonalLibraryUi() }
    fun openPersonalPlaylist(id: String) { _ui.update { it.copy(openPersonalPlaylistId = id) } }
    fun closePersonalPlaylist() { _ui.update { it.copy(openPersonalPlaylistId = null) } }
    fun openCreatePersonalPlaylist() { _ui.update { it.copy(personalPlaylistCreating = true, personalPlaylistEditing = null, personalDraftCover = null) } }
    fun openEditPersonalPlaylist(pl: PersonalPlaylist) { _ui.update { it.copy(personalPlaylistCreating = false, personalPlaylistEditing = pl, personalDraftCover = pl.cover) } }
    fun closePersonalPlaylistEditor() { _ui.update { it.copy(personalPlaylistCreating = false, personalPlaylistEditing = null, personalDraftCover = null) } }
    fun setPersonalDraftCoverBase64(b64: String) { _ui.update { it.copy(personalDraftCover = b64) } }
    fun clearPersonalDraftCover() { _ui.update { it.copy(personalDraftCover = null) } }
    fun openAddTrackToPersonal(track: TrackItem) { _ui.update { it.copy(addToPersonalTrack = track) } }
    fun closeAddToPersonal() { _ui.update { it.copy(addToPersonalTrack = null) } }
    fun openSharePersonalPlaylist(id: String) { _ui.update { it.copy(sharePersonalPlaylistId = id) } }
    fun closeSharePersonalPlaylist() { _ui.update { it.copy(sharePersonalPlaylistId = null) } }

    fun createPersonalPlaylist(title: String, desc: String, cover: String?) {
        val pl = activePersonalLibrary().createPlaylist(title, desc, cover)
        syncPersonalLibraryUi()
        _ui.update { it.copy(personalPlaylistCreating = false, personalDraftCover = null, openPersonalPlaylistId = pl.id) }
        showToast("Đã tạo \"${pl.title}\"")
    }

    fun saveEditedPersonalPlaylist(id: String, title: String, desc: String, cover: String?) {
        activePersonalLibrary().updateMetadata(id, title, desc, cover)
        syncPersonalLibraryUi()
        _ui.update { it.copy(personalPlaylistEditing = null, personalDraftCover = null) }
        showToast("Đã cập nhật playlist")
    }

    fun deletePersonalPlaylist(id: String) {
        activePersonalLibrary().deletePlaylist(id)
        syncPersonalLibraryUi()
        _ui.update { it.copy(openPersonalPlaylistId = null) }
        showToast("Đã xóa playlist")
    }

    fun togglePinPersonalPlaylist(id: String) {
        activePersonalLibrary().togglePin(id)
        syncPersonalLibraryUi()
    }

    fun addTrackToPersonalPlaylist(playlistId: String, track: TrackItem) {
        val ok = activePersonalLibrary().addTrack(playlistId, track)
        syncPersonalLibraryUi()
        showToast(if (ok) "Đã thêm bài hát" else "Bài hát đã có trong playlist")
    }

    fun removeTrackFromPersonalPlaylist(playlistId: String, index: Int) {
        val lib = activePersonalLibrary()
        val p = lib.data.playlists.firstOrNull { it.id == playlistId } ?: return
        if (index in p.tracks.indices) {
            val nextTracks = p.tracks.toMutableList().also { it.removeAt(index) }
            lib.saveItems(playlistId, nextTracks)
            syncPersonalLibraryUi()
        }
    }

    fun moveTrackInPersonalPlaylist(playlistId: String, from: Int, to: Int) {
        val lib = activePersonalLibrary()
        val p = lib.data.playlists.firstOrNull { it.id == playlistId } ?: return
        if (from in p.tracks.indices && to in p.tracks.indices) {
            val list = p.tracks.toMutableList()
            val item = list.removeAt(from)
            list.add(to, item)
            lib.saveItems(playlistId, list)
            syncPersonalLibraryUi()
        }
    }

    fun playPersonalPlaylist(playlist: PersonalPlaylist, startIndex: Int, shuffle: Boolean) {
        if (playlist.tracks.isEmpty()) return
        val list = if (shuffle) playlist.tracks.shuffled() else playlist.tracks
        val idx = if (shuffle) 0 else startIndex.coerceIn(0, list.size - 1)
        playQueue(list, idx)
    }

    fun importSpotubePlaylistBytes(bytes: ByteArray) {
        runCatching {
            val pl = activePersonalLibrary().importBytes(bytes)
            syncPersonalLibraryUi()
            _ui.update { it.copy(openPersonalPlaylistId = pl.id) }
            showToast("Đã nhập \"${pl.title}\"")
        }.onFailure { e ->
            showToast("Lỗi nhập playlist: ${e.message ?: "không hợp lệ"}")
        }
    }

    // ---- Spotify Podcasts (Local Redesign + Offline Downloads + Cloudflare KV offset sync) ----

    fun refreshPodcastDownloads() {
        val entries = podcastDownloads.listDownloaded()
        _ui.update {
            it.copy(
                podcastDownloadedEntries = entries,
                podcastDownloadedIds = entries.mapTo(HashSet()) { e -> e.episode.id }
            )
        }
    }

    private fun recentPodcasts(): List<SpotifyPodcastEpisode> = runCatching {
        Json.decodeFromString<List<SpotifyPodcastEpisode>>(prefs.getString("podcastRecent", null) ?: "[]")
    }.getOrDefault(emptyList())

    private var followingJob: Job? = null
    private var feedAt = 0L
    private var followingAt = 0L
    private var showJob: Job? = null
    private var podcastFeedJob: Job? = null
    private var homeFetchedAt = 0L
    private fun resetPodcastAccount() {
        followingJob?.cancel()
        podcastFeedJob?.cancel()
        showJob?.cancel()
        feedAt = 0
        followingAt = 0
        homeFetchedAt = 0
        prefs.edit().remove("cache_sp_home").apply()
        _ui.update { it.copy(podcastFollowing = emptyList(), podcastFollowingLoading = false,
            podcastFollowingFailed = false, podcastShowFollowing = false, podcastShowLoading = false,
            podcastFeed = SpotifyPodcastFeed(), podcastLoading = false, spotifyHome = SpotifyHomeResponse()) }
    }

    suspend fun podcastSuggestions(query: String) = podcastEngine.searchShows(query)
    suspend fun latestEpisodes(show: SpotifyPodcastShow) = podcastEngine.latestEpisodes(show)

    fun loadPodcastFeed(force: Boolean = false) {
        _ui.update { it.copy(podcastRecent = recentPodcasts()) }
        if (_ui.value.podcastLoading) return
        loadPodcastFollowing(force)
        if (!force && feedAt != 0L && android.os.SystemClock.elapsedRealtime() - feedAt < 120_000) return
        refreshPodcastDownloads()
        _ui.update { it.copy(podcastLoading = true) }
        podcastFeedJob = viewModelScope.launch {
            if (_ui.value.podcastFeed.episodes.isEmpty()) podcastEngine.cachedDiscovery()?.let { cached ->
                ensureActive()
                _ui.update { it.copy(podcastFeed = cached) }
            }
            val feed = runCatching { podcastEngine.homeFeed() }.getOrDefault(SpotifyPodcastFeed())
            ensureActive()
            if (feed.episodes.isNotEmpty()) feedAt = android.os.SystemClock.elapsedRealtime()
            _ui.update {
                it.copy(
                    podcastFeed = if (feed.episodes.isNotEmpty() || feed.shows.isNotEmpty()) feed else it.podcastFeed,
                    podcastLoading = false
                )
            }
        }
    }

    fun loadPodcastFollowing(force: Boolean = false) {
        if (!spotify.isSignedIn || followingJob?.isActive == true) return
        if (!force && followingAt != 0L && android.os.SystemClock.elapsedRealtime() - followingAt < 120_000) return
        _ui.update { it.copy(podcastFollowingLoading = true, podcastFollowingFailed = false) }
        followingJob = viewModelScope.launch {
            val list = runCatching { podcastEngine.followedShows() }.getOrNull()
            ensureActive()
            if (list != null) followingAt = android.os.SystemClock.elapsedRealtime()
            _ui.update { st -> st.copy(podcastFollowing = list ?: st.podcastFollowing,
                podcastFollowingLoading = false, podcastFollowingFailed = list == null,
                podcastShowFollowing = list?.any { it.id == st.podcastShow?.id } ?: st.podcastShowFollowing) }
        }
    }

    fun openPodcastShow(show: SpotifyPodcastShow) {
        loadPodcastFollowing()
        val isFollowing = _ui.value.podcastFollowing.any { it.id == show.id }
        _ui.update {
            it.copy(
                podcastShow = show,
                podcastShowEpisodes = it.podcastFeed.episodes.filter { ep -> ep.show?.id == show.id },
                podcastShowLoading = true,
                podcastShowFollowing = isFollowing
            )
        }
        showJob?.cancel()
        showJob = viewModelScope.launch {
            val res = runCatching { podcastEngine.showAndEpisodes(show.id, 0, 25) }.getOrNull()
            ensureActive()
            _ui.update {
                if (it.podcastShow?.id != show.id) it
                else if (res != null) it.copy(podcastShow = res.first, podcastShowEpisodes = res.second, podcastShowLoading = false)
                else it.copy(podcastShowLoading = false)
            }
        }
    }

    fun closePodcastShow() {
        showJob?.cancel()
        _ui.update { it.copy(podcastShow = null, podcastShowEpisodes = emptyList(), podcastShowLoading = false) }
    }

    fun toggleFollowPodcastShow(show: SpotifyPodcastShow) {
        if (followingJob?.isActive == true) return
        val next = _ui.value.podcastFollowing.none { it.id == show.id }
        _ui.update { it.copy(podcastFollowingLoading = true) }
        followingJob = viewModelScope.launch {
            val ok = runCatching { podcastEngine.setShowFollowed(show.id, next) }.getOrDefault(false)
            ensureActive()
            _ui.update { st ->
                val rows = if (!ok) st.podcastFollowing else if (next) listOf(show) + st.podcastFollowing
                    else st.podcastFollowing.filterNot { it.id == show.id }
                st.copy(podcastFollowing = rows, podcastFollowingLoading = false,
                    podcastShowFollowing = rows.any { it.id == st.podcastShow?.id })
            }
            if (ok) {
                showToast(if (next) "Đã theo dõi ${show.title}" else "Đã bỏ theo dõi ${show.title}")
            } else {
                showToast(if (spotify.isSignedIn) "Không cập nhật được danh sách theo dõi" else "Hãy đăng nhập Spotify để theo dõi podcast")
            }
        }
    }

    fun openPodcastShorts(episodes: List<SpotifyPodcastEpisode>, index: Int) {
        _ui.update { it.copy(podcastShorts = episodes, podcastShortsIndex = index.coerceIn(0, (episodes.size - 1).coerceAtLeast(0))) }
    }

    fun closePodcastShorts() {
        _ui.update { it.copy(podcastShorts = null) }
    }

    fun setPodcastPlayerOpen(open: Boolean) {
        _ui.update { it.copy(podcastPlayerOpen = open) }
    }

    fun enqueuePodcastEpisode(ep: SpotifyPodcastEpisode) {
        val current = _ui.value
        if (current.podcastActiveEpisode?.id == ep.id) { showToast("Tập này đang phát"); return }
        if (current.podcastQueue.any { it.id == ep.id }) { showToast("Tập đã có trong hàng đợi"); return }
        _ui.update { it.copy(podcastQueue = it.podcastQueue + ep) }
        showToast("Đã thêm \"${ep.title}\" vào hàng đợi podcast")
    }

    fun removePodcastQueueAt(index: Int) {
        _ui.update { cur ->
            if (index !in cur.podcastQueue.indices) cur
            else cur.copy(podcastQueue = cur.podcastQueue.toMutableList().also { it.removeAt(index) })
        }
    }

    fun movePodcastQueue(from: Int, to: Int) {
        _ui.update { cur ->
            if (from !in cur.podcastQueue.indices || to !in cur.podcastQueue.indices) cur
            else {
                val list = cur.podcastQueue.toMutableList()
                val item = list.removeAt(from)
                list.add(to, item)
                cur.copy(podcastQueue = list)
            }
        }
    }

    fun seekPodcastByDelta(deltaMs: Long) {
        val target = (_ui.value.positionMs + deltaMs).coerceAtLeast(0L)
        seekToMs(target)
    }

    fun setPodcastSpeed(speed: Float) {
        val clamped = speed.coerceIn(0.5f, 2.5f)
        _ui.update { it.copy(podcastSpeed = clamped) }
        controller?.setPlaybackSpeed(clamped)
    }

    fun snapPodcastTranscriptHere(cueStartSec: Double) {
        val ep = _ui.value.podcastActiveEpisode ?: return
        val posSec = _ui.value.positionMs / 1000.0
        val newOffset = (cueStartSec - posSec).coerceIn(-1800.0, 1800.0)
        alignment.record(posSec, newOffset)
        prefs.edit().putString("podcastAlignment:" + ep.id, Json.encodeToString(alignment)).apply()
        _ui.update { it.copy(podcastTranscriptOffsetSec = newOffset) }
        viewModelScope.launch {
            podcastTranscripts.saveCloudPodcastOffset(ep.id, newOffset, posSec)
        }
        showToast("Đã khớp lời thoại (${"%.1f".format(newOffset)}s)")
    }

    fun seekPodcastCue(start: Double) {
        seekToMs((alignment.seekTime(start, _ui.value.positionMs / 1000.0) * 1000).toLong())
    }

    fun savedClip(id: String): PodcastClipRange? = runCatching {
        Json.decodeFromString<PodcastClipRange>(prefs.getString("clip:" + id, null) ?: return null)
    }.getOrNull()

    fun saveClip(id: String, start: Int, end: Int) {
        if (start < 0 || end <= start) return
        prefs.edit().putString("clip:" + id, Json.encodeToString(PodcastClipRange(start, end))).apply()
        showToast("Đã lưu đoạn nghe trên máy")
    }

    fun previewPodcastClip(start: Long, end: Long) {
        if (end <= start || _ui.value.podcastActiveEpisode == null) return
        seekToMs(start)
        clipEndMs = end
        controller?.play()
    }

    fun playPodcastEpisode(episode: SpotifyPodcastEpisode) {
        podcastJob?.cancel()
        playJob?.cancel()
        activePlaySeq = playSeq.incrementAndGet()
        cancelMixState()
        clipEndMs = null
        controller?.pause()
        controller?.clearMediaItems()
        alignment = runCatching {
            Json.decodeFromString<TranscriptAlignment>(prefs.getString("podcastAlignment:" + episode.id, null) ?: "{}")
        }.getOrDefault(TranscriptAlignment())
        _ui.update {
            it.copy(
                podcastActiveEpisode = episode, nowPlayingOpen = false, positionMs = 0L, durationMs = episode.durationMs, isPlaying = false, isBuffering = false,
                podcastPlayerOpen = true,
                podcastTranscriptCues = emptyList(), podcastTranscriptSource = "", podcastTranscriptLoading = true,
                podcastTranscriptOffsetSec = 0.0,
                isResolving = true,
                error = null
            )
        }
        podcastJob = viewModelScope.launch {
            val localFile = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { podcastDownloads.localFileFor(episode.id) }
            val uriStr = localFile?.let { Uri.fromFile(it).toString() }
                ?: runCatching { podcastEngine.audioUrl(episode) }.getOrNull()
                ?: episode.shortVideoURL?.takeIf { it.startsWith("https://") }
            val mc = controller ?: withTimeoutOrNull(10000L) { controllerReady.await() }
            ensureActive()
            if (uriStr != null && mc != null) {
                val mediaItem = MediaItem.Builder()
                    .setMediaId("pod:${episode.id}")
                    .setUri(uriStr)
                    .setMediaMetadata(
                        MediaMetadata.Builder()
                            .setTitle(episode.title)
                            .setArtist(episode.show?.title ?: "Spotify Podcast")
                            .setArtworkUri((episode.artwork ?: episode.show?.artwork)?.let { Uri.parse(it) })
                            .build()
                    )
                    .build()
                mc.apply {
                    val saved = prefs.getLong("podcastResume:" + episode.id, 0L)
                    lastPodcastSave = if (saved > 0 && saved + 5000 < episode.durationMs && (localFile != null || episode.id.startsWith("rss-"))) saved else 0L
                    setMediaItem(mediaItem, lastPodcastSave)
                    setPlaybackSpeed(_ui.value.podcastSpeed)
                    prepare()
                    play()
                }
                val recent = (listOf(episode.copy(audioPreviewURL = null, previewURL = null, videoPreview = false)) +
                    recentPodcasts().filterNot { it.id == episode.id }).take(24)
                prefs.edit().putString("podcastRecent", Json.encodeToString(recent)).apply()
                _ui.update {
                    it.copy(
                        isResolving = false,
                        isPlaying = mc.isPlaying,
                        podcastRecent = recent,
                        podcastQueue = it.podcastQueue.filterNot { e -> e.id == episode.id },
                        durationMs = mc.duration.takeIf { d -> d > 0 } ?: episode.durationMs,
                        qualityBadge = if (localFile != null) "OFFLINE" else "PODCAST"
                    )
                }
            } else {
                _ui.update { it.copy(isResolving = false, podcastActiveEpisode = null, podcastPlayerOpen = false) }
                showToast("Không có nguồn phát cho tập này.")
                return@launch
            }
            launch {
                val point = runCatching { podcastTranscripts.fetchCloudPodcastOffset(episode.id) }.getOrNull()
                ensureActive()
                if (point != null && alignment.points.isEmpty()) alignment.record(point.second, point.first)
            }
            val bundle = runCatching { podcastTranscripts.fetchBest(episode, audio = localFile?.takeIf { _ui.value.settings.audioTranscription }) }.getOrNull()
            ensureActive()
            _ui.update { it.copy(podcastTranscriptCues = bundle?.cues.orEmpty(), podcastTranscriptSource = bundle?.source.orEmpty(), podcastTranscriptLoading = false) }
            if (localFile != null && bundle != null && bundle.cues.isNotEmpty() && bundle.source != "Cloud ASR") {
                val duration = episode.durationMs
                for (ms in listOf(10000L, duration / 2, duration - 45000L).distinct()) {
                    ensureActive()
                    if (!_ui.value.settings.audioTranscription) break
                    val at = ms / 1000.0
                    if (ms < 0 || ms + 20000 > duration || alignment.points.any { kotlin.math.abs(it.position - at) < 4 }) continue
                    val shift = runCatching { podcastTranscripts.measureOffset(localFile, bundle.cues, ms) }.getOrNull() ?: continue
                    ensureActive()
                    if (alignment.points.none { kotlin.math.abs(it.position - at) < 4 } && kotlin.math.abs(shift) <= 1800) {
                        alignment.transition(at, shift)
                        prefs.edit().putString("podcastAlignment:" + episode.id, Json.encodeToString(alignment)).apply()
                    }
                }
            }
        }
    }

    fun downloadPodcastEpisode(episode: SpotifyPodcastEpisode) {
        if (episode.id in _ui.value.podcastDownloadProgress) return
        _ui.update { it.copy(podcastDownloadProgress = it.podcastDownloadProgress + (episode.id to -1f)) }
        viewModelScope.launch {
            runCatching {
                val streamUrl = podcastEngine.audioUrl(episode) ?: error("Không có nguồn audio trực tiếp")
                podcastDownloads.download(episode, streamUrl) { p ->
                    _ui.update { cur -> cur.copy(podcastDownloadProgress = cur.podcastDownloadProgress + (episode.id to p)) }
                }
            }.onSuccess {
                _ui.update { cur -> cur.copy(podcastDownloadProgress = cur.podcastDownloadProgress - episode.id) }
                refreshPodcastDownloads()
                showToast("Đã tải offline \"${episode.title}\"")
            }.onFailure { e ->
                _ui.update { cur -> cur.copy(podcastDownloadProgress = cur.podcastDownloadProgress - episode.id) }
                showToast("Tải podcast thất bại: ${e.message ?: "lỗi mạng"}")
            }
        }
    }

    fun deletePodcastDownload(episodeId: String) {
        if (podcastDownloads.delete(episodeId)) {
            refreshPodcastDownloads()
            showToast("Đã xóa bản tải podcast")
        }
    }
}

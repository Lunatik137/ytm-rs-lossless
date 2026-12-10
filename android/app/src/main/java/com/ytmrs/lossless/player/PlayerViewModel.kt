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
import com.ytmrs.lossless.ui.ArtworkPalette
import com.ytmrs.lossless.ui.basePaletteFor
import com.ytmrs.lossless.ui.extractArtworkPalette
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.random.Random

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

    // Home, Library & Detail Navigation
    val ytmHome: YtmHomeResponse = YtmHomeResponse(),
    val spotifyHome: SpotifyHomeResponse = SpotifyHomeResponse(),
    val ytmLibrary: YtmLibraryResponse = YtmLibraryResponse(),
    val spotifyLibrary: SpotifyLibraryResponse = SpotifyLibraryResponse(),
    val collectionDetail: CollectionDetail? = null,
    val downloadedTracks: List<TrackItem> = emptyList(),
    val downloadProgress: Map<String, Float> = emptyMap(),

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
    val statusMessage: String? = null,

    // Playback state
    val queue: List<TrackItem> = emptyList(),
    val queueIndex: Int = -1,
    val isPlaying: Boolean = false,
    val isResolving: Boolean = false,
    val isBuffering: Boolean = false,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val qualityBadge: String = "",
    val sourceLabel: String = "",
    val lyrics: LyricsResponse = LyricsResponse(),
    val translatingLyrics: Boolean = false,
    val nowPlayingOpen: Boolean = false,
    val shuffleEnabled: Boolean = false,
    val repeatOne: Boolean = false,
    val likedIds: Set<String> = emptySet(),

    // Timers & A-B Loop
    val sleepTimerRemainingMs: Long = 0L,
    val sleepAfterCurrentTrack: Boolean = false,
    val abLoopStartMs: Long? = null,
    val abLoopEndMs: Long? = null
) {
    val currentTrack: TrackItem?
        get() = queue.getOrNull(queueIndex)

    val progressFraction: Float
        get() = if (durationMs > 0L) (positionMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f) else 0f

    val recentSearchEntries: List<RecentSearchEntry>
        get() = if (platform == PlatformMode.SPOTIFY) recentSearchEntriesSp else recentSearchEntriesYt
}

class PlayerViewModel(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("ytm_rs_android", Context.MODE_PRIVATE)
    private val cacheJson = Json { ignoreUnknownKeys = true; isLenient = true; encodeDefaults = true }

    private val http = OkHttpClient.Builder()
        .followRedirects(true)
        .followSslRedirects(true)
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .build()

    private val ytm = YtmEngine(http)
    private val spotify = SpotifyEngine(http, prefs)
    private val downloadManager = DownloadManager(app, http)
    private val losslessResolver = LosslessResolver(ytm, downloadManager, http)
    private val lyricsEngine = LyricsEngine(http)

    private val _ui = MutableStateFlow(AppUiState())
    val ui: StateFlow<AppUiState> = _ui.asStateFlow()

    private var controller: MediaController? = null
    private var suggestJob: Job? = null
    private var searchJob: Job? = null
    private var collectionJob: Job? = null
    private var searchSubmitted = false
    private var playJob: Job? = null
    private var probeJob: Job? = null
    private var paletteJob: Job? = null
    private var translateJob: Job? = null
    private val downloadJobs = HashMap<String, Job>()
    private val playSeq = AtomicLong(0L)
    private var activePlaySeq = 0L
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
    }

    init {
        restorePreferencesAndCaches()
        connectController()
        startTicker()
        refreshDownloads()
        refreshAll()
    }

    private fun restorePreferencesAndCaches() {
        val ytmCookie = prefs.getString("ytm_cookie", null)?.takeIf { it.isNotBlank() }
        val spDc = prefs.getString("spotify_sp_dc", null)?.takeIf { it.isNotBlank() }
        ytm.cookie = ytmCookie
        spotify.spDc = spDc

        val loadedSettings = AppSettings.load(prefs)
        AudioFxBridge.apply(loadedSettings)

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
                            if (_ui.value.isResolving && isPlaying) return
                            _ui.update { it.copy(isPlaying = isPlaying) }
                        }

                        override fun onPlaybackStateChanged(playbackState: Int) {
                            if (_ui.value.isResolving) return
                            val buffering = playbackState == Player.STATE_BUFFERING
                            val dur = mc.duration.takeIf { it > 0L }
                            _ui.update { st ->
                                st.copy(
                                    isBuffering = buffering,
                                    durationMs = dur ?: st.durationMs
                                )
                            }
                            if (playbackState == Player.STATE_ENDED) {
                                handleTrackEnded()
                            }
                        }

                        override fun onPlayerError(error: PlaybackException) {
                            _ui.update {
                                it.copy(
                                    isBuffering = false,
                                    isResolving = false,
                                    error = "Lỗi phát nhạc: ${error.localizedMessage ?: "không phát được luồng này"}"
                                )
                            }
                        }
                    })
                }
            },
            MoreExecutors.directExecutor()
        )
    }

    private fun startTicker() {
        viewModelScope.launch {
            while (isActive) {
                val st = _ui.value
                val mc = controller
                if (mc != null && !st.isResolving) {
                    val pos = mc.currentPosition.coerceAtLeast(0L)
                    val playerDur = mc.duration.takeIf { it > 0L }

                    // A-B Loop enforcement
                    val abA = st.abLoopStartMs
                    val abB = st.abLoopEndMs
                    if (abA != null && abB != null && abB > abA + 500L && pos >= abB && mc.isPlaying) {
                        mc.seekTo(abA)
                    }

                    _ui.update { cur ->
                        val fallbackDur = cur.currentTrack?.effectiveDurationSec?.toLong()?.times(1000L) ?: 0L
                        val dur = playerDur ?: cur.durationMs.takeIf { it > 0L } ?: fallbackDur
                        cur.copy(
                            positionMs = if (dur > 0L) pos.coerceIn(0L, dur) else pos,
                            durationMs = dur
                        )
                    }
                }

                // Sleep timer countdown
                if (st.sleepTimerRemainingMs > 0L) {
                    val nextRem = (st.sleepTimerRemainingMs - 250L).coerceAtLeast(0L)
                    if (nextRem == 0L) {
                        controller?.pause()
                        _ui.update { it.copy(sleepTimerRemainingMs = 0L, isPlaying = false) }
                    } else {
                        _ui.update { it.copy(sleepTimerRemainingMs = nextRem) }
                    }
                }
                delay(250)
            }
        }
    }

    private fun handleTrackEnded() {
        val st = _ui.value
        if (st.sleepAfterCurrentTrack) {
            _ui.update { it.copy(sleepAfterCurrentTrack = false, isPlaying = false) }
            return
        }
        if (st.repeatOne) {
            controller?.seekTo(0L)
            controller?.play()
            return
        }
        if (st.shuffleEnabled && st.queue.size > 1) {
            val nextIdx = Random.nextInt(st.queue.size)
            _ui.update { it.copy(queueIndex = nextIdx) }
            playCurrent()
            return
        }
        if (st.settings.autoplay) {
            nextTrack()
        } else {
            _ui.update { it.copy(isPlaying = false, positionMs = 0L) }
        }
    }

    fun updateSettings(transform: (AppSettings) -> AppSettings) {
        val prev = _ui.value.settings
        val next = transform(prev).clamped()
        AppSettings.save(prefs, next)
        AudioFxBridge.apply(next)
        if (prev.playbackSpeed != next.playbackSpeed) {
            controller?.setPlaybackSpeed(next.playbackSpeed)
        }
        _ui.update { st ->
            val updatedPalette = if (prev.dynamicColor != next.dynamicColor || prev.themePreset != next.themePreset) {
                basePaletteFor(st.platform, next.themePreset)
            } else {
                st.artworkPalette
            }
            st.copy(settings = next, artworkPalette = updatedPalette)
        }
        if ((prev.dynamicColor != next.dynamicColor && next.dynamicColor) ||
            (prev.themePreset != next.themePreset && next.dynamicColor)
        ) {
            refreshArtworkPalette(_ui.value.currentTrack?.thumb)
        }
        if (prev.lyricsTranslateLang != next.lyricsTranslateLang) {
            applyTranslationIfNeeded(_ui.value.currentTrack?.id, _ui.value.lyrics, next.lyricsTranslateLang)
        }
    }

    private fun refreshArtworkPalette(thumbUrl: String?) {
        val st = _ui.value
        val resolvedUrl = YtmEngine.upscaleThumb(thumbUrl, 720)
        if (!st.settings.dynamicColor || resolvedUrl.isNullOrBlank()) {
            _ui.update { it.copy(artworkPalette = basePaletteFor(it.platform, it.settings.themePreset)) }
            return
        }
        paletteJob?.cancel()
        paletteJob = viewModelScope.launch {
            val extracted = extractArtworkPalette(getApplication(), resolvedUrl)
            if (extracted != null && _ui.value.settings.dynamicColor) {
                _ui.update { it.copy(artworkPalette = extracted) }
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
        suggestJob?.cancel()
        searchJob?.cancel()
        collectionJob?.cancel()
        searchSubmitted = false
        _ui.update {
            val fallbackPal = basePaletteFor(to, it.settings.themePreset)
            it.copy(
                platform = to,
                searchQuery = "",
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
    }

    fun selectTab(tab: MainTab) {
        collectionJob?.cancel()
        _ui.update { it.copy(tab = tab, collectionDetail = null, loadingCollection = false, error = null) }
        when (tab) {
            MainTab.HOME -> loadHomeIfNeeded()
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
        ytm.cookie = cookie
        prefs.edit().putString("ytm_cookie", cookie).apply()
        _ui.update { it.copy(ytmSignedIn = ytm.isSignedIn, activeLogin = null, error = null) }
        loadHome(force = true)
        loadLibrary(force = true)
    }

    fun signOutGoogle() {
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
        spotify.spDc = spDc
        spotify.invalidateSession()
        prefs.edit().putString("spotify_sp_dc", spDc).apply()
        _ui.update { it.copy(spotifySignedIn = true, activeLogin = null, error = null) }
        loadHome(force = true)
        loadLibrary(force = true)
    }

    fun signOutSpotify() {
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
        _ui.update { it.copy(selectedSpotifyFilter = filter) }
    }

    fun refreshAll() {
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
        if (empty) loadHome(force = false)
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
        if (!force && _ui.value.loadingHome) return
        viewModelScope.launch {
            _ui.update { it.copy(loadingHome = true, error = null) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.home(mood)
                    PlatformMode.SPOTIFY -> spotify.home()
                }
            }.onSuccess { result ->
                _ui.update { st ->
                    when (result) {
                        is YtmHomeResponse -> {
                            runCatching {
                                prefs.edit().putString("cache_ytm_home", cacheJson.encodeToString(result)).apply()
                            }
                            st.copy(ytmHome = result, loadingHome = false)
                        }
                        is SpotifyHomeResponse -> {
                            runCatching {
                                prefs.edit().putString("cache_sp_home", cacheJson.encodeToString(result)).apply()
                            }
                            st.copy(spotifyHome = result, loadingHome = false)
                        }
                        else -> st.copy(loadingHome = false)
                    }
                }
            }.onFailure { e ->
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
        if (!force && _ui.value.loadingLibrary) return
        viewModelScope.launch {
            _ui.update { it.copy(loadingLibrary = true) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> {
                        val remoteLib = if (ytm.isSignedIn) ytm.library() else YtmLibraryResponse()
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
            _ui.update { it.copy(loadingLibrary = false) }
        }
    }

    fun openCard(card: CardItem) {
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
            delay(200)
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.suggestions(q)
                    PlatformMode.SPOTIFY -> spotify.suggestions(q)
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
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.search(q)
                    PlatformMode.SPOTIFY -> spotify.search(q)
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

    fun playQueue(tracks: List<TrackItem>, startIndex: Int = 0) {
        if (tracks.isEmpty()) return
        val idx = startIndex.coerceIn(0, tracks.lastIndex)
        _ui.update { it.copy(queue = tracks, queueIndex = idx) }
        playCurrent()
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
        _ui.update { it.copy(statusMessage = null) }
    }

    fun switchActiveSource(sourceId: AudioSourceId) {
        if (_ui.value.currentTrack == null) return
        val resumeMs = _ui.value.positionMs.takeIf { it > 1500L } ?: 0L
        playCurrent(sourceOverride = sourceId, seekToMsOnReady = resumeMs)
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
        seekToMsOnReady: Long = 0L
    ) {
        val track = _ui.value.currentTrack ?: return
        val mySeq = playSeq.incrementAndGet()
        activePlaySeq = mySeq

        playJob?.cancel()
        probeJob?.cancel()
        translateJob?.cancel()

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
                sourceLabel = if (sourceOverride != AudioSourceId.AUTO) sourceOverride.label else "",
                activeSourceOverride = sourceOverride,
                probingSources = false,
                availableSources = if (seekToMsOnReady > 0L) it.availableSources else emptyList(),
                resolveTrace = if (seekToMsOnReady > 0L) it.resolveTrace else emptyList(),
                lyrics = if (keepLyrics) it.lyrics else LyricsResponse(),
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
                    runCatching { lyricsEngine.fetch(track) }.onSuccess { lyr ->
                        if (activePlaySeq == mySeq && _ui.value.currentTrack?.id == track.id) {
                            _ui.update { it.copy(lyrics = lyr) }
                            applyTranslationIfNeeded(track.id, lyr, _ui.value.settings.lyricsTranslateLang)
                        }
                    }
                }
            }

            val settings = _ui.value.settings
            runCatching { losslessResolver.resolve(track, settings, sourceOverride) }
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
                    controller?.let { mc ->
                        mc.setMediaItem(itemBuilder.build())
                        mc.setPlaybackSpeed(_ui.value.settings.playbackSpeed)
                        mc.prepare()
                        if (seekToMsOnReady > 0L) {
                            mc.seekTo(seekToMsOnReady)
                        }
                        mc.play()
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
        if (trackId == null || base.lines.isEmpty() || lang == "off") {
            if (lang == "off" && base.lines.any { it.translation != null }) {
                _ui.update { st ->
                    st.copy(
                        translatingLyrics = false,
                        lyrics = st.lyrics.copy(lines = st.lyrics.lines.map { it.copy(translation = null) })
                    )
                }
            }
            return
        }
        translateJob = viewModelScope.launch {
            _ui.update { it.copy(translatingLyrics = true) }
            val translated = runCatching { lyricsEngine.translateLines(base.lines, lang) }.getOrNull()
            _ui.update { st ->
                if (st.currentTrack?.id == trackId && translated != null) {
                    st.copy(translatingLyrics = false, lyrics = st.lyrics.copy(lines = translated))
                } else {
                    st.copy(translatingLyrics = false)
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
        if (mc.isPlaying) mc.pause() else mc.play()
    }

    fun seekToFraction(frac: Float) {
        val dur = _ui.value.durationMs
        if (dur <= 0L) return
        val target = (frac.coerceIn(0f, 1f) * dur).toLong()
        controller?.seekTo(target)
        _ui.update { it.copy(positionMs = target) }
    }

    fun seekToMs(targetMs: Long) {
        val dur = _ui.value.durationMs
        val clamped = if (dur > 0L) targetMs.coerceIn(0L, dur) else targetMs.coerceAtLeast(0L)
        controller?.seekTo(clamped)
        _ui.update { it.copy(positionMs = clamped) }
    }

    fun nextTrack() {
        val st = _ui.value
        if (st.queueIndex + 1 < st.queue.size) {
            _ui.update { it.copy(queueIndex = st.queueIndex + 1) }
            playCurrent()
        }
    }

    fun prevTrack() {
        val st = _ui.value
        if (st.positionMs > 3_000L) {
            controller?.seekTo(0L)
            _ui.update { it.copy(positionMs = 0L) }
            return
        }
        if (st.queueIndex > 0) {
            _ui.update { it.copy(queueIndex = st.queueIndex - 1) }
            playCurrent()
        }
    }

    fun toggleShuffle() {
        _ui.update { it.copy(shuffleEnabled = !it.shuffleEnabled) }
    }

    fun toggleRepeatOne() {
        _ui.update { it.copy(repeatOne = !it.repeatOne) }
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
                    statusMessage = if (nowLiked) "Đã thêm vào Bài hát đã thích" else "Đã bỏ khỏi Bài hát đã thích"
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
                    statusMessage = if (nowLiked) "Đã thêm vào Bài hát đã thích" else "Đã bỏ khỏi Bài hát đã thích"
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

    fun downloadTrack(track: TrackItem) {
        if (track.id in _ui.value.downloadProgress) {
            requestCancelDownload(track)
            return
        }
        if (downloadManager.isDownloaded(track.id)) return
        _ui.update { it.copy(downloadProgress = it.downloadProgress + (track.id to -1f), error = null) }
        val job = viewModelScope.launch {
            runCatching {
                val active = _ui.value.activeAudio?.takeIf {
                    _ui.value.currentTrack?.id == track.id && !it.isLocal && it.url.isNotBlank()
                }
                val resolved = active ?: losslessResolver.resolve(track, _ui.value.settings).selected
                downloadManager.download(track, resolved) { frac ->
                    _ui.update { st ->
                        if (track.id in st.downloadProgress) {
                            st.copy(downloadProgress = st.downloadProgress + (track.id to frac))
                        } else st
                    }
                }
            }.onSuccess {
                downloadJobs.remove(track.id)
                refreshDownloads()
                _ui.update { st ->
                    st.copy(
                        downloadProgress = st.downloadProgress - track.id,
                        cancelDownloadCandidate = if (st.cancelDownloadCandidate?.id == track.id) null else st.cancelDownloadCandidate,
                        statusMessage = "Đã tải xong: ${track.title}"
                    )
                }
                launch {
                    delay(2800)
                    _ui.update { st ->
                        if (st.statusMessage?.contains(track.title) == true) st.copy(statusMessage = null) else st
                    }
                }
            }.onFailure { e ->
                downloadJobs.remove(track.id)
                _ui.update { st ->
                    st.copy(
                        downloadProgress = st.downloadProgress - track.id,
                        cancelDownloadCandidate = if (st.cancelDownloadCandidate?.id == track.id) null else st.cancelDownloadCandidate,
                        error = if (e is CancellationException) st.error else "Tải xuống thất bại: ${e.message ?: "lỗi kết nối"}"
                    )
                }
            }
        }
        downloadJobs[track.id] = job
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
        downloadManager.cancel(track.id)
        downloadJobs.remove(track.id)?.cancel()
        _ui.update { st ->
            st.copy(
                downloadProgress = st.downloadProgress - track.id,
                cancelDownloadCandidate = null,
                statusMessage = "Đã huỷ tải xuống: ${track.title}"
            )
        }
        viewModelScope.launch {
            delay(2500)
            _ui.update { st ->
                if (st.statusMessage == "Đã huỷ tải xuống: ${track.title}") st.copy(statusMessage = null) else st
            }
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

    override fun onCleared() {
        controller?.release()
        super.onCleared()
    }
}

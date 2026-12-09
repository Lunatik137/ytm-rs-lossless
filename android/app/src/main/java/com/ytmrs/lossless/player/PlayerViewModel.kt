package com.ytmrs.lossless.player

import android.app.Application
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.MoreExecutors
import com.ytmrs.lossless.data.*
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

data class AppUiState(
    val serverUrl: String = ApiClient.DEFAULT_BASE_URL,
    val connected: Boolean = false,
    val platform: PlatformMode = PlatformMode.YOUTUBE,
    val tab: MainTab = MainTab.HOME,
    val loadingHome: Boolean = false,
    val loadingLibrary: Boolean = false,
    val loadingSearch: Boolean = false,
    val error: String? = null,

    // Home & Library caches per platform
    val ytmHome: YtmHomeResponse = YtmHomeResponse(),
    val spotifyHome: SpotifyHomeResponse = SpotifyHomeResponse(),
    val ytmLibrary: YtmLibraryResponse = YtmLibraryResponse(),
    val spotifyLibrary: SpotifyLibraryResponse = SpotifyLibraryResponse(),

    // Search & live suggestions (isolated per platform)
    val searchQuery: String = "",
    val recentSearchesYt: List<String> = emptyList(),
    val recentSearchesSp: List<String> = emptyList(),
    val suggest: SuggestResponse = SuggestResponse(),
    val searchResults: SearchResponse? = null,

    // Playback state
    val queue: List<TrackItem> = emptyList(),
    val queueIndex: Int = -1,
    val isPlaying: Boolean = false,
    val isBuffering: Boolean = false,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val qualityBadge: String = "",
    val sourceLabel: String = "",
    val lyrics: LyricsResponse = LyricsResponse(),
    val nowPlayingOpen: Boolean = false,
    val likedIds: Set<String> = emptySet()
) {
    val currentTrack: TrackItem?
        get() = queue.getOrNull(queueIndex)

    val progressFraction: Float
        get() = if (durationMs > 0L) (positionMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f) else 0f

    val recentSearches: List<String>
        get() = if (platform == PlatformMode.SPOTIFY) recentSearchesSp else recentSearchesYt
}

class PlayerViewModel(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("ytm_rs_android", Context.MODE_PRIVATE)
    private val api = ApiClient(prefs.getString("server_url", ApiClient.DEFAULT_BASE_URL) ?: ApiClient.DEFAULT_BASE_URL)

    private val _ui = MutableStateFlow(AppUiState(serverUrl = api.baseUrl))
    val ui: StateFlow<AppUiState> = _ui.asStateFlow()

    private var controller: MediaController? = null
    private var suggestJob: Job? = null
    private var playJob: Job? = null

    init {
        connectController()
        startProgressTicker()
        refreshAll()
    }

    private fun connectController() {
        val ctx = getApplication<Application>()
        val token = SessionToken(ctx, ComponentName(ctx, PlaybackService::class.java))
        val future = MediaController.Builder(ctx, token).buildAsync()
        future.addListener(
            {
                runCatching { future.get() }.onSuccess { mc ->
                    controller = mc
                    mc.addListener(object : Player.Listener {
                        override fun onIsPlayingChanged(isPlaying: Boolean) {
                            _ui.update { it.copy(isPlaying = isPlaying) }
                        }

                        override fun onPlaybackStateChanged(playbackState: Int) {
                            val buffering = playbackState == Player.STATE_BUFFERING
                            val dur = mc.duration.takeIf { it > 0L }
                            _ui.update { st ->
                                st.copy(
                                    isBuffering = buffering,
                                    durationMs = dur ?: st.durationMs
                                )
                            }
                            if (playbackState == Player.STATE_ENDED) {
                                nextTrack()
                            }
                        }
                    })
                }
            },
            MoreExecutors.directExecutor()
        )
    }

    private fun startProgressTicker() {
        viewModelScope.launch {
            while (isActive) {
                val mc = controller
                if (mc != null) {
                    val pos = mc.currentPosition.coerceAtLeast(0L)
                    val playerDur = mc.duration.takeIf { it > 0L }
                    _ui.update { st ->
                        val fallbackDur = st.currentTrack?.effectiveDurationSec?.toLong()?.times(1000L) ?: 0L
                        val dur = playerDur ?: st.durationMs.takeIf { it > 0L } ?: fallbackDur
                        st.copy(
                            positionMs = if (dur > 0L) pos.coerceIn(0L, dur) else pos,
                            durationMs = dur
                        )
                    }
                }
                delay(250)
            }
        }
    }

    fun updateServerUrl(url: String) {
        val cleaned = url.trim().trimEnd('/')
        if (cleaned.isEmpty()) return
        api.baseUrl = cleaned
        prefs.edit().putString("server_url", cleaned).apply()
        _ui.update { it.copy(serverUrl = cleaned, error = null) }
        refreshAll()
    }

    fun switchPlatform(to: PlatformMode) {
        if (_ui.value.platform == to) return
        suggestJob?.cancel()
        _ui.update {
            it.copy(
                platform = to,
                searchQuery = "",
                suggest = SuggestResponse(),
                searchResults = null,
                error = null
            )
        }
        loadHomeIfNeeded()
        loadLibraryIfNeeded()
    }

    fun selectTab(tab: MainTab) {
        _ui.update { it.copy(tab = tab) }
        when (tab) {
            MainTab.HOME -> loadHomeIfNeeded()
            MainTab.LIBRARY -> loadLibraryIfNeeded()
            else -> {}
        }
    }

    fun setNowPlayingOpen(open: Boolean) {
        _ui.update { it.copy(nowPlayingOpen = open) }
    }

    fun refreshAll() {
        viewModelScope.launch {
            val ok = api.ping()
            _ui.update { it.copy(connected = ok, error = if (ok) null else "Cannot reach ${api.baseUrl} — start `ytm-rs --web` on your PC") }
            if (ok) {
                loadHome(force = true)
                loadLibrary(force = true)
            }
        }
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

    fun loadHome(force: Boolean = true) {
        val mode = _ui.value.platform
        if (!force && _ui.value.loadingHome) return
        viewModelScope.launch {
            _ui.update { it.copy(loadingHome = true, error = null) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> _ui.update { it.copy(ytmHome = api.ytmHome(), connected = true) }
                    PlatformMode.SPOTIFY -> _ui.update { it.copy(spotifyHome = api.spotifyHome(), connected = true) }
                }
            }.onFailure { e ->
                _ui.update { it.copy(error = e.message) }
            }
            _ui.update { it.copy(loadingHome = false) }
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
            _ui.update { it.copy(loadingLibrary = true, error = null) }
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> _ui.update { it.copy(ytmLibrary = api.ytmLibrary(), connected = true) }
                    PlatformMode.SPOTIFY -> _ui.update { it.copy(spotifyLibrary = api.spotifyLibrary(), connected = true) }
                }
            }.onFailure { e ->
                _ui.update { it.copy(error = e.message) }
            }
            _ui.update { it.copy(loadingLibrary = false) }
        }
    }

    fun onSearchQueryChanged(q: String) {
        _ui.update { it.copy(searchQuery = q) }
        suggestJob?.cancel()
        if (q.trim().isEmpty()) {
            _ui.update { it.copy(suggest = SuggestResponse(), searchResults = null) }
            return
        }
        val mode = _ui.value.platform
        suggestJob = viewModelScope.launch {
            delay(200)
            runCatching { api.suggest(mode, q) }.onSuccess { res ->
                if (_ui.value.platform == mode && _ui.value.searchQuery == q) {
                    _ui.update { it.copy(suggest = res) }
                }
            }
        }
    }

    fun submitSearch(query: String = _ui.value.searchQuery) {
        val q = query.trim()
        if (q.isEmpty()) return
        val mode = _ui.value.platform
        suggestJob?.cancel()
        _ui.update { st ->
            val updatedRecent = (listOf(q) + st.recentSearches.filterNot { it.equals(q, true) }).take(12)
            st.copy(
                searchQuery = q,
                loadingSearch = true,
                suggest = SuggestResponse(),
                recentSearchesYt = if (mode == PlatformMode.YOUTUBE) updatedRecent else st.recentSearchesYt,
                recentSearchesSp = if (mode == PlatformMode.SPOTIFY) updatedRecent else st.recentSearchesSp
            )
        }
        viewModelScope.launch {
            runCatching { api.search(mode, q) }
                .onSuccess { res ->
                    _ui.update { it.copy(searchResults = res, loadingSearch = false, error = null) }
                }
                .onFailure { e ->
                    _ui.update { it.copy(loadingSearch = false, error = e.message) }
                }
        }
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

    private fun playCurrent() {
        val track = _ui.value.currentTrack ?: return
        playJob?.cancel()
        val fallbackDur = track.effectiveDurationSec.toLong() * 1000L
        _ui.update {
            it.copy(
                isBuffering = true,
                positionMs = 0L,
                durationMs = fallbackDur,
                lyrics = LyricsResponse(),
                error = null
            )
        }
        playJob = viewModelScope.launch {
            // Fetch lyrics in parallel
            launch {
                runCatching { api.lyrics(track) }.onSuccess { lyr ->
                    if (_ui.value.currentTrack?.id == track.id) {
                        _ui.update { it.copy(lyrics = lyr) }
                    }
                }
            }
            runCatching { api.prepareStream(track) }
                .onSuccess { stream ->
                    if (_ui.value.currentTrack?.id != track.id) return@onSuccess
                    val dur = stream.durationMs.takeIf { it > 0L } ?: fallbackDur
                    _ui.update {
                        it.copy(
                            durationMs = dur,
                            qualityBadge = stream.qualityBadge(),
                            sourceLabel = stream.sourceLabel
                        )
                    }
                    val meta = MediaMetadata.Builder()
                        .setTitle(track.title)
                        .setArtist(track.artist)
                        .setAlbumTitle(track.album)
                        .setArtworkUri(track.thumb?.let(Uri::parse))
                        .build()
                    val item = MediaItem.Builder()
                        .setUri(stream.url)
                        .setMediaId(track.id)
                        .setMediaMetadata(meta)
                        .build()
                    controller?.let { mc ->
                        mc.setMediaItem(item)
                        mc.prepare()
                        mc.play()
                    }
                }
                .onFailure { e ->
                    _ui.update { it.copy(isBuffering = false, error = "Playback failed: ${e.message}") }
                }
        }
    }

    fun togglePlayPause() {
        val mc = controller ?: return
        if (mc.isPlaying) mc.pause() else mc.play()
    }

    fun seekToFraction(frac: Float) {
        val dur = _ui.value.durationMs
        if (dur <= 0L) return
        val target = (frac.coerceIn(0f, 1f) * dur).toLong()
        controller?.seekTo(target)
        _ui.update { it.copy(positionMs = target) }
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
            return
        }
        if (st.queueIndex > 0) {
            _ui.update { it.copy(queueIndex = st.queueIndex - 1) }
            playCurrent()
        }
    }

    fun toggleLike(track: TrackItem) {
        val nowLiked = track.id !in _ui.value.likedIds
        _ui.update { st ->
            st.copy(likedIds = if (nowLiked) st.likedIds + track.id else st.likedIds - track.id)
        }
        viewModelScope.launch {
            api.setLiked(track.id, nowLiked)
        }
    }

    override fun onCleared() {
        controller?.release()
        super.onCleared()
    }
}

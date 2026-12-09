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
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit
import kotlin.random.Random

data class AppUiState(
    val platform: PlatformMode = PlatformMode.YOUTUBE,
    val tab: MainTab = MainTab.HOME,
    val loadingHome: Boolean = false,
    val loadingLibrary: Boolean = false,
    val loadingSearch: Boolean = false,
    val loadingCollection: Boolean = false,
    val error: String? = null,

    // Account & Engine Settings (zero PC connection required)
    val ytmSignedIn: Boolean = false,
    val spotifySignedIn: Boolean = false,
    val qualityMode: AudioQualityMode = AudioQualityMode.AUTO_LOSSLESS,
    val activeLogin: PlatformMode? = null,
    val selectedYtmMood: String = "All",

    // Home, Library & Detail Navigation
    val ytmHome: YtmHomeResponse = YtmHomeResponse(),
    val spotifyHome: SpotifyHomeResponse = SpotifyHomeResponse(),
    val ytmLibrary: YtmLibraryResponse = YtmLibraryResponse(),
    val spotifyLibrary: SpotifyLibraryResponse = SpotifyLibraryResponse(),
    val collectionDetail: CollectionDetail? = null,
    val downloadedTracks: List<TrackItem> = emptyList(),
    val downloadingIds: Set<String> = emptySet(),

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
    val shuffleEnabled: Boolean = false,
    val repeatOne: Boolean = false,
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

    private val http = OkHttpClient.Builder()
        .followRedirects(true)
        .followSslRedirects(true)
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(25, TimeUnit.SECONDS)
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
    private var playJob: Job? = null

    init {
        restorePreferences()
        connectController()
        startProgressTicker()
        refreshDownloads()
        refreshAll()
    }

    private fun restorePreferences() {
        val ytmCookie = prefs.getString("ytm_cookie", null)?.takeIf { it.isNotBlank() }
        val spDc = prefs.getString("spotify_sp_dc", null)?.takeIf { it.isNotBlank() }
        ytm.cookie = ytmCookie
        spotify.spDc = spDc

        val qMode = runCatching {
            AudioQualityMode.valueOf(prefs.getString("quality_mode", AudioQualityMode.AUTO_LOSSLESS.name)!!)
        }.getOrDefault(AudioQualityMode.AUTO_LOSSLESS)

        val recentYt = prefs.getString("recent_yt", "")
            ?.split("\n")?.map { it.trim() }?.filter { it.isNotEmpty() }.orEmpty()
        val recentSp = prefs.getString("recent_sp", "")
            ?.split("\n")?.map { it.trim() }?.filter { it.isNotEmpty() }.orEmpty()

        _ui.update {
            it.copy(
                ytmSignedIn = ytm.isSignedIn,
                spotifySignedIn = spotify.isSignedIn,
                qualityMode = qMode,
                recentSearchesYt = recentYt,
                recentSearchesSp = recentSp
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
                                handleTrackEnded()
                            }
                        }

                        override fun onPlayerError(error: PlaybackException) {
                            _ui.update {
                                it.copy(
                                    isBuffering = false,
                                    error = "Stream error: ${error.localizedMessage ?: "playback failed"}"
                                )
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

    private fun handleTrackEnded() {
        val st = _ui.value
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
        nextTrack()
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
        _ui.update {
            it.copy(
                platform = to,
                searchQuery = "",
                suggest = SuggestResponse(),
                searchResults = null,
                collectionDetail = null,
                error = null
            )
        }
        loadHomeIfNeeded()
        loadLibraryIfNeeded()
    }

    fun selectTab(tab: MainTab) {
        _ui.update { it.copy(tab = tab, collectionDetail = null) }
        when (tab) {
            MainTab.HOME -> loadHomeIfNeeded()
            MainTab.LIBRARY -> {
                refreshDownloads()
                loadLibraryIfNeeded()
            }
            else -> {}
        }
    }

    fun setNowPlayingOpen(open: Boolean) {
        _ui.update { it.copy(nowPlayingOpen = open) }
    }

    fun setQualityMode(mode: AudioQualityMode) {
        prefs.edit().putString("quality_mode", mode.name).apply()
        _ui.update { it.copy(qualityMode = mode) }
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
        _ui.update { it.copy(ytmSignedIn = false, ytmLibrary = YtmLibraryResponse()) }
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
        _ui.update { it.copy(spotifySignedIn = false, spotifyLibrary = SpotifyLibraryResponse()) }
        if (_ui.value.platform == PlatformMode.SPOTIFY) {
            loadHome(force = true)
        }
    }

    fun selectYtmMood(mood: String) {
        if (_ui.value.selectedYtmMood == mood) return
        _ui.update { it.copy(selectedYtmMood = mood) }
        loadHome(force = true)
    }

    fun refreshAll() {
        loadHome(force = true)
        loadLibrary(force = true)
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
        val mood = _ui.value.selectedYtmMood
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
                        is YtmHomeResponse -> st.copy(ytmHome = result, loadingHome = false)
                        is SpotifyHomeResponse -> st.copy(spotifyHome = result, loadingHome = false)
                        else -> st.copy(loadingHome = false)
                    }
                }
            }.onFailure { e ->
                _ui.update { it.copy(loadingHome = false, error = e.message ?: "Failed to load Home") }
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
                        val lib = ytm.library()
                        val likedSet = lib.liked.map { it.id }.toSet()
                        _ui.update { it.copy(ytmLibrary = lib, likedIds = it.likedIds + likedSet) }
                    }
                    PlatformMode.SPOTIFY -> {
                        val lib = spotify.library()
                        val likedSet = lib.likedTracks.map { it.id }.toSet()
                        _ui.update { it.copy(spotifyLibrary = lib, likedIds = it.likedIds + likedSet) }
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
        _ui.update {
            it.copy(
                loadingCollection = true,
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
        viewModelScope.launch {
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.collection(card.id, card.kind, card.title, card.thumb)
                    PlatformMode.SPOTIFY -> spotify.collection(card.id, card.kind, card.title, card.thumb)
                }
            }.onSuccess { detail ->
                _ui.update { it.copy(collectionDetail = detail, loadingCollection = false) }
            }.onFailure { e ->
                _ui.update { it.copy(loadingCollection = false, error = e.message) }
            }
        }
    }

    fun closeCollection() {
        _ui.update { it.copy(collectionDetail = null, loadingCollection = false) }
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
            delay(220)
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.suggestions(q)
                    PlatformMode.SPOTIFY -> spotify.suggestions(q)
                }
            }.onSuccess { res ->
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
            val key = if (mode == PlatformMode.SPOTIFY) "recent_sp" else "recent_yt"
            prefs.edit().putString(key, updatedRecent.joinToString("\n")).apply()
            st.copy(
                searchQuery = q,
                loadingSearch = true,
                suggest = SuggestResponse(),
                recentSearchesYt = if (mode == PlatformMode.YOUTUBE) updatedRecent else st.recentSearchesYt,
                recentSearchesSp = if (mode == PlatformMode.SPOTIFY) updatedRecent else st.recentSearchesSp
            )
        }
        viewModelScope.launch {
            runCatching {
                when (mode) {
                    PlatformMode.YOUTUBE -> ytm.search(q)
                    PlatformMode.SPOTIFY -> spotify.search(q)
                }
            }.onSuccess { res ->
                _ui.update { it.copy(searchResults = res, loadingSearch = false, error = null) }
            }.onFailure { e ->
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
                qualityBadge = "Resolving...",
                sourceLabel = "",
                lyrics = LyricsResponse(),
                error = null
            )
        }
        playJob = viewModelScope.launch {
            launch {
                runCatching { lyricsEngine.fetch(track) }.onSuccess { lyr ->
                    if (_ui.value.currentTrack?.id == track.id) {
                        _ui.update { it.copy(lyrics = lyr) }
                    }
                }
            }

            val qualityMode = _ui.value.qualityMode
            runCatching { losslessResolver.resolve(track, qualityMode) }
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
                    val itemBuilder = MediaItem.Builder()
                        .setUri(stream.url)
                        .setMediaId(track.id)
                        .setMediaMetadata(meta)
                    if (stream.isHls) {
                        itemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)
                    }
                    controller?.let { mc ->
                        mc.setMediaItem(itemBuilder.build())
                        mc.prepare()
                        mc.play()
                    }
                }
                .onFailure { e ->
                    _ui.update {
                        it.copy(
                            isBuffering = false,
                            qualityBadge = "",
                            error = "Playback failed: ${e.message ?: "unknown error"}"
                        )
                    }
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

    fun toggleShuffle() {
        _ui.update { it.copy(shuffleEnabled = !it.shuffleEnabled) }
    }

    fun toggleRepeatOne() {
        _ui.update { it.copy(repeatOne = !it.repeatOne) }
    }

    fun toggleLike(track: TrackItem) {
        val nowLiked = track.id !in _ui.value.likedIds
        _ui.update { st ->
            st.copy(likedIds = if (nowLiked) st.likedIds + track.id else st.likedIds - track.id)
        }
        viewModelScope.launch {
            if (track.isSpotify) {
                spotify.setLiked(track.spotifyTrackId, nowLiked)
            } else {
                ytm.setLiked(track.id, nowLiked)
            }
        }
    }

    fun downloadTrack(track: TrackItem) {
        if (track.id in _ui.value.downloadingIds || downloadManager.isDownloaded(track.id)) return
        _ui.update { it.copy(downloadingIds = it.downloadingIds + track.id) }
        viewModelScope.launch {
            runCatching {
                val resolved = losslessResolver.resolve(track, _ui.value.qualityMode)
                downloadManager.download(track, resolved)
            }.onSuccess {
                refreshDownloads()
            }.onFailure { e ->
                _ui.update { it.copy(error = "Download failed: ${e.message}") }
            }
            _ui.update { it.copy(downloadingIds = it.downloadingIds - track.id) }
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

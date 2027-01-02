package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.ByteArrayInputStream
import java.net.URI
import java.security.MessageDigest
import javax.xml.parsers.SAXParserFactory
import org.xml.sax.Attributes
import org.xml.sax.helpers.DefaultHandler
import kotlin.math.abs
import kotlin.math.ceil

class YtmEngine(private val http: OkHttpClient) {
    @Volatile
    var cookie: String? = null

    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    private val jsonMime = "application/json; charset=utf-8".toMediaType()

    companion object {
        const val ORIGIN = "https://music.youtube.com"
        const val WEB_REMIX_VERSION = "1.20260401.01.00"
        const val CONSENT_COOKIE = "SOCS=CAISAiAD"
        const val VISIONOS_UA =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        const val IOS_PRODUCER_UA =
            "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"
        const val ANDROID_VR_UA =
            "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"

        private val MOOD_QUERIES = mapOf(
            "Relax" to "relax chill music mix",
            "Energize" to "energetic upbeat hits mix",
            "Workout" to "workout gym motivation music",
            "Focus" to "deep focus study instrumental music",
            "Commute" to "commute drive playlist hits"
        )

        private fun squareCrop(opts: String): Boolean {
            val parts = opts.split('-')
            if (parts.none { it == "p" || it == "c" }) return false
            if (parts.any { it.startsWith("s") && it.drop(1).toIntOrNull() != null }) return true
            val w = parts.firstNotNullOfOrNull { p -> if (p.startsWith("w")) p.drop(1).toIntOrNull() else null }
            val h = parts.firstNotNullOfOrNull { p -> if (p.startsWith("h")) p.drop(1).toIntOrNull() else null }
            return w != null && w == h
        }

        fun upscaleThumb(url: String?, px: Int = 720): String? {
            if (url.isNullOrBlank()) return url
            if (url.startsWith("https://i.scdn.co/") || url.startsWith("https://mosaic.scdn.co/") || url.startsWith("spotify:image:")) {
                return SpotifyArtwork.variants(url, px.coerceAtMost(500)).firstOrNull()
            }
            if (url.contains("googleusercontent.com") || url.contains("ggpht.com")) {
                val eq = url.lastIndexOf('=')
                if (eq > 0) {
                    val tail = url.substring(eq + 1)
                    if (!tail.contains('/')) {
                        val crop = if (squareCrop(tail)) "-p" else ""
                        return "${url.substring(0, eq)}=w$px-h$px$crop-l90-rj"
                    }
                }
            }
            if (url.contains("i.ytimg.com/vi/") || url.contains("i.ytimg.com/vi_webp/")) {
                val qIdx = url.indexOf('?')
                val base = if (qIdx >= 0) url.substring(0, qIdx) else url
                return when {
                    base.endsWith("/default.jpg") -> base.removeSuffix("/default.jpg") + "/hqdefault.jpg"
                    base.endsWith("/mqdefault.jpg") -> base.removeSuffix("/mqdefault.jpg") + "/hqdefault.jpg"
                    base.endsWith("/default.webp") -> base.removeSuffix("/default.webp") + "/hqdefault.webp"
                    base.endsWith("/mqdefault.webp") -> base.removeSuffix("/mqdefault.webp") + "/hqdefault.webp"
                    else -> url
                }
            }
            return url
        }
    }

    val isSignedIn: Boolean
        get() = extractSapisid(cookie) != null

    suspend fun home(mood: String = "All"): YtmHomeResponse = withContext(Dispatchers.IO) {
        // First fetch standard FEmusic_home so Quick Picks and home shelves load fast
        val body = buildJsonObject {
            put("browseId", "FEmusic_home")
        }
        val root = callWebRemix("browse", body)
        val shelves = mutableListOf<ShelfItem>()
        collectShelves(root, shelves)

        // If user selected a mood chip other than All, try matching a chip from the home header or augment via search
        if (mood != "All") {
            val moodParam = findMoodParam(root, mood)
            if (moodParam != null) {
                val moodRoot = callWebRemix(
                    "browse",
                    buildJsonObject {
                        put("browseId", "FEmusic_home")
                        put("params", moodParam)
                    }
                )
                val moodShelves = mutableListOf<ShelfItem>()
                collectShelves(moodRoot, moodShelves)
                if (moodShelves.isNotEmpty()) {
                    val quickPicks = moodShelves.flatMap { it.tracks }.distinctBy { it.id }.take(12)
                    return@withContext YtmHomeResponse(
                        quickPicks = quickPicks,
                        shelves = moodShelves.filter { it.cards.isNotEmpty() }
                    )
                }
            }
            val q = MOOD_QUERIES[mood]
            if (q != null) {
                val sr = search(q)
                return@withContext YtmHomeResponse(
                    quickPicks = sr.tracks.take(12),
                    shelves = listOfNotNull(
                        sr.playlists.takeIf { it.isNotEmpty() }?.let { ShelfItem("$mood Playlists", cards = it) },
                        sr.albums.takeIf { it.isNotEmpty() }?.let { ShelfItem("$mood Albums", cards = it) }
                    )
                )
            }
        }

        val quickPicks = shelves
            .flatMap { it.tracks }
            .distinctBy { it.id }
            .take(14)

        val cardShelves = shelves
            .filter { it.cards.isNotEmpty() || it.tracks.isNotEmpty() }
            .map { s ->
                if (s.cards.isNotEmpty()) s
                else ShelfItem(
                    title = s.title,
                    cards = s.tracks.map { t ->
                        CardItem(
                            title = t.title,
                            subtitle = t.artist,
                            thumb = t.thumb,
                            kind = "song",
                            id = t.id,
                            track = t
                        )
                    },
                    tracks = s.tracks
                )
            }

        YtmHomeResponse(
            quickPicks = quickPicks,
            shelves = cardShelves
        )
    }

    suspend fun radio(videoId: String, limit: Int = 50): List<TrackItem> = withContext(Dispatchers.IO) {
        if (isSignedIn) {
            val signed = runCatching { radioPages(videoId, limit, true) }.getOrDefault(emptyList())
            if (signed.isNotEmpty()) return@withContext signed
        }
        radioPages(videoId, limit, false)
    }

    private fun radioPages(videoId: String, limit: Int, signedIn: Boolean): List<TrackItem> {
        val root = callWebRemix("next", buildJsonObject {
            put("playlistId", "RDAMVM$videoId")
            put("params", "wAEB8gECeAE%3D")
            put("enablePersistentPlaylistPanel", true)
            put("isAudioOnly", true)
            put("tunerSettingValue", "AUTOMIX_SETTING_NORMAL")
        }, signedIn = signedIn)
        val tabs = root["contents"].objOrNull?.get("singleColumnMusicWatchNextResultsRenderer").objOrNull
            ?.get("tabbedRenderer").objOrNull?.get("watchNextTabbedResultsRenderer").objOrNull?.get("tabs").arrOrNull
        val panel = tabs?.firstOrNull().objOrNull?.get("tabRenderer").objOrNull?.get("content").objOrNull
            ?.get("musicQueueRenderer").objOrNull?.get("content").objOrNull?.get("playlistPanelRenderer").objOrNull
        val tracks = parseRadioPanel(panel).toMutableList()
        val seen = hashSetOf<String>()
        var page = panel
        while (true) {
            if (tracks.asSequence().map { it.id }.filter { it != videoId }.distinct().count() >= limit) break
            val token = page?.get("continuations").arrOrNull?.firstOrNull().objOrNull
                ?.get("nextRadioContinuationData").objOrNull?.get("continuation").primOrNull?.contentOrNull
            if (token == null || !seen.add(token)) break
            val next = runCatching { callWebRemix("next", buildJsonObject {
                put("continuation", token)
                put("enablePersistentPlaylistPanel", true)
                put("isAudioOnly", true)
            }, signedIn = signedIn) }.getOrNull() ?: break
            page = next["continuationContents"].objOrNull?.get("playlistPanelContinuation").objOrNull
            val added = parseRadioPanel(page)
            val existingIds = tracks.mapTo(hashSetOf()) { it.id }
            if (added.none { it.id !in existingIds }) break
            tracks.addAll(added)
        }
        return tracks.distinctBy { it.id }.filter { it.id != videoId }.take(limit)
    }

    private fun parseRadioPanel(panel: JsonObject?): List<TrackItem> =
        panel?.get("contents").arrOrNull.orEmpty().mapNotNull { item ->
            val row = item.objOrNull ?: return@mapNotNull null
            val video = row["playlistPanelVideoRenderer"].objOrNull ?: row["playlistPanelVideoWrapperRenderer"].objOrNull
                ?.get("primaryRenderer").objOrNull?.get("playlistPanelVideoRenderer").objOrNull ?: return@mapNotNull null
            val id = video["videoId"].primOrNull?.contentOrNull ?: return@mapNotNull null
            TrackItem(id = id, title = runsText(video["title"]), artist = cleanArtistSub(runsText(video["longBylineText"])),
                thumb = lastThumb(video["thumbnail"]), durationSec = parseDurationFromSub(runsText(video["lengthText"])))
        }

    internal fun publicTerms(payload: String): List<SuggestTerm> {
        val results = json.parseToJsonElement(payload).arrOrNull?.getOrNull(1)?.arrOrNull ?: return emptyList()
        return results.mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content?.trim() }
            .filter { it.isNotEmpty() }.distinctBy { it.lowercase() }.take(8).map { SuggestTerm(text = it) }
    }

    suspend fun suggestions(query: String): SuggestResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SuggestResponse()
        val body = buildJsonObject { put("input", q) }
        val terms = mutableListOf<SuggestTerm>()
        val hits = mutableListOf<CardItem>()
        for (signed in listOf(isSignedIn, false).distinct()) {
            ensureActive()
            val root = runCatching { callWebRemix("music/get_search_suggestions", body, signedIn = signed) }
                .onFailure { ensureActive() }.getOrNull() ?: continue
            collectSuggestions(root, terms, hits)
            if (terms.isNotEmpty() || hits.isNotEmpty()) break
        }
        if (terms.isEmpty() && hits.isEmpty()) {
            ensureActive()
            val encoded = java.net.URLEncoder.encode(q, "UTF-8")
            val req = Request.Builder().url("https://suggestqueries-clients6.youtube.com/complete/search?client=firefox&ds=yt&hl=vi&q=$encoded").build()
            runCatching {
                val call = http.newCall(req)
                call.timeout().timeout(2, java.util.concurrent.TimeUnit.SECONDS)
                call.execute().use { response ->
                    if (response.isSuccessful) terms.addAll(publicTerms(response.body?.string().orEmpty()))
                }
            }.onFailure { ensureActive() }
        }
        SuggestResponse(
            suggestions = terms.distinctBy { it.text.lowercase() }.take(8),
            hits = hits.take(6)
        )
    }

    // Match the independent first-page shelves in src/ytm.rs. A failed shelf must not hide the rest.
    suspend fun searchResults(query: String): SearchResponse = coroutineScope {
        val q = query.trim()
        if (q.isEmpty()) return@coroutineScope SearchResponse()
        fun page(filter: String) = async(Dispatchers.IO) {
            runCatching {
                val root = callWebRemix("search", buildJsonObject { put("query", q); put("params", filter) })
                val shelves = mutableListOf<ShelfItem>()
                collectShelves(root, shelves)
                shelves
            }.onFailure { ensureActive() }.getOrDefault(emptyList())
        }
        val songs = async { runCatching { search(q, songsOnly = true) }.onFailure { ensureActive() } }
        val videos = page("EgWKAQIQAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D")
        val artists = page("EgWKAQIgAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D")
        val albums = page("EgWKAQIYAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D")
        val playlists = page("EgeKAQQoADgBahIQAxAEEAkQDhAKEAUQERAQEBU%3D")
        val community = page("EgeKAQQoAEABahIQAxAEEAkQDhAKEAUQERAQEBU%3D")
        val songsPage = songs.await().getOrNull()
        val fallback = if (songsPage?.tracks.isNullOrEmpty()) runCatching { search(q) }.onFailure { ensureActive() } else null
        val tracks = songsPage?.tracks.orEmpty().ifEmpty { fallback?.getOrNull()?.tracks.orEmpty() }
        fun List<ShelfItem>.cardsOf(kind: String) = flatMap { it.cards }.filter { it.kind == kind }.distinctBy { it.id }
        val artistRows = artists.await().cardsOf("artist").ifEmpty { fallback?.getOrNull()?.artists.orEmpty() }
        val top = artistRows.firstOrNull()?.takeIf { it.title.equals(q, true) }
            ?: tracks.firstOrNull()?.let { CardItem(it.title, it.artist, it.thumb, "song", it.id, track = it) }
        val result = SearchResponse(query = q, tracks = tracks, top = listOfNotNull(top), artists = artistRows,
            videos = videos.await().flatMap { it.tracks }.distinctBy { it.id }.map { it.copy(youtubeVideoOnly = true) },
            albums = albums.await().cardsOf("album").ifEmpty { fallback?.getOrNull()?.albums.orEmpty() },
            playlists = playlists.await().cardsOf("playlist").ifEmpty { fallback?.getOrNull()?.playlists.orEmpty() },
            community = community.await().cardsOf("playlist"))
        if (songsPage == null && fallback?.isFailure == true && result.videos.isEmpty() && result.artists.isEmpty() &&
            result.albums.isEmpty() && result.playlists.isEmpty() && result.community.isEmpty()) fallback.getOrThrow()
        result
    }

    suspend fun search(query: String, songsOnly: Boolean = false): SearchResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SearchResponse()
        val root = callWebRemix(
            "search",
            buildJsonObject {
                put("query", q)
                if (songsOnly) put("params", "EgWKAQIIAWoQEAMQBBAJEAoQBRAREBAQFQ%3D%3D")
            }
        )
        if (songsOnly) {
            val songs = mutableListOf<TrackItem>()
            collectAllTracks(root, songs)
            return@withContext SearchResponse(query = q, tracks = songs.distinctBy { it.id })
        }
        val shelves = mutableListOf<ShelfItem>()
        collectShelves(root, shelves)

        // Also grab top card / musicCardShelfRenderer if present
        val topHits = mutableListOf<TrackItem>()
        collectCardShelfTracks(root, topHits)

        val tracks = mutableListOf<TrackItem>()
        val albums = mutableListOf<CardItem>()
        val artists = mutableListOf<CardItem>()
        val playlists = mutableListOf<CardItem>()

        tracks.addAll(topHits)
        for (shelf in shelves) {
            val tLower = shelf.title.lowercase()
            for (tr in shelf.tracks) {
                when {
                    tLower.contains("artist") -> artists.add(
                        CardItem(title = tr.title, subtitle = tr.artist.ifBlank { "Artist" }, thumb = tr.thumb, kind = "artist", id = tr.id, round = true)
                    )
                    tLower.contains("album") -> albums.add(
                        CardItem(title = tr.title, subtitle = tr.artist, thumb = tr.thumb, kind = "album", id = tr.id)
                    )
                    tLower.contains("playlist") -> playlists.add(
                        CardItem(title = tr.title, subtitle = tr.artist, thumb = tr.thumb, kind = "playlist", id = tr.id)
                    )
                    else -> if (tr.id.isNotBlank() && !tr.id.startsWith("UC") && !tr.id.startsWith("MPRE") && !tr.id.startsWith("VL")) {
                        tracks.add(tr)
                    }
                }
            }
            for (c in shelf.cards) {
                when (c.kind.lowercase()) {
                    "artist" -> artists.add(c.copy(round = true))
                    "album" -> albums.add(c)
                    "playlist" -> playlists.add(c)
                    "song", "video" -> c.track?.let { tracks.add(it) }
                }
            }
        }

        // Also scan any responsive items outside titled shelves (e.g. mixed top results)
        if (tracks.isEmpty()) {
            collectAllTracks(root, tracks)
        }

        SearchResponse(
            query = q,
            tracks = tracks.distinctBy { it.id }.take(25),
            albums = albums.distinctBy { it.id.ifBlank { it.title } }.take(15),
            artists = artists.distinctBy { it.id.ifBlank { it.title } }.take(12),
            playlists = playlists.distinctBy { it.id.ifBlank { it.title } }.take(15)
        )
    }

    suspend fun library(): YtmLibraryResponse = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext YtmLibraryResponse()

        val likedRoot = runCatching {
            callWebRemix("browse", buildJsonObject { put("browseId", "FEmusic_liked_videos") })
        }.getOrNull()
        val liked = mutableListOf<TrackItem>()
        if (likedRoot != null) collectAllTracks(likedRoot, liked)

        val plRoot = runCatching {
            callWebRemix("browse", buildJsonObject { put("browseId", "FEmusic_liked_playlists") })
        }.getOrNull()
        val playlists = mutableListOf<CardItem>()
        if (plRoot != null) collectTwoRowCards(plRoot, playlists, defaultKind = "playlist")

        YtmLibraryResponse(
            liked = liked.distinctBy { it.id },
            playlists = playlists.distinctBy { it.id }.filterNot { it.id == "LM" }
        )
    }

    suspend fun collection(
        browseId: String,
        kind: String,
        fallbackTitle: String,
        fallbackThumb: String?
    ): CollectionDetail = withContext(Dispatchers.IO) {
        val root = callWebRemix("browse", buildJsonObject { put("browseId", browseId) })
        val tracks = mutableListOf<TrackItem>()
        val shelf = if (kind.equals("playlist", true)) {
            findPlaylistShelf(root, "musicPlaylistShelfRenderer") ?: findPlaylistShelf(root, "musicShelfRenderer")
        } else null
        collectAllTracks(shelf ?: root, tracks)
        if (shelf != null) {
            val seen = mutableSetOf<String>()
            val mixLimit = if (browseId.removePrefix("VL").startsWith("RD")) 500 else Int.MAX_VALUE
            var token = playlistToken(shelf["contents"]?.arrOrNull.orEmpty(), shelf)
            while (token != null && tracks.size < mixLimit) {
                ensureActive()
                check(seen.add(token)) { "YouTube Music lặp lại một trang của danh sách phát" }
                val pageToken = token
                val response = callWebRemix("browse", buildJsonObject { put("continuation", pageToken) })
                val appended = response["onResponseReceivedActions"]?.arrOrNull.orEmpty().firstNotNullOfOrNull {
                    it.objOrNull?.get("appendContinuationItemsAction")?.objOrNull?.get("continuationItems")?.arrOrNull
                }
                val continuations = response["continuationContents"]?.objOrNull
                val nextShelf = continuations?.get("musicPlaylistShelfContinuation")?.objOrNull
                    ?: continuations?.get("musicShelfContinuation")?.objOrNull
                val rows = appended ?: nextShelf?.get("contents")?.arrOrNull
                    ?: error("YouTube Music trả về danh sách phát chưa đầy đủ")
                rows.forEach { collectAllTracks(it, tracks) }
                token = playlistToken(rows, nextShelf)
            }
            if (tracks.size > mixLimit) tracks.subList(mixLimit, tracks.size).clear()
        }

        val headerTitle = findHeaderText(root, "title") ?: fallbackTitle
        val headerSubtitle = findHeaderText(root, "subtitle") ?: kind.replaceFirstChar { it.uppercase() }
        val headerThumb = findFirstThumb(root) ?: fallbackThumb

        CollectionDetail(
            id = browseId,
            kind = kind,
            title = headerTitle,
            subtitle = headerSubtitle,
            thumb = headerThumb,
            tracks = tracks.distinctBy { it.playlistEntryId ?: it.id },
            platform = PlatformMode.YOUTUBE
        )
    }

    private fun findPlaylistShelf(node: JsonElement, renderer: String): JsonObject? = when (node) {
        is JsonObject -> node[renderer]?.objOrNull
            ?: node.values.firstNotNullOfOrNull { findPlaylistShelf(it, renderer) }
        is JsonArray -> node.firstNotNullOfOrNull { findPlaylistShelf(it, renderer) }
        else -> null
    }

    private fun playlistToken(rows: List<JsonElement>, shelf: JsonObject?): String? =
        rows.firstNotNullOfOrNull { row ->
            row.objOrNull?.get("continuationItemRenderer")?.objOrNull
                ?.get("continuationEndpoint")?.objOrNull
                ?.get("continuationCommand")?.objOrNull?.get("token")?.primOrNull?.contentOrNull
        } ?: shelf?.get("continuations")?.arrOrNull?.firstNotNullOfOrNull { continuation ->
            continuation.objOrNull?.get("nextContinuationData")?.objOrNull
                ?.get("continuation")?.primOrNull?.contentOrNull
        }

    suspend fun createPlaylist(name: String, track: TrackItem): CardItem = withContext(Dispatchers.IO) {
        check(isSignedIn) { "Hãy đăng nhập YouTube Music" }
        val title = name.trim()
        val videoId = track.id.removePrefix("yt:")
        require(title.isNotEmpty() && '<' !in title && '>' !in title) { "Nhập tên playlist không chứa < hoặc >" }
        require(!track.isSpotify && videoId.matches(Regex("[A-Za-z0-9_-]{11}"))) { "Bài hát chưa có mã YouTube Music hợp lệ" }
        val result = callWebRemix("playlist/create", buildJsonObject {
            put("title", title)
            put("description", "")
            put("privacyStatus", "PRIVATE")
            put("videoIds", buildJsonArray { add(kotlinx.serialization.json.JsonPrimitive(videoId)) })
        })
        val status = result["status"]?.primOrNull?.contentOrNull
        check(status == null || status == "STATUS_SUCCEEDED") { "YouTube Music chưa tạo playlist" }
        val playlistId = result["playlistId"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() }
            ?: error("YouTube Music chưa trả về mã playlist")
        val browseId = if (playlistId.startsWith("VL")) playlistId else "VL$playlistId"
        CardItem(title = title, kind = "playlist", id = browseId)
    }

    suspend fun editPlaylist(id: String, action: JsonObject) = withContext(Dispatchers.IO) {
        check(isSignedIn) { "Hãy đăng nhập YouTube Music" }
        val result = callWebRemix("browse/edit_playlist", buildJsonObject {
            put("playlistId", id.removePrefix("VL"))
            put("actions", buildJsonArray { add(action) })
        })
        check(result["status"]?.primOrNull?.contentOrNull == "STATUS_SUCCEEDED") { "YouTube Music chưa lưu thay đổi" }
    }

    suspend fun fetchLyrics(videoId: String): String? = withContext(Dispatchers.IO) {
        val cleanId = videoId.removePrefix("yt:").trim()
        if (cleanId.isBlank()) return@withContext null
        val nextBody = buildJsonObject {
            put("videoId", cleanId)
            put("isAudioOnly", true)
        }
        val nextRoot = runCatching { callWebRemix("next", nextBody, signedIn = isSignedIn) }.getOrNull()
            ?: runCatching { if (isSignedIn) callWebRemix("next", nextBody, signedIn = false) else null }.getOrNull()
            ?: return@withContext null
        val tabs = nextRoot["contents"].objOrNull
            ?.get("singleColumnMusicWatchNextResultsRenderer").objOrNull
            ?.get("tabbedRenderer").objOrNull
            ?.get("watchNextTabbedResultsRenderer").objOrNull
            ?.get("tabs").arrOrNull.orEmpty()
        val lyricsBrowseId = tabs.firstNotNullOfOrNull { tab ->
            tab.objOrNull
                ?.get("tabRenderer").objOrNull
                ?.get("endpoint").objOrNull
                ?.get("browseEndpoint").objOrNull
                ?.get("browseId")?.primOrNull?.contentOrNull
                ?.takeIf { it.startsWith("MPLYt") }
        } ?: return@withContext null

        val browseBody = buildJsonObject { put("browseId", lyricsBrowseId) }
        val browseRoot = runCatching { callWebRemix("browse", browseBody, signedIn = isSignedIn) }.getOrNull()
            ?: runCatching { if (isSignedIn) callWebRemix("browse", browseBody, signedIn = false) else null }.getOrNull()
            ?: return@withContext null
        val sectionItems = browseRoot["contents"].objOrNull
            ?.get("sectionListRenderer").objOrNull
            ?.get("contents").arrOrNull.orEmpty()
        sectionItems.firstNotNullOfOrNull { item ->
            val desc = item.objOrNull
                ?.get("musicDescriptionShelfRenderer").objOrNull
                ?.get("description")
            runsText(desc).trim().takeIf { it.isNotBlank() }
        }
    }

    suspend fun setLiked(videoId: String, like: Boolean): Boolean = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext false
        val cleanId = videoId.removePrefix("yt:").trim()
        if (cleanId.isBlank()) return@withContext false
        val endpoint = if (like) "like/like" else "like/removelike"
        runCatching {
            callWebRemix(
                endpoint,
                buildJsonObject {
                    put("target", buildJsonObject { put("videoId", cleanId) })
                }
            )
            true
        }.getOrDefault(false)
    }

    suspend fun resolveAudioStream(videoId: String): ResolvedAudio = withContext(Dispatchers.IO) {
        val cleanId = videoId.removePrefix("yt:").trim()
        require(cleanId.isNotBlank()) { "Missing YouTube video ID" }

        // 1. VISIONOS client (matches PC desktop primary client)
        val visionBody = buildJsonObject {
            put("videoId", cleanId)
            put("context", buildJsonObject {
                put("client", buildJsonObject {
                    put("clientName", "VISIONOS")
                    put("clientVersion", "1.02")
                    put("deviceMake", "Apple")
                    put("deviceModel", "RealityDevice17,1")
                    put("osName", "visionOS")
                    put("osVersion", "26.5.23O471")
                    put("platform", "MOBILE")
                    put("hl", "en")
                    put("gl", "US")
                })
            })
        }
        val visionRes = runCatching {
            callPlayer(
                visionBody,
                clientNameHeader = "101",
                clientVersionHeader = "1.02",
                userAgent = VISIONOS_UA
            )
        }.getOrNull()
        visionRes?.let { extractStreamFromPlayer(it)?.let { audio -> return@withContext audio } }

        // 2. ANDROID_VR client (reliable progressive streams, zero PO token)
        val vrBody = buildJsonObject {
            put("videoId", cleanId)
            put("context", buildJsonObject {
                put("client", buildJsonObject {
                    put("clientName", "ANDROID_VR")
                    put("clientVersion", "1.61.48")
                    put("deviceMake", "Oculus")
                    put("deviceModel", "Quest 3")
                    put("osName", "Android")
                    put("osVersion", "12L")
                    put("platform", "MOBILE")
                    put("hl", "en")
                    put("gl", "US")
                })
            })
        }
        val vrRes = runCatching {
            callPlayer(
                vrBody,
                clientNameHeader = "28",
                clientVersionHeader = "1.61.48",
                userAgent = ANDROID_VR_UA
            )
        }.getOrNull()
        vrRes?.let { extractStreamFromPlayer(it)?.let { audio -> return@withContext audio } }

        // 3. IOS_PRODUCER fallback
        val iosProducerBody = buildJsonObject {
            put("videoId", cleanId)
            put("context", buildJsonObject {
                put("client", buildJsonObject {
                    put("clientName", "IOS_PRODUCER")
                    put("clientVersion", "0.147.945")
                    put("deviceMake", "Apple")
                    put("deviceModel", "iPhone16,2")
                    put("osName", "iOS")
                    put("osVersion", "18.3.2")
                    put("platform", "MOBILE")
                    put("hl", "en")
                    put("gl", "US")
                })
            })
        }
        val iosRes = callPlayer(
            iosProducerBody,
            clientNameHeader = "92",
            clientVersionHeader = "0.147.945",
            userAgent = IOS_PRODUCER_UA
        )
        extractStreamFromPlayer(iosRes)?.let { return@withContext it }

        val r1 = iosRes["playabilityStatus"]?.objOrNull?.get("reason")?.primOrNull?.contentOrNull
        val r2 = vrRes?.get("playabilityStatus")?.objOrNull?.get("reason")?.primOrNull?.contentOrNull
        val r3 = visionRes?.get("playabilityStatus")?.objOrNull?.get("reason")?.primOrNull?.contentOrNull
        val reason = r1 ?: r2 ?: r3 ?: "No playable stream found for $cleanId"
        error(reason)
    }

    private fun extractStreamFromPlayer(resp: JsonObject): ResolvedAudio? {
        val sd = resp["streamingData"]?.objOrNull ?: return null
        val formats = sd["adaptiveFormats"]?.arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()

        // Prefer unciphered adaptiveFormats by bitrate/codec priority matching src/innertube.rs: 251 (Opus), 140 (AAC 128), 250, 249, 139
        val priority = listOf(251, 140, 250, 249, 139)
        val sortedFormats = formats
            .filter { f ->
                val url = f["url"]?.primOrNull?.contentOrNull
                val mime = f["mimeType"]?.primOrNull?.contentOrNull.orEmpty()
                !url.isNullOrBlank() && mime.startsWith("audio/")
            }
            .sortedWith(
                compareBy<JsonObject> { f ->
                    val itag = f["itag"]?.primOrNull?.intOrNull ?: 0
                    val idx = priority.indexOf(itag)
                    if (idx >= 0) idx else 100
                }.thenByDescending { f ->
                    f["bitrate"]?.primOrNull?.intOrNull ?: 0
                }
            )

        val picked = sortedFormats.firstOrNull()
        if (picked != null) {
            val url = picked["url"]?.primOrNull?.contentOrNull ?: return null
            val itag = picked["itag"]?.primOrNull?.intOrNull ?: 0
            val mime = picked["mimeType"]?.primOrNull?.contentOrNull.orEmpty()
            val bitrateBps = picked["averageBitrate"]?.primOrNull?.intOrNull
                ?: picked["bitrate"]?.primOrNull?.intOrNull
                ?: 128_000
            val durMs = picked["approxDurationMs"]?.primOrNull?.contentOrNull?.toLongOrNull()
                ?: resp["videoDetails"]?.objOrNull?.get("lengthSeconds")?.primOrNull?.contentOrNull?.toLongOrNull()?.times(1000L)
                ?: 0L
            val contentLength = picked["contentLength"]?.primOrNull?.contentOrNull?.toLongOrNull()
            val codec = if (itag in listOf(249, 250, 251) || mime.contains("opus", true)) "OPUS" else "AAC"
            return ResolvedAudio(
                url = url,
                codec = codec,
                lossless = false,
                bitrateKbps = (bitrateBps / 1000).coerceAtLeast(48),
                sourceLabel = "YouTube Music",
                sourceId = AudioSourceId.YOUTUBE,
                durationMs = durMs,
                isHls = false,
                sizeBytes = contentLength,
                streamHost = runCatching { URI(url).host?.lowercase() }.getOrNull()
            )
        }

        // HLS manifest fallback
        val hls = sd["hlsManifestUrl"]?.primOrNull?.contentOrNull
        if (!hls.isNullOrBlank()) {
            val durMs = resp["videoDetails"]?.objOrNull?.get("lengthSeconds")?.primOrNull?.contentOrNull?.toLongOrNull()?.times(1000L)
                ?: 0L
            return ResolvedAudio(
                url = hls,
                codec = "HLS AAC",
                lossless = false,
                bitrateKbps = 128,
                sourceLabel = "YouTube Music HLS",
                sourceId = AudioSourceId.YOUTUBE,
                durationMs = durMs,
                isHls = true,
                streamHost = runCatching { URI(hls).host?.lowercase() }.getOrNull()
            )
        }

        return null
    }

    private fun callWebRemix(endpoint: String, body: JsonObject, signedIn: Boolean = true): JsonObject {
        val fullBody = buildJsonObject {
            put("context", buildJsonObject {
                put("client", buildJsonObject {
                    put("clientName", "WEB_REMIX")
                    put("clientVersion", WEB_REMIX_VERSION)
                    put("hl", "en")
                    put("gl", "US")
                })
            })
            for ((k, v) in body) {
                put(k, v)
            }
        }
        val builder = Request.Builder()
            .url("$ORIGIN/youtubei/v1/$endpoint?prettyPrint=false")
            .post(fullBody.toString().toRequestBody(jsonMime))
            .header("Content-Type", "application/json")
            .header("X-YouTube-Client-Name", "67")
            .header("X-YouTube-Client-Version", WEB_REMIX_VERSION)
            .header("Origin", ORIGIN)
            .header("Referer", "$ORIGIN/")
            .header("User-Agent", VISIONOS_UA)

        val ck = cookie?.takeIf { signedIn && it.isNotBlank() }
        val sapisid = extractSapisid(ck)
        if (ck != null && sapisid != null) {
            builder.header("Cookie", ck)
            builder.header("Authorization", sapisidHash(sapisid))
            builder.header("X-Origin", ORIGIN)
            builder.header("X-Goog-AuthUser", "0")
        } else {
            builder.header("Cookie", CONSENT_COOKIE)
        }

        http.newCall(builder.build()).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                error("YTM $endpoint HTTP ${resp.code}")
            }
            return json.parseToJsonElement(raw).objOrNull ?: error("Invalid YTM $endpoint JSON")
        }
    }

    private fun callPlayer(
        body: JsonObject,
        clientNameHeader: String,
        clientVersionHeader: String,
        userAgent: String
    ): JsonObject {
        val req = Request.Builder()
            .url("https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
            .post(body.toString().toRequestBody(jsonMime))
            .header("Content-Type", "application/json")
            .header("X-YouTube-Client-Name", clientNameHeader)
            .header("X-YouTube-Client-Version", clientVersionHeader)
            .header("Origin", "https://www.youtube.com")
            .header("User-Agent", userAgent)
            .header("Cookie", CONSENT_COOKIE)
            .build()

        http.newCall(req).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) error("Player HTTP ${resp.code}")
            return json.parseToJsonElement(raw).objOrNull ?: error("Invalid YTM player JSON")
        }
    }

    private fun extractSapisid(cookieHeader: String?): String? {
        if (cookieHeader.isNullOrBlank()) return null
        val parts = cookieHeader.split(";").map { it.trim() }
        for (name in listOf("__Secure-3PAPISID", "SAPISID", "__Secure-1PAPISID")) {
            val found = parts.firstOrNull { it.startsWith("$name=") }
            if (found != null) {
                val valStr = found.substringAfter("=").trim()
                if (valStr.isNotBlank()) return valStr
            }
        }
        return null
    }

    private fun sapisidHash(sapisid: String): String {
        val ts = System.currentTimeMillis() / 1000L
        val digest = MessageDigest.getInstance("SHA-1")
            .digest("$ts $sapisid $ORIGIN".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return "SAPISIDHASH ${ts}_${digest}"
    }

    // ---- JSON Recursive Parsers ----

    private fun findMoodParam(el: JsonElement, mood: String): String? {
        if (el is JsonObject) {
            val chip = el["chipCloudChipRenderer"]?.objOrNull
            if (chip != null) {
                val label = runsText(chip["text"])
                if (label.equals(mood, ignoreCase = true)) {
                    return chip["navigationEndpoint"]?.objOrNull
                        ?.get("browseEndpoint")?.objOrNull
                        ?.get("params")?.primOrNull?.contentOrNull
                }
            }
            for (v in el.values) {
                findMoodParam(v, mood)?.let { return it }
            }
        } else if (el is JsonArray) {
            for (v in el) {
                findMoodParam(v, mood)?.let { return it }
            }
        }
        return null
    }

    private fun collectShelves(el: JsonElement, out: MutableList<ShelfItem>) {
        when (el) {
            is JsonObject -> {
                el["musicCarouselShelfRenderer"]?.objOrNull?.let { parseShelfObj(it)?.let(out::add); return }
                el["musicShelfRenderer"]?.objOrNull?.let { parseShelfObj(it)?.let(out::add); return }
                for (v in el.values) collectShelves(v, out)
            }
            is JsonArray -> el.forEach { collectShelves(it, out) }
            else -> {}
        }
    }

    private fun parseShelfObj(shelf: JsonObject): ShelfItem? {
        val title = runsText(shelf["header"]?.objOrNull?.get("musicCarouselShelfBasicHeaderRenderer")?.objOrNull?.get("title"))
            .ifBlank { runsText(shelf["title"]) }
            .ifBlank { "Recommended" }
        val contents = shelf["contents"]?.arrOrNull ?: return null
        val tracks = mutableListOf<TrackItem>()
        val cards = mutableListOf<CardItem>()
        for (item in contents) {
            val obj = item as? JsonObject ?: continue
            obj["musicResponsiveListItemRenderer"]?.objOrNull?.let { r ->
                parseResponsiveItemAsCardOrTrack(r)?.let { (tr, card) ->
                    if (tr != null) tracks.add(tr)
                    if (card != null) cards.add(card)
                }
            }
            obj["musicTwoRowItemRenderer"]?.objOrNull?.let { r ->
                parseTwoRowItem(r)?.let { card ->
                    cards.add(card)
                    card.track?.let(tracks::add)
                }
            }
        }
        if (tracks.isEmpty() && cards.isEmpty()) return null
        return ShelfItem(title = title, cards = cards, tracks = tracks)
    }

    private fun collectCardShelfTracks(el: JsonElement, out: MutableList<TrackItem>) {
        when (el) {
            is JsonObject -> {
                val cardShelf = el["musicCardShelfRenderer"]?.objOrNull
                if (cardShelf != null) {
                    val videoId = cardShelf["onTap"]?.objOrNull?.get("watchEndpoint")?.objOrNull?.get("videoId")?.primOrNull?.contentOrNull
                    val title = runsText(cardShelf["title"])
                    val sub = runsText(cardShelf["subtitle"])
                    val thumb = lastThumb(cardShelf["thumbnail"])
                    if (!videoId.isNullOrBlank() && title.isNotBlank()) {
                        out.add(TrackItem(id = videoId, title = title, artist = cleanArtistSub(sub), thumb = thumb))
                    }
                }
                for (v in el.values) collectCardShelfTracks(v, out)
            }
            is JsonArray -> el.forEach { collectCardShelfTracks(it, out) }
            else -> {}
        }
    }

    private fun collectAllTracks(el: JsonElement, out: MutableList<TrackItem>) {
        when (el) {
            is JsonObject -> {
                el["musicResponsiveListItemRenderer"]?.objOrNull?.let { r ->
                    parseResponsiveItemAsCardOrTrack(r)?.first?.let(out::add)
                }
                for (v in el.values) collectAllTracks(v, out)
            }
            is JsonArray -> el.forEach { collectAllTracks(it, out) }
            else -> {}
        }
    }

    private fun collectTwoRowCards(el: JsonElement, out: MutableList<CardItem>, defaultKind: String = "playlist") {
        when (el) {
            is JsonObject -> {
                el["musicTwoRowItemRenderer"]?.objOrNull?.let { r ->
                    parseTwoRowItem(r, defaultKind)?.let(out::add)
                }
                for (v in el.values) collectTwoRowCards(v, out, defaultKind)
            }
            is JsonArray -> el.forEach { collectTwoRowCards(it, out, defaultKind) }
            else -> {}
        }
    }

    private fun collectSuggestions(
        el: JsonElement,
        terms: MutableList<SuggestTerm>,
        hits: MutableList<CardItem>
    ) {
        when (el) {
            is JsonObject -> {
                el["searchSuggestionRenderer"]?.objOrNull?.let { sr ->
                    val text = runsText(sr["suggestion"]).ifBlank {
                        sr["navigationEndpoint"]?.objOrNull?.get("searchEndpoint")?.objOrNull?.get("query")?.primOrNull?.contentOrNull.orEmpty()
                    }
                    if (text.isNotBlank()) terms.add(SuggestTerm(text = text))
                }
                el["historySuggestionRenderer"]?.objOrNull?.let { hr ->
                    val text = runsText(hr["suggestion"])
                    if (text.isNotBlank()) terms.add(SuggestTerm(text = text, forget = "1"))
                }
                el["musicResponsiveListItemRenderer"]?.objOrNull?.let { r ->
                    parseResponsiveItemAsCardOrTrack(r)?.let { (tr, card) ->
                        if (card != null) hits.add(card)
                        else if (tr != null) hits.add(CardItem(title = tr.title, subtitle = tr.artist, thumb = tr.thumb, kind = "song", id = tr.id, track = tr))
                    }
                }
                for (v in el.values) collectSuggestions(v, terms, hits)
            }
            is JsonArray -> el.forEach { collectSuggestions(it, terms, hits) }
            else -> {}
        }
    }

    private fun parseResponsiveItemAsCardOrTrack(r: JsonObject): Pair<TrackItem?, CardItem?>? {
        val flex = r["flexColumns"]?.arrOrNull.orEmpty()
        val col0 = flex.getOrNull(0)?.objOrNull?.get("musicResponsiveListItemFlexColumnRenderer")?.objOrNull?.get("text")
        val col1 = flex.getOrNull(1)?.objOrNull?.get("musicResponsiveListItemFlexColumnRenderer")?.objOrNull?.get("text")
        val title = runsText(col0)
        if (title.isBlank()) return null
        val subRaw = runsText(col1)
        val thumb = lastThumb(r["thumbnail"])

        val videoId = r["playlistItemData"]?.objOrNull?.get("videoId")?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() }
            ?: col0?.objOrNull?.get("runs")?.arrOrNull?.firstNotNullOfOrNull { run ->
                run.objOrNull?.get("navigationEndpoint")?.objOrNull?.get("watchEndpoint")?.objOrNull
                    ?.get("videoId")?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() }
            }
            ?: r["overlay"]?.objOrNull?.get("musicItemThumbnailOverlayRenderer")?.objOrNull
                ?.get("content")?.objOrNull?.get("musicPlayButtonRenderer")?.objOrNull
                ?.get("playNavigationEndpoint")?.objOrNull?.get("watchEndpoint")?.objOrNull
                ?.get("videoId")?.primOrNull?.contentOrNull
            ?: r["navigationEndpoint"]?.objOrNull?.get("watchEndpoint")?.objOrNull?.get("videoId")?.primOrNull?.contentOrNull

        val browseEndpoint = r["navigationEndpoint"]?.objOrNull?.get("browseEndpoint")?.objOrNull
        val browseId = browseEndpoint?.get("browseId")?.primOrNull?.contentOrNull
        val pageType = browseEndpoint
            ?.get("browseEndpointContextSupportedConfigs")?.objOrNull
            ?.get("browseEndpointContextMusicConfig")?.objOrNull
            ?.get("pageType")?.primOrNull?.contentOrNull.orEmpty()

        if (!videoId.isNullOrBlank()) {
            val durSec = parseDurationFromSub(subRaw) ?: parseDurationFromFixed(r["fixedColumns"]?.arrOrNull)
            val artist = cleanArtistSub(subRaw)
            val tr = TrackItem(
                id = videoId,
                playlistEntryId = r["playlistItemData"]?.objOrNull?.get("playlistSetVideoId")?.primOrNull?.contentOrNull,
                title = title,
                artist = artist,
                thumb = thumb,
                durationSec = durSec
            )
            return tr to null
        }

        if (!browseId.isNullOrBlank()) {
            val kind = when {
                pageType.contains("ARTIST", true) || browseId.startsWith("UC") -> "artist"
                pageType.contains("ALBUM", true) || browseId.startsWith("MPRE") -> "album"
                else -> "playlist"
            }
            val card = CardItem(
                title = title,
                subtitle = subRaw,
                thumb = thumb,
                kind = kind,
                id = browseId,
                round = kind == "artist"
            )
            return null to card
        }

        return null
    }

    private fun parseTwoRowItem(r: JsonObject, defaultKind: String = "playlist"): CardItem? {
        val title = runsText(r["title"])
        if (title.isBlank()) return null
        val sub = runsText(r["subtitle"])
        val thumb = lastThumb(r["thumbnailRenderer"])

        val nav = r["navigationEndpoint"]?.objOrNull
        val videoId = nav?.get("watchEndpoint")?.objOrNull?.get("videoId")?.primOrNull?.contentOrNull
        if (!videoId.isNullOrBlank()) {
            val tr = TrackItem(id = videoId, title = title, artist = cleanArtistSub(sub), thumb = thumb)
            return CardItem(title = title, subtitle = sub, thumb = thumb, kind = "song", id = videoId, track = tr)
        }
        val browse = nav?.get("browseEndpoint")?.objOrNull
        val browseId = browse?.get("browseId")?.primOrNull?.contentOrNull ?: return null
        val pageType = browse["browseEndpointContextSupportedConfigs"]?.objOrNull
            ?.get("browseEndpointContextMusicConfig")?.objOrNull
            ?.get("pageType")?.primOrNull?.contentOrNull.orEmpty()
        val kind = when {
            pageType.contains("ARTIST", true) || browseId.startsWith("UC") -> "artist"
            pageType.contains("ALBUM", true) || browseId.startsWith("MPRE") -> "album"
            else -> defaultKind
        }
        return CardItem(
            title = title,
            subtitle = sub,
            thumb = thumb,
            kind = kind,
            id = browseId,
            round = kind == "artist"
        )
    }

    private fun findHeaderText(el: JsonElement, key: String): String? {
        if (el is JsonObject) {
            val hdr = el["musicResponsiveHeaderRenderer"]?.objOrNull
                ?: el["musicDetailHeaderRenderer"]?.objOrNull
                ?: el["musicImmersiveHeaderRenderer"]?.objOrNull
            if (hdr != null) {
                val t = runsText(hdr[key])
                if (t.isNotBlank()) return t
            }
            for (v in el.values) {
                findHeaderText(v, key)?.let { return it }
            }
        } else if (el is JsonArray) {
            for (v in el) findHeaderText(v, key)?.let { return it }
        }
        return null
    }

    private fun findFirstThumb(el: JsonElement): String? {
        if (el is JsonObject) {
            val hdr = el["musicResponsiveHeaderRenderer"]?.objOrNull
                ?: el["musicDetailHeaderRenderer"]?.objOrNull
                ?: el["musicImmersiveHeaderRenderer"]?.objOrNull
            if (hdr != null) {
                lastThumb(hdr["thumbnail"])?.let { return it }
            }
            for (v in el.values) findFirstThumb(v)?.let { return it }
        } else if (el is JsonArray) {
            for (v in el) findFirstThumb(v)?.let { return it }
        }
        return null
    }

    private fun runsText(el: JsonElement?): String {
        val obj = el as? JsonObject ?: return ""
        val runs = obj["runs"] as? JsonArray
        if (runs != null) {
            return runs.mapNotNull { (it as? JsonObject)?.get("text")?.primOrNull?.contentOrNull }.joinToString("")
        }
        return obj["simpleText"]?.primOrNull?.contentOrNull.orEmpty()
    }

    private fun lastThumb(el: JsonElement?): String? {
        val obj = el as? JsonObject ?: return null
        val thumbs = obj["musicThumbnailRenderer"]?.objOrNull?.get("thumbnail")?.objOrNull?.get("thumbnails") as? JsonArray
            ?: obj["thumbnail"]?.objOrNull?.get("thumbnails") as? JsonArray
            ?: obj["thumbnails"] as? JsonArray
            ?: return null
        return upscaleThumb(thumbs.lastOrNull()?.objOrNull?.get("url")?.primOrNull?.contentOrNull, 720)
    }

    private fun cleanArtistSub(sub: String): String {
        val parts = sub.split("•", "·").map { it.trim() }.filter { it.isNotBlank() }
        val filtered = parts.filterNot { part ->
            part.equals("Song", true) ||
                part.equals("Video", true) ||
                part.equals("Track", true) ||
                Regex("""^\d{1,2}:\d{2}(:\d{2})?$""").matches(part) ||
                part.endsWith("plays", true) ||
                part.endsWith("views", true)
        }
        return filtered.firstOrNull() ?: parts.firstOrNull().orEmpty()
    }

    private fun parseDurationFromSub(sub: String): Int? {
        val m = Regex("""\b(\d{1,2}):(\d{2})(?::(\d{2}))?\b""").find(sub) ?: return null
        val g1 = m.groupValues[1].toIntOrNull() ?: return null
        val g2 = m.groupValues[2].toIntOrNull() ?: return null
        val g3 = m.groupValues[3].toIntOrNull()
        return if (g3 != null) g1 * 3600 + g2 * 60 + g3 else g1 * 60 + g2
    }

    private fun parseDurationFromFixed(arr: JsonArray?): Int? {
        val first = arr?.firstOrNull()?.objOrNull?.get("musicResponsiveListItemFixedColumnRenderer")?.objOrNull?.get("text")
        return parseDurationFromSub(runsText(first))
    }

    // ---- Moods & Genres Browse (with Vietnamese 20-subgenre Hub) ----

    suspend fun fetchMoodsAndGenres(): List<SpotifyBrowseSection> = withContext(Dispatchers.IO) {
        val root = callWebRemix("browse", buildJsonObject { put("browseId", "FEmusic_moods_and_genres") }, signedIn = isSignedIn)
        val tabs = root["contents"]?.objOrNull
            ?.get("singleColumnBrowseResultsRenderer")?.objOrNull
            ?.get("tabs")?.arrOrNull.orEmpty()
        val sectionContents = tabs.firstOrNull()?.objOrNull
            ?.get("tabRenderer")?.objOrNull
            ?.get("content")?.objOrNull
            ?.get("sectionListRenderer")?.objOrNull
            ?.get("contents")?.arrOrNull.orEmpty()

        val sections = mutableListOf<SpotifyBrowseSection>()
        for (sec in sectionContents) {
            val grid = sec.objOrNull?.get("gridRenderer")?.objOrNull ?: continue
            val header = grid["header"]?.objOrNull?.get("gridHeaderRenderer")?.objOrNull
            val secTitle = runsText(header?.get("title")).trim()
            val rawItems = grid["items"]?.arrOrNull.orEmpty()
            val cats = mutableListOf<SpotifyBrowseCategory>()
            val seen = HashSet<String>()
            for (item in rawItems) {
                val btn = item.objOrNull?.get("musicNavigationButtonRenderer")?.objOrNull ?: continue
                val title = runsText(btn["buttonText"]).trim()
                val endpoint = btn["clickCommand"]?.objOrNull?.get("browseEndpoint")?.objOrNull
                val browseId = endpoint?.get("browseId")?.primOrNull?.contentOrNull.orEmpty()
                val params = endpoint?.get("params")?.primOrNull?.contentOrNull.orEmpty()
                if (title.isEmpty() || browseId.isEmpty()) continue
                val uri = "ytm:genre:$browseId|$params"
                if (!seen.add(uri)) continue
                val rawColor = btn["solid"]?.objOrNull?.get("leftStripeColor")?.primOrNull?.intOrNull
                val colorHex = ytmGenreColorHex(rawColor, cats.size + sections.size * 5)
                cats.add(SpotifyBrowseCategory(uri = uri, title = title, colorHex = colorHex, artworkUrl = ""))
            }
            if (cats.isNotEmpty()) {
                val finalTitle = secTitle.ifBlank { "Thể loại" }
                val isGenresSection = finalTitle.contains("dòng nhạc", ignoreCase = true) ||
                    finalTitle.contains("genre", ignoreCase = true)
                if (isGenresSection && cats.none { it.uri == "ytm:genre:vn_hub|" }) {
                    cats.add(
                        0,
                        SpotifyBrowseCategory(
                            uri = "ytm:genre:vn_hub|",
                            title = "Nhạc Việt",
                            colorHex = "#477D95",
                            artworkUrl = ""
                        )
                    )
                }
                sections.add(
                    SpotifyBrowseSection(
                        id = "ytm-genre-${sections.size}-$finalTitle",
                        title = finalTitle,
                        categories = cats
                    )
                )
            }
        }
        sections
    }

    suspend fun fetchMoodGenrePage(uri: String, fallbackTitle: String = ""): SpotifyBrowsePage = withContext(Dispatchers.IO) {
        val stripped = uri.removePrefix("ytm:genre:")
        val sepIdx = stripped.indexOf('|')
        val browseId = if (sepIdx >= 0) stripped.substring(0, sepIdx) else stripped
        val params = if (sepIdx >= 0) stripped.substring(sepIdx + 1) else ""
        if (browseId.isEmpty()) return@withContext SpotifyBrowsePage(uri = uri, title = fallbackTitle)
        if (browseId == "vn_hub") return@withContext fetchVietnameseMusicHub(uri)
        if (browseId == "vn_sub") return@withContext fetchVietnameseSubgenrePage(uri, params, fallbackTitle)

        val body = buildJsonObject {
            put("browseId", browseId)
            if (params.isNotEmpty()) put("params", params)
        }
        val root = callWebRemix("browse", body, signedIn = isSignedIn)
        val shelves = mutableListOf<ShelfItem>()
        collectShelves(root, shelves)
        collectGridCardShelves(root, shelves)
        val headerTitle = findHeaderText(root, "title")?.trim().orEmpty()
        SpotifyBrowsePage(
            uri = uri,
            title = headerTitle.ifBlank { fallbackTitle },
            shelves = shelves
        )
    }

    private suspend fun fetchVietnameseMusicHub(uri: String): SpotifyBrowsePage = coroutineScope {
        val hubSearch = async { runCatching { search("playlist nhạc Việt hot nhất") }.getOrNull() }
        val chartsTask = async {
            runCatching {
                callWebRemix("browse", buildJsonObject { put("browseId", "FEmusic_charts") }, signedIn = isSignedIn)
            }.getOrNull()
        }

        val subcats = VIETNAMESE_SUBGENRES.map { spec ->
            SpotifyBrowseCategory(
                uri = "ytm:genre:vn_sub|${spec.query}",
                title = spec.title,
                colorHex = spec.color,
                artworkUrl = ""
            )
        }.toMutableList()

        // Hydrate subgenre artwork in bounded batches of 5.
        for (chunk in VIETNAMESE_SUBGENRES.indices.chunked(5)) {
            val jobs = chunk.map { idx ->
                val spec = VIETNAMESE_SUBGENRES[idx]
                async(Dispatchers.IO) {
                    val res = runCatching { search(spec.query) }.getOrNull()
                    val thumb = res?.playlists?.firstOrNull { !it.thumb.isNullOrBlank() }?.thumb
                        ?: res?.albums?.firstOrNull { !it.thumb.isNullOrBlank() }?.thumb
                        ?: res?.tracks?.firstOrNull { !it.thumb.isNullOrBlank() }?.thumb
                    idx to thumb
                }
            }
            for (job in jobs) {
                val (idx, thumb) = job.await()
                if (!thumb.isNullOrBlank()) {
                    subcats[idx] = subcats[idx].copy(artworkUrl = thumb)
                }
            }
        }

        val shelves = mutableListOf<ShelfItem>()
        hubSearch.await()?.let { res ->
            if (res.playlists.isNotEmpty()) {
                shelves.add(ShelfItem(title = "Playlist Nhạc Việt nổi bật", cards = res.playlists.take(15)))
            }
            if (res.albums.isNotEmpty()) {
                shelves.add(ShelfItem(title = "Album Nhạc Việt", cards = res.albums.take(15)))
            }
        }
        chartsTask.await()?.let { chartsRoot ->
            val chartShelves = mutableListOf<ShelfItem>()
            collectShelves(chartsRoot, chartShelves)
            shelves.addAll(chartShelves.filter { it.cards.isNotEmpty() })
        }
        SpotifyBrowsePage(uri = uri, title = "Nhạc Việt", subcategories = subcats, shelves = shelves)
    }

    private suspend fun fetchVietnameseSubgenrePage(uri: String, query: String, title: String): SpotifyBrowsePage {
        val q = query.ifBlank { title }
        val res = runCatching { search(q) }.getOrNull()
            ?: return SpotifyBrowsePage(uri = uri, title = title)
        val shelves = mutableListOf<ShelfItem>()
        if (res.playlists.isNotEmpty()) {
            shelves.add(ShelfItem(title = "Playlist $title", cards = res.playlists.take(18)))
        }
        if (res.albums.isNotEmpty()) {
            shelves.add(ShelfItem(title = "Album nổi bật", cards = res.albums.take(15)))
        }
        if (res.tracks.isNotEmpty()) {
            val songCards = res.tracks.take(15).map { tr ->
                CardItem(title = tr.title, subtitle = tr.artist, thumb = tr.thumb, kind = "song", id = tr.id, track = tr)
            }
            shelves.add(ShelfItem(title = "Bài hát thịnh hành", cards = songCards, tracks = res.tracks.take(15)))
        }
        return SpotifyBrowsePage(uri = uri, title = title, shelves = shelves)
    }

    private fun collectGridCardShelves(el: JsonElement, out: MutableList<ShelfItem>) {
        when (el) {
            is JsonObject -> {
                el["gridRenderer"]?.objOrNull?.let { grid ->
                    val headerTitle = runsText(grid["header"]?.objOrNull?.get("gridHeaderRenderer")?.objOrNull?.get("title"))
                    val cards = grid["items"]?.arrOrNull.orEmpty().mapNotNull { raw ->
                        raw.objOrNull?.get("musicTwoRowItemRenderer")?.objOrNull?.let { parseTwoRowItem(it) }
                    }
                    if (cards.isNotEmpty()) {
                        val title = headerTitle.ifBlank { "Playlist nổi bật" }
                        if (out.none { it.title == title }) {
                            out.add(ShelfItem(title = title, cards = cards))
                        }
                    }
                    return
                }
                for (v in el.values) collectGridCardShelves(v, out)
            }
            is JsonArray -> el.forEach { collectGridCardShelves(it, out) }
            else -> {}
        }
    }

    // ---- YouTube Video Captions (json3 / srv3 XML / WebVTT + 3-pass reflow) ----

    data class CaptionToken(
        val text: String,
        val startMs: Long,
        val endMs: Long
    )

    suspend fun videoCaptions(videoId: String, songDurMs: Long): Pair<List<LyricLine>, Boolean> = withContext(Dispatchers.IO) {
        if (!Regex("^[A-Za-z0-9_-]{11}$").matches(videoId)) return@withContext emptyList<LyricLine>() to false
        val androidUa = "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
        val payload = buildJsonObject {
            put("context", buildJsonObject {
                put("client", buildJsonObject {
                    put("clientName", "ANDROID")
                    put("clientVersion", "20.10.38")
                    put("hl", "vi")
                    put("gl", "VN")
                })
            })
            put("videoId", videoId)
        }
        val root = runCatching {
            val req = Request.Builder()
                .url("https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
                .post(payload.toString().toRequestBody(jsonMime))
                .header("Content-Type", "application/json; charset=utf-8")
                .header("User-Agent", androidUa)
                .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                json.parseToJsonElement(resp.body?.string() ?: return@use null).objOrNull
            }
        }.getOrNull() ?: return@withContext emptyList<LyricLine>() to false

        val tracks = root["captions"]?.objOrNull
            ?.get("playerCaptionsTracklistRenderer")?.objOrNull
            ?.get("captionTracks")?.arrOrNull
            ?.mapNotNull { it as? JsonObject }.orEmpty()
        if (tracks.isEmpty()) return@withContext emptyList<LyricLine>() to false

        val ranked = tracks.sortedWith(
            compareByDescending<JsonObject> { it["kind"]?.primOrNull?.contentOrNull != "asr" }
                .thenByDescending { it["languageCode"]?.primOrNull?.contentOrNull?.lowercase()?.startsWith("vi") == true }
        )

        for (track in ranked.take(2)) {
            val isManual = track["kind"]?.primOrNull?.contentOrNull != "asr"
            val baseUrl = track["baseUrl"]?.primOrNull?.contentOrNull?.takeIf { it.startsWith("https://") } ?: continue
            val rawBytes = runCatching {
                val req = Request.Builder()
                    .url(baseUrl)
                    .header("User-Agent", androidUa)
                    .build()
                http.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use null
                    resp.body?.bytes()?.takeIf { it.isNotEmpty() }
                }
            }.getOrNull() ?: continue

            val text = rawBytes.toString(Charsets.UTF_8)
            val lines = when {
                text.trimStart().startsWith("{") -> {
                    val obj = runCatching { json.parseToJsonElement(text).objOrNull }.getOrNull()
                    if (obj != null) parseYouTubeJson3Captions(obj, songDurMs) else emptyList()
                }
                text.contains("<timedtext") || text.contains("<transcript") -> parseYouTubeXmlCaptions(rawBytes, songDurMs)
                else -> parseWebVttCaptions(text, songDurMs)
            }
            if (lines.any { !it.instrumental }) {
                return@withContext lines to isManual
            }
        }
        emptyList<LyricLine>() to false
    }

    internal fun parseYouTubeJson3Captions(root: JsonObject, songDurMs: Long): List<LyricLine> {
        val events = root["events"]?.arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
        if (events.isEmpty()) return emptyList()
        val tokens = mutableListOf<CaptionToken>()
        for (idx in events.indices) {
            val event = events[idx]
            val eventStart = event["tStartMs"]?.primOrNull?.longOrNull ?: continue
            if (eventStart < 0L) continue
            val segs = event["segs"]?.arrOrNull?.mapNotNull { it as? JsonObject }.orEmpty()
            if (segs.isEmpty()) continue
            val rawDur = event["dDurationMs"]?.primOrNull?.longOrNull ?: 0L
            val nextEventStart = events.getOrNull(idx + 1)?.get("tStartMs")?.primOrNull?.longOrNull ?: 0L
            val eventEnd = when {
                rawDur > 0L -> eventStart + rawDur
                nextEventStart > eventStart -> minOf(nextEventStart, eventStart + 6_000L)
                else -> eventStart + 2_500L
            }
            val segItems = mutableListOf<Pair<String, Long>>()
            for (seg in segs) {
                val raw = seg["utf8"]?.primOrNull?.contentOrNull ?: continue
                val cleaned = cleanCaptionText(raw)
                if (cleaned.isEmpty()) continue
                val offset = (seg["tOffsetMs"]?.primOrNull?.longOrNull ?: 0L).coerceAtLeast(0L)
                val start = eventStart + offset
                for (part in cleaned.split(Regex("""\s+""")).filter { it.isNotEmpty() }) {
                    segItems.add(part to start)
                }
            }
            if (segItems.isEmpty()) continue
            val span = (eventEnd - eventStart).coerceAtLeast(200L)
            segItems.forEachIndexed { wIdx, (word, start) ->
                val wStart = if (start > eventStart || wIdx == 0) start else eventStart + (span * wIdx) / segItems.size
                val wEnd = if (wIdx + 1 < segItems.size && segItems[wIdx + 1].second > wStart) {
                    segItems[wIdx + 1].second
                } else {
                    maxOf(wStart + 120L, eventStart + (span * (wIdx + 1)) / segItems.size)
                }
                val last = tokens.lastOrNull()
                if (last == null || last.text != word || abs(last.startMs - wStart) >= 120L) {
                    tokens.add(CaptionToken(word, wStart, wEnd))
                }
            }
        }
        return reflowCaptionTokens(tokens, songDurMs)
    }

    internal fun parseYouTubeXmlCaptions(data: ByteArray, songDurMs: Long): List<LyricLine> {
        val tokens = mutableListOf<CaptionToken>()
        runCatching {
            val factory = SAXParserFactory.newInstance().apply {
                isNamespaceAware = false
                runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
                runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
                runCatching { setFeature("http://xml.org/sax/features/external-parameter-entities", false) }
            }
            val parser = factory.newSAXParser()
            parser.parse(ByteArrayInputStream(data), object : DefaultHandler() {
                private var inP = false
                private var pStart = 0L
                private var pDur = 0L
                private var inS = false
                private var sOffset = 0L
                private val sText = StringBuilder()
                private val pText = StringBuilder()
                private val pSegs = mutableListOf<Pair<String, Long>>()

                override fun startElement(uri: String?, localName: String?, qName: String?, attrs: Attributes?) {
                    when (qName) {
                        "p" -> {
                            inP = true
                            pStart = attrs?.getValue("t")?.toLongOrNull() ?: 0L
                            pDur = attrs?.getValue("d")?.toLongOrNull() ?: 0L
                            pText.setLength(0)
                            pSegs.clear()
                        }
                        "text" -> {
                            inP = true
                            pStart = ((attrs?.getValue("start")?.toDoubleOrNull() ?: 0.0) * 1000.0).toLong()
                            pDur = ((attrs?.getValue("dur")?.toDoubleOrNull() ?: 0.0) * 1000.0).toLong()
                            pText.setLength(0)
                            pSegs.clear()
                        }
                        "s" -> if (inP) {
                            inS = true
                            sOffset = (attrs?.getValue("t")?.toLongOrNull() ?: 0L).coerceAtLeast(0L)
                            sText.setLength(0)
                        }
                    }
                }

                override fun characters(ch: CharArray?, start: Int, length: Int) {
                    if (ch == null) return
                    if (inS) sText.append(ch, start, length)
                    else if (inP) pText.append(ch, start, length)
                }

                override fun endElement(uri: String?, localName: String?, qName: String?) {
                    if (qName == "s" && inS) {
                        inS = false
                        val cleaned = cleanCaptionText(sText.toString())
                        if (cleaned.isNotEmpty()) {
                            for (part in cleaned.split(Regex("""\s+""")).filter { it.isNotEmpty() }) {
                                pSegs.add(part to (pStart + sOffset))
                            }
                        }
                    } else if ((qName == "p" || qName == "text") && inP) {
                        inP = false
                        if (pSegs.isEmpty()) {
                            val cleaned = cleanCaptionText(pText.toString())
                            if (cleaned.isNotEmpty()) {
                                for (part in cleaned.split(Regex("""\s+""")).filter { it.isNotEmpty() }) {
                                    pSegs.add(part to pStart)
                                }
                            }
                        }
                        if (pSegs.isEmpty()) return
                        val span = if (pDur > 0L) pDur.coerceAtLeast(250L) else maxOf(250L, pSegs.size * 280L)
                        pSegs.forEachIndexed { idx, (word, start) ->
                            val wStart = if (start > pStart || idx == 0) start else pStart + (span * idx) / pSegs.size
                            val wEnd = if (idx + 1 < pSegs.size && pSegs[idx + 1].second > wStart) {
                                pSegs[idx + 1].second
                            } else {
                                maxOf(wStart + 120L, pStart + (span * (idx + 1)) / pSegs.size)
                            }
                            val last = tokens.lastOrNull()
                            if (last == null || last.text != word || abs(last.startMs - wStart) >= 120L) {
                                tokens.add(CaptionToken(word, wStart, wEnd))
                            }
                        }
                    }
                }
            })
        }
        return reflowCaptionTokens(tokens, songDurMs)
    }

    private fun parseWebVttCaptions(raw: String, songDurMs: Long): List<LyricLine> {
        val timeLine = Regex("""((?:\d{1,2}:)?\d{2}:\d{2}[.,]\d{1,3})\s*-->\s*((?:\d{1,2}:)?\d{2}:\d{2}[.,]\d{1,3})""")
        val stripTags = Regex("""<[^>]+>""")
        val out = mutableListOf<LyricLine>()
        val rows = raw.lines()
        var i = 0
        while (i < rows.size) {
            val m = timeLine.find(rows[i])
            if (m == null) {
                i++
                continue
            }
            val startMs = parseVttTimeMs(m.groupValues[1])
            val endMs = parseVttTimeMs(m.groupValues[2])
            i++
            val textParts = mutableListOf<String>()
            while (i < rows.size && rows[i].isNotBlank()) {
                val cleaned = cleanCaptionText(rows[i].replace(stripTags, " "))
                if (cleaned.isNotEmpty()) textParts.add(cleaned)
                i++
            }
            val text = textParts.joinToString(" ").trim()
            if (text.isNotEmpty() && endMs > startMs) {
                out.add(LyricLine(startMs = startMs, endMs = endMs, text = text))
            }
        }
        return LyricsParser.finalizeLines(out.sortedBy { it.startMs }, songDurMs)
    }

    private fun parseVttTimeMs(ts: String): Long {
        val norm = ts.trim().replace(',', '.')
        val parts = norm.split(':')
        return when (parts.size) {
            2 -> ((parts[0].toLongOrNull() ?: 0L) * 60_000L) + ((parts[1].toDoubleOrNull() ?: 0.0) * 1000.0).toLong()
            3 -> ((parts[0].toLongOrNull() ?: 0L) * 3_600_000L) +
                ((parts[1].toLongOrNull() ?: 0L) * 60_000L) +
                ((parts[2].toDoubleOrNull() ?: 0.0) * 1000.0).toLong()
            else -> 0L
        }
    }

    data class VietnameseSubgenreSpec(val title: String, val query: String, val color: String)

    val VIETNAMESE_SUBGENRES = listOf(
        VietnameseSubgenreSpec("V-Pop", "V-Pop Hits nhạc Việt", "#477D95"),
        VietnameseSubgenreSpec("Rap Việt", "Rap Việt Hip-Hop", "#E13300"),
        VietnameseSubgenreSpec("Ballad Việt", "Ballad Việt buồn nhẹ nhàng", "#8D1F34"),
        VietnameseSubgenreSpec("Indie Việt", "Indie Việt Nam", "#8D67AB"),
        VietnameseSubgenreSpec("R&B Việt", "R&B Việt Nam chill", "#BA5D07"),
        VietnameseSubgenreSpec("Remix & Vinahouse", "Nhạc trẻ Remix Vinahouse", "#E8115B"),
        VietnameseSubgenreSpec("Lofi Việt", "Lofi Việt Nam chill thư giãn", "#0D73EC"),
        VietnameseSubgenreSpec("Acoustic Việt", "Acoustic Việt Nam mộc", "#148A08"),
        VietnameseSubgenreSpec("Rock Việt", "Rock Việt Nam ban nhạc", "#C82333"),
        VietnameseSubgenreSpec("Bolero & Trữ tình", "Nhạc vàng Bolero trữ tình", "#1E78E8"),
        VietnameseSubgenreSpec("Nhạc Trịnh & Xưa", "Nhạc Trịnh Công Sơn bất hủ", "#6B4E3D"),
        VietnameseSubgenreSpec("Nhạc 8x 9x", "Nhạc trẻ 8x 9x bất hủ Việt Nam", "#7358FF"),
        VietnameseSubgenreSpec("Nhạc Phim Việt", "Nhạc phim Việt Nam OST hay nhất", "#2D6A4F"),
        VietnameseSubgenreSpec("Nhạc Hoa Lời Việt", "Nhạc Hoa lời Việt bất hủ", "#B5651D"),
        VietnameseSubgenreSpec("Dân Ca & Quê Hương", "Nhạc dân ca quê hương Việt Nam", "#2A9D8F"),
        VietnameseSubgenreSpec("Nhạc Đỏ & Cách Mạng", "Nhạc đỏ cách mạng hào hùng", "#B91C1C"),
        VietnameseSubgenreSpec("Nhạc Chế & Parody", "Nhạc chế hài hước Việt Nam", "#D97706"),
        VietnameseSubgenreSpec("Nhạc Không Lời Việt", "Nhạc không lời piano guitar Việt Nam", "#4F46E5"),
        VietnameseSubgenreSpec("Nhạc Tết & Xuân", "Nhạc xuân Tết Việt Nam rộn ràng", "#DC2626"),
        VietnameseSubgenreSpec("Nhạc Thiếu Nhi", "Nhạc thiếu nhi Việt Nam vui nhộn", "#0284C7")
    )

    internal fun ytmGenreColorHex(argb: Int?, fallbackIndex: Int): String {
        val palette = listOf("#477D95", "#BA5D07", "#8D1F34", "#E8115B", "#E13300", "#1E78E8", "#8D67AB", "#148A08", "#0D73EC", "#7358FF")
        if (argb == null) return palette[fallbackIndex % palette.size]
        var r = ((argb ushr 16) and 0xFF) / 255.0
        var g = ((argb ushr 8) and 0xFF) / 255.0
        var b = (argb and 0xFF) / 255.0
        val maxC = maxOf(r, g, b)
        val minC = minOf(r, g, b)
        if (maxC - minC < 0.08) return palette[fallbackIndex % palette.size]
        val lum = 0.299 * r + 0.587 * g + 0.114 * b
        if (lum > 0.58) {
            val scale = 0.52 / lum.coerceAtLeast(0.01)
            r = (r * scale).coerceIn(0.0, 1.0)
            g = (g * scale).coerceIn(0.0, 1.0)
            b = (b * scale).coerceIn(0.0, 1.0)
        } else if (lum < 0.16) {
            r = (r * 1.45 + 0.05).coerceIn(0.0, 1.0)
            g = (g * 1.45 + 0.05).coerceIn(0.0, 1.0)
            b = (b * 1.45 + 0.05).coerceIn(0.0, 1.0)
        }
        return "#%02X%02X%02X".format((r * 255.0).toInt().coerceIn(0, 255), (g * 255.0).toInt().coerceIn(0, 255), (b * 255.0).toInt().coerceIn(0, 255))
    }

    internal fun reflowCaptionTokens(input: List<CaptionToken>, songDurMs: Long): List<LyricLine> {
        if (input.size < 2) return emptyList()
        val tokens = input.sortedBy { it.startMs }
        val abbrevs = setOf("mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "vs.", "no.")
        fun isSentenceEnd(word: String): Boolean {
            val last = word.lastOrNull() ?: return false
            if (last !in ".!?…") return false
            return word.lowercase() !in abbrevs
        }

        // Pass 1: Segment into natural sentences.
        val sentences = mutableListOf<MutableList<CaptionToken>>()
        var current = mutableListOf<CaptionToken>()
        for (tok in tokens) {
            val prev = current.lastOrNull()
            if (prev != null && tok.startMs - prev.endMs >= 1_400L) {
                sentences.add(current)
                current = mutableListOf()
            }
            current.add(tok)
            if (isSentenceEnd(tok.text)) {
                sentences.add(current)
                current = mutableListOf()
            }
        }
        if (current.isNotEmpty()) sentences.add(current)

        val merged = mutableListOf<MutableList<CaptionToken>>()
        for (sent in sentences) {
            val prev = merged.lastOrNull()
            val prevLast = prev?.lastOrNull()
            val sentFirst = sent.firstOrNull()
            if (prev != null && prevLast != null && sentFirst != null &&
                sent.size <= 2 && !isSentenceEnd(prevLast.text) &&
                sentFirst.startMs - prevLast.endMs < 2_500L
            ) {
                prev.addAll(sent)
            } else {
                merged.add(sent)
            }
        }

        // Pass 2: Balance long sentences into even lyric lines.
        val clauseStarters = setOf(
            "nhưng", "mà", "nên", "vì", "khi", "nếu", "để", "rồi", "hay", "hoặc", "còn", "thì",
            "but", "and", "when", "while", "because", "so", "if", "though"
        )
        val danglingEnders = setOf(
            "của", "và", "với", "cho", "từ", "đến", "ở", "tại", "trong", "trên", "dưới",
            "là", "đã", "đang", "sẽ", "không", "chưa", "cũng", "rất", "hơn", "cả", "những", "các", "một",
            "the", "a", "an", "to", "of", "in", "on", "for", "with", "at", "by"
        )
        fun charLen(list: List<CaptionToken>): Int =
            list.sumOf { it.text.length } + (list.size - 1).coerceAtLeast(0)
        fun stripPunct(s: String): String =
            s.lowercase().trim { !it.isLetterOrDigit() }

        fun balanceSentence(sent: List<CaptionToken>): List<List<CaptionToken>> {
            val totalChars = charLen(sent)
            if (sent.size <= 12 && totalChars <= 58) return listOf(sent)
            var chunksLeft = maxOf(2, maxOf(ceil(totalChars / 44.0).toInt(), ceil(sent.size / 10.0).toInt()))
            var remaining = sent
            val result = mutableListOf<List<CaptionToken>>()
            while (chunksLeft > 1 && remaining.size >= 7) {
                val idealChars = charLen(remaining).toDouble() / chunksLeft.toDouble()
                val minWords = minOf(4, remaining.size / 2)
                val maxWords = maxOf(minWords, remaining.size - maxOf(4, (chunksLeft - 1) * 4))
                var bestCut = minWords
                var bestScore = Double.NEGATIVE_INFINITY
                var prefixChars = 0
                for (offset in 0 until maxWords) {
                    val tok = remaining[offset]
                    prefixChars += tok.text.length + if (offset > 0) 1 else 0
                    val cut = offset + 1
                    if (cut < minWords) continue
                    var score = -abs(prefixChars.toDouble() - idealChars)
                    val lc = tok.text.lastOrNull()
                    if (lc == ',' || lc == ';' || lc == ':') score += 18.0
                    val nextTok = remaining[cut]
                    val gap = nextTok.startMs - tok.endMs
                    if (gap >= 350L) score += minOf(18.0, gap / 40.0)
                    if (stripPunct(nextTok.text) in clauseStarters) score += 8.0
                    if (stripPunct(tok.text) in danglingEnders) score -= 12.0
                    if (score > bestScore) {
                        bestScore = score
                        bestCut = cut
                    }
                }
                result.add(remaining.subList(0, bestCut).toList())
                remaining = remaining.subList(bestCut, remaining.size)
                chunksLeft--
            }
            if (remaining.isNotEmpty()) result.add(remaining.toList())
            return result
        }

        // Pass 3: Format typography & non-overlapping word timings.
        fun formatWord(raw: String, isFirst: Boolean, isLast: Boolean): String {
            var s = raw
            if (isLast && s.length > 1 && !s.endsWith("...") && s.last() in charArrayOf('.', ',', ';', ':')) {
                s = s.dropLast(1)
            }
            if (isFirst) {
                val idx = s.indexOfFirst { it.isLetter() }
                if (idx >= 0) {
                    s = s.substring(0, idx) + s[idx].uppercaseChar() + s.substring(idx + 1)
                }
            }
            return s
        }

        val rawLines = mutableListOf<LyricLine>()
        for (sent in merged) {
            for (chunk in balanceSentence(sent)) {
                val first = chunk.firstOrNull() ?: continue
                val last = chunk.last()
                val startMs = first.startMs
                val endMs = maxOf(startMs + 300L, last.endMs)
                val displays = ArrayList<String>(chunk.size)
                val words = ArrayList<LyricWord>(chunk.size)
                chunk.forEachIndexed { idx, tok ->
                    val disp = formatWord(tok.text, isFirst = idx == 0, isLast = idx == chunk.lastIndex)
                    displays.add(disp)
                    val wStart = tok.startMs.coerceIn(startMs, endMs - 1L)
                    val nextStart = if (idx + 1 < chunk.size) maxOf(wStart + 1L, chunk[idx + 1].startMs) else endMs
                    val wEnd = minOf(endMs, nextStart)
                    words.add(LyricWord(startMs = wStart, durMs = (wEnd - wStart).coerceAtLeast(1L), text = disp))
                }
                rawLines.add(LyricLine(startMs = startMs, endMs = endMs, text = displays.joinToString(" "), words = words))
            }
        }
        if (rawLines.isEmpty()) return emptyList()
        for (idx in 0 until rawLines.lastIndex) {
            val nextStart = rawLines[idx + 1].startMs
            if (rawLines[idx].endMs > nextStart) {
                rawLines[idx] = rawLines[idx].copy(endMs = maxOf(rawLines[idx].startMs + 1L, nextStart))
            }
        }
        return LyricsParser.finalizeLines(rawLines, songDurMs)
    }

    private fun cleanCaptionText(raw: String): String =
        raw.replace('\n', ' ')
            .replace(Regex("""\[[^\]]*\]"""), " ")
            .replace(Regex("""^\s*>>\s*"""), "")
            .replace(Regex("""\s+"""), " ")
            .trim()
}

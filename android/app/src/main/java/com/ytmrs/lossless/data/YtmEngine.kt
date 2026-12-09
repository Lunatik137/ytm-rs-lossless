package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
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
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.net.URI
import java.security.MessageDigest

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

    suspend fun suggestions(query: String): SuggestResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SuggestResponse()
        val root = callWebRemix(
            "music/get_search_suggestions",
            buildJsonObject { put("input", q) }
        )
        val terms = mutableListOf<SuggestTerm>()
        val hits = mutableListOf<CardItem>()
        collectSuggestions(root, terms, hits)
        SuggestResponse(
            suggestions = terms.distinctBy { it.text.lowercase() }.take(8),
            hits = hits.take(6)
        )
    }

    suspend fun search(query: String): SearchResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SearchResponse()
        val root = callWebRemix(
            "search",
            buildJsonObject { put("query", q) }
        )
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
        collectAllTracks(root, tracks)

        val headerTitle = findHeaderText(root, "title") ?: fallbackTitle
        val headerSubtitle = findHeaderText(root, "subtitle") ?: kind.replaceFirstChar { it.uppercase() }
        val headerThumb = findFirstThumb(root) ?: fallbackThumb

        CollectionDetail(
            id = browseId,
            kind = kind,
            title = headerTitle,
            subtitle = headerSubtitle,
            thumb = headerThumb,
            tracks = tracks.distinctBy { it.id },
            platform = PlatformMode.YOUTUBE
        )
    }

    suspend fun setLiked(videoId: String, like: Boolean): Boolean = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext false
        val endpoint = if (like) "like/like" else "like/removelike"
        runCatching {
            callWebRemix(
                endpoint,
                buildJsonObject {
                    put("target", buildJsonObject { put("videoId", videoId) })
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

        val r1 = iosRes["playabilityStatus"]?.jsonObject?.get("reason")?.jsonPrimitive?.contentOrNull
        val r2 = vrRes?.get("playabilityStatus")?.jsonObject?.get("reason")?.jsonPrimitive?.contentOrNull
        val r3 = visionRes?.get("playabilityStatus")?.jsonObject?.get("reason")?.jsonPrimitive?.contentOrNull
        val reason = r1 ?: r2 ?: r3 ?: "No playable stream found for $cleanId"
        error(reason)
    }

    private fun extractStreamFromPlayer(resp: JsonObject): ResolvedAudio? {
        val sd = resp["streamingData"]?.jsonObject ?: return null
        val formats = sd["adaptiveFormats"]?.jsonArray?.mapNotNull { it as? JsonObject }.orEmpty()

        // Prefer unciphered adaptiveFormats by bitrate/codec priority matching src/innertube.rs: 251 (Opus), 140 (AAC 128), 250, 249, 139
        val priority = listOf(251, 140, 250, 249, 139)
        val sortedFormats = formats
            .filter { f ->
                val url = f["url"]?.jsonPrimitive?.contentOrNull
                val mime = f["mimeType"]?.jsonPrimitive?.contentOrNull.orEmpty()
                !url.isNullOrBlank() && mime.startsWith("audio/")
            }
            .sortedWith(
                compareBy<JsonObject> { f ->
                    val itag = f["itag"]?.jsonPrimitive?.intOrNull ?: 0
                    val idx = priority.indexOf(itag)
                    if (idx >= 0) idx else 100
                }.thenByDescending { f ->
                    f["bitrate"]?.jsonPrimitive?.intOrNull ?: 0
                }
            )

        val picked = sortedFormats.firstOrNull()
        if (picked != null) {
            val url = picked["url"]?.jsonPrimitive?.contentOrNull!!
            val itag = picked["itag"]?.jsonPrimitive?.intOrNull ?: 0
            val mime = picked["mimeType"]?.jsonPrimitive?.contentOrNull.orEmpty()
            val bitrateBps = picked["averageBitrate"]?.jsonPrimitive?.intOrNull
                ?: picked["bitrate"]?.jsonPrimitive?.intOrNull
                ?: 128_000
            val durMs = picked["approxDurationMs"]?.jsonPrimitive?.contentOrNull?.toLongOrNull()
                ?: resp["videoDetails"]?.jsonObject?.get("lengthSeconds")?.jsonPrimitive?.contentOrNull?.toLongOrNull()?.times(1000L)
                ?: 0L
            val contentLength = picked["contentLength"]?.jsonPrimitive?.contentOrNull?.toLongOrNull()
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
        val hls = sd["hlsManifestUrl"]?.jsonPrimitive?.contentOrNull
        if (!hls.isNullOrBlank()) {
            val durMs = resp["videoDetails"]?.jsonObject?.get("lengthSeconds")?.jsonPrimitive?.contentOrNull?.toLongOrNull()?.times(1000L)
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

    private fun callWebRemix(endpoint: String, body: JsonObject): JsonObject {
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

        val ck = cookie?.takeIf { it.isNotBlank() }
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
            return json.parseToJsonElement(raw).jsonObject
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
            return json.parseToJsonElement(raw).jsonObject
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
            val chip = el["chipCloudChipRenderer"]?.jsonObject
            if (chip != null) {
                val label = runsText(chip["text"])
                if (label.equals(mood, ignoreCase = true)) {
                    return chip["navigationEndpoint"]?.jsonObject
                        ?.get("browseEndpoint")?.jsonObject
                        ?.get("params")?.jsonPrimitive?.contentOrNull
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
                el["musicCarouselShelfRenderer"]?.jsonObject?.let { parseShelfObj(it)?.let(out::add); return }
                el["musicShelfRenderer"]?.jsonObject?.let { parseShelfObj(it)?.let(out::add); return }
                for (v in el.values) collectShelves(v, out)
            }
            is JsonArray -> el.forEach { collectShelves(it, out) }
            else -> {}
        }
    }

    private fun parseShelfObj(shelf: JsonObject): ShelfItem? {
        val title = runsText(shelf["header"]?.jsonObject?.get("musicCarouselShelfBasicHeaderRenderer")?.jsonObject?.get("title"))
            .ifBlank { runsText(shelf["title"]) }
            .ifBlank { "Recommended" }
        val contents = shelf["contents"]?.jsonArray ?: return null
        val tracks = mutableListOf<TrackItem>()
        val cards = mutableListOf<CardItem>()
        for (item in contents) {
            val obj = item as? JsonObject ?: continue
            obj["musicResponsiveListItemRenderer"]?.jsonObject?.let { r ->
                parseResponsiveItemAsCardOrTrack(r)?.let { (tr, card) ->
                    if (tr != null) tracks.add(tr)
                    if (card != null) cards.add(card)
                }
            }
            obj["musicTwoRowItemRenderer"]?.jsonObject?.let { r ->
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
                val cardShelf = el["musicCardShelfRenderer"]?.jsonObject
                if (cardShelf != null) {
                    val videoId = cardShelf["onTap"]?.jsonObject?.get("watchEndpoint")?.jsonObject?.get("videoId")?.jsonPrimitive?.contentOrNull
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
                el["musicResponsiveListItemRenderer"]?.jsonObject?.let { r ->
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
                el["musicTwoRowItemRenderer"]?.jsonObject?.let { r ->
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
                el["searchSuggestionRenderer"]?.jsonObject?.let { sr ->
                    val text = runsText(sr["suggestion"]).ifBlank {
                        sr["navigationEndpoint"]?.jsonObject?.get("searchEndpoint")?.jsonObject?.get("query")?.jsonPrimitive?.contentOrNull.orEmpty()
                    }
                    if (text.isNotBlank()) terms.add(SuggestTerm(text = text))
                }
                el["historySuggestionRenderer"]?.jsonObject?.let { hr ->
                    val text = runsText(hr["suggestion"])
                    if (text.isNotBlank()) terms.add(SuggestTerm(text = text, forget = "1"))
                }
                el["musicResponsiveListItemRenderer"]?.jsonObject?.let { r ->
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
        val flex = r["flexColumns"]?.jsonArray.orEmpty()
        val col0 = flex.getOrNull(0)?.jsonObject?.get("musicResponsiveListItemFlexColumnRenderer")?.jsonObject?.get("text")
        val col1 = flex.getOrNull(1)?.jsonObject?.get("musicResponsiveListItemFlexColumnRenderer")?.jsonObject?.get("text")
        val title = runsText(col0)
        if (title.isBlank()) return null
        val subRaw = runsText(col1)
        val thumb = lastThumb(r["thumbnail"])

        val videoId = r["playlistItemData"]?.jsonObject?.get("videoId")?.jsonPrimitive?.contentOrNull
            ?: r["overlay"]?.jsonObject?.get("musicItemThumbnailOverlayRenderer")?.jsonObject
                ?.get("content")?.jsonObject?.get("musicPlayButtonRenderer")?.jsonObject
                ?.get("playNavigationEndpoint")?.jsonObject?.get("watchEndpoint")?.jsonObject
                ?.get("videoId")?.jsonPrimitive?.contentOrNull
            ?: r["navigationEndpoint"]?.jsonObject?.get("watchEndpoint")?.jsonObject?.get("videoId")?.jsonPrimitive?.contentOrNull

        val browseEndpoint = r["navigationEndpoint"]?.jsonObject?.get("browseEndpoint")?.jsonObject
        val browseId = browseEndpoint?.get("browseId")?.jsonPrimitive?.contentOrNull
        val pageType = browseEndpoint
            ?.get("browseEndpointContextSupportedConfigs")?.jsonObject
            ?.get("browseEndpointContextMusicConfig")?.jsonObject
            ?.get("pageType")?.jsonPrimitive?.contentOrNull.orEmpty()

        if (!videoId.isNullOrBlank()) {
            val durSec = parseDurationFromSub(subRaw) ?: parseDurationFromFixed(r["fixedColumns"]?.jsonArray)
            val artist = cleanArtistSub(subRaw)
            val tr = TrackItem(
                id = videoId,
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

        val nav = r["navigationEndpoint"]?.jsonObject
        val videoId = nav?.get("watchEndpoint")?.jsonObject?.get("videoId")?.jsonPrimitive?.contentOrNull
        if (!videoId.isNullOrBlank()) {
            val tr = TrackItem(id = videoId, title = title, artist = cleanArtistSub(sub), thumb = thumb)
            return CardItem(title = title, subtitle = sub, thumb = thumb, kind = "song", id = videoId, track = tr)
        }
        val browse = nav?.get("browseEndpoint")?.jsonObject
        val browseId = browse?.get("browseId")?.jsonPrimitive?.contentOrNull ?: return null
        val pageType = browse["browseEndpointContextSupportedConfigs"]?.jsonObject
            ?.get("browseEndpointContextMusicConfig")?.jsonObject
            ?.get("pageType")?.jsonPrimitive?.contentOrNull.orEmpty()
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
            val hdr = el["musicResponsiveHeaderRenderer"]?.jsonObject
                ?: el["musicDetailHeaderRenderer"]?.jsonObject
                ?: el["musicImmersiveHeaderRenderer"]?.jsonObject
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
            val hdr = el["musicResponsiveHeaderRenderer"]?.jsonObject
                ?: el["musicDetailHeaderRenderer"]?.jsonObject
                ?: el["musicImmersiveHeaderRenderer"]?.jsonObject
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
            return runs.mapNotNull { (it as? JsonObject)?.get("text")?.jsonPrimitive?.contentOrNull }.joinToString("")
        }
        return obj["simpleText"]?.jsonPrimitive?.contentOrNull.orEmpty()
    }

    private fun lastThumb(el: JsonElement?): String? {
        val obj = el as? JsonObject ?: return null
        val thumbs = obj["musicThumbnailRenderer"]?.jsonObject?.get("thumbnail")?.jsonObject?.get("thumbnails") as? JsonArray
            ?: obj["thumbnail"]?.jsonObject?.get("thumbnails") as? JsonArray
            ?: obj["thumbnails"] as? JsonArray
            ?: return null
        return thumbs.lastOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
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
        val first = arr?.firstOrNull()?.jsonObject?.get("musicResponsiveListItemFixedColumnRenderer")?.jsonObject?.get("text")
        return parseDurationFromSub(runsText(first))
    }
}

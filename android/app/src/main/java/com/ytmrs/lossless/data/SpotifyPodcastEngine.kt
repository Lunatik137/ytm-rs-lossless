package com.ytmrs.lossless.data

import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.net.URLEncoder

class SpotifyPodcastEngine(
    private val http: OkHttpClient,
    private val spotify: SpotifyEngine,
    private val filesDir: File? = null
) {
    private val json = Json { ignoreUnknownKeys = true; isLenient = true; encodeDefaults = true }
    private val cacheDir = filesDir?.let { File(it, "podcast_cache") }

    private val vnCuratedShows = listOf(
        SpotifyPodcastShow("39GCuBVNprJymsZifdwmjg", "Have A Sip", "Vietcetera"),
        SpotifyPodcastShow("3vhBp6pPJEYgGfOXGU8ogu", "Tri Kỷ Cảm Xúc", "Tri Kỷ Cảm Xúc"),
        SpotifyPodcastShow("6vcyNclFEFyS2pVSKFEWJo", "Vì sao thế nhỉ!", "Vì sao thế nhỉ!"),
        SpotifyPodcastShow("5J2nTzOEHjr5lQd48cEr34", "Hêu Podcast", "Hêu Podcast")
    )

    private val showCache = android.util.LruCache<String, Pair<Long, Pair<SpotifyPodcastShow, List<SpotifyPodcastEpisode>>>>(8)

    suspend fun cachedDiscovery(): SpotifyPodcastFeed? = withContext(Dispatchers.IO) {
        readCache("discovery")?.let { runCatching { json.decodeFromString<SpotifyPodcastFeed>(it) }.getOrNull() }
    }

    suspend fun homeFeed(): SpotifyPodcastFeed = withContext(Dispatchers.IO) {
        val discovery = async { runCatching { publicDiscovery() }.getOrNull() }
        var feed = if (spotify.isSignedIn) {
            runCatching {
                val vars = buildJsonObject {
                    put("timeZone", "Asia/Ho_Chi_Minh")
                    put("sp_t", "")
                    put("facet", "podcasts-chip")
                    put("sectionItemsLimit", 12)
                    put("homeEndUserIntegration", "INTEGRATION_WEB_PLAYER")
                    put("includeHomeChapterVideoCards", true)
                    put("includeEpisodeContentRatingsV2", false)
                }
                SpotifyPodcastPayload.home(spotify.pathfinder("home", vars))
            }.getOrDefault(SpotifyPodcastFeed())
        } else SpotifyPodcastFeed()

        val pub = discovery.await()
        if (pub != null && (pub.episodes.isNotEmpty() || pub.shows.any { it.artwork != null })) {
            val showIds = feed.shows.map { it.id }.toMutableSet()
            val epIds = feed.episodes.map { it.id }.toMutableSet()
            feed = feed.copy(
                shows = feed.shows + pub.shows.filter { showIds.add(it.id) },
                episodes = feed.episodes + pub.episodes.filter { epIds.add(it.id) }
            )
        }
        if (feed.shows.isNotEmpty() || feed.episodes.isNotEmpty()) {
            if (pub != null && pub.episodes.isNotEmpty()) writeCache("discovery", json.encodeToString(pub))
            feed
        } else {
            cachedDiscovery()
                ?: SpotifyPodcastFeed(shows = vnCuratedShows)
        }
    }

    suspend fun publicDiscovery(): SpotifyPodcastFeed = coroutineScope {
        fun chart(name: String) = async(Dispatchers.IO) {
            val url = "https://podcastcharts.byspotify.com/api/charts/$name?region="
            httpGet(url + "vn")?.takeUnless { it.trim() == "[]" } ?: httpGet(url + "us")
        }
        val showsJob = chart("top-podcasts")
        val epsJob = chart("top-episodes")
        val local = vnCuratedShows.map { show -> async(Dispatchers.IO) {
            runCatching { publicPage(show.id, show) }.getOrNull() ?: (show to emptyList())
        } }.map { it.await() }
        val shows = local.map { it.first }.toMutableList()
        val showIds = shows.map { it.id }.toMutableSet()
        val episodes = local.flatMap { it.second.take(3) }.distinctBy { it.id }.toMutableList()
        val epIds = episodes.map { it.id }.toMutableSet()

        showsJob.await()?.let { raw ->
            runCatching { json.parseToJsonElement(raw) as? JsonArray }.getOrNull()?.take(20)?.forEach { el ->
                val o = el.objOrNull ?: return@forEach
                val id = spotifyEntityId(o["showUri"]?.primOrNull?.contentOrNull.orEmpty(), "show") ?: return@forEach
                val title = o["showName"]?.primOrNull?.contentOrNull?.trim().orEmpty()
                if (title.isEmpty() || !showIds.add(id)) return@forEach
                shows.add(
                    SpotifyPodcastShow(
                        id = id,
                        title = title,
                        publisher = o["showPublisher"]?.primOrNull?.contentOrNull.orEmpty(),
                        artwork = o["showImageUrl"]?.primOrNull?.contentOrNull,
                        description = o["showDescription"]?.primOrNull?.contentOrNull.orEmpty()
                    )
                )
            }
        }
        epsJob.await()?.let { raw ->
            runCatching { json.parseToJsonElement(raw) as? JsonArray }.getOrNull()?.take(20)?.forEach { el ->
                val o = el.objOrNull ?: return@forEach
                val id = spotifyEntityId(o["episodeUri"]?.primOrNull?.contentOrNull.orEmpty(), "episode") ?: return@forEach
                val title = o["episodeName"]?.primOrNull?.contentOrNull?.trim().orEmpty()
                if (title.isEmpty() || !epIds.add(id)) return@forEach
                val show = o["showUri"]?.primOrNull?.contentOrNull?.let { spotifyEntityId(it, "show") }?.let { sid ->
                    SpotifyPodcastShow(
                        id = sid,
                        title = o["showName"]?.primOrNull?.contentOrNull.orEmpty(),
                        publisher = o["showPublisher"]?.primOrNull?.contentOrNull.orEmpty(),
                        artwork = o["showImageUrl"]?.primOrNull?.contentOrNull
                    )
                }
                episodes.add(
                    SpotifyPodcastEpisode(
                        id = id,
                        title = title,
                        description = o["episodeDescription"]?.primOrNull?.contentOrNull.orEmpty(),
                        artwork = o["episodeImageUrl"]?.primOrNull?.contentOrNull ?: o["showImageUrl"]?.primOrNull?.contentOrNull,
                        durationMs = o["durationMs"]?.primOrNull?.longOrNull ?: 0L,
                        releaseDate = o["releaseDate"]?.primOrNull?.contentOrNull?.take(10).orEmpty(),
                        show = show
                    )
                )
            }
        }
        SpotifyPodcastFeed(shows = shows, episodes = episodes)
    }

    suspend fun followedShows(): List<SpotifyPodcastShow> = withContext(Dispatchers.IO) {
        if (!spotify.isSignedIn) return@withContext emptyList()
        runCatching {
            val v = spotify.webApiGet("https://api.spotify.com/v1/me/shows?limit=50&offset=0")
            (v["items"]?.arrOrNull ?: error("Missing Spotify library")).mapNotNull { el ->
                el.objOrNull?.get("show")?.objOrNull?.let { SpotifyPodcastPayload.show(it) }
            }
        }.getOrElse {
            runCatching {
                val pf = spotify.pathfinder("libraryV3", buildJsonObject {
                    put("filters", buildJsonArray { add(JsonPrimitive("Podcasts & Shows")) })
                    put("textFilter", "")
                    put("features", buildJsonArray { add(JsonPrimitive("LIKED_SONGS")); add(JsonPrimitive("YOUR_EPISODES_V2")) })
                    put("limit", 50)
                    put("offset", 0)
                    put("flatten", false)
                    put("includeFoldersWhenFlattening", true)
                })
                (pf["data"]?.objOrNull?.get("me")?.objOrNull?.get("libraryV3")?.objOrNull?.get("items")?.arrOrNull
                    ?: error("Missing Spotify shows"))
                    .mapNotNull { el -> el.objOrNull?.get("item")?.objOrNull?.let { SpotifyPodcastPayload.show(it) } }
            }.getOrThrow()
        }
    }

    private val latestCache = android.util.LruCache<String, Pair<Long, List<SpotifyPodcastEpisode>>>(50)

    suspend fun latestEpisodes(show: SpotifyPodcastShow): List<SpotifyPodcastEpisode> = withContext(Dispatchers.IO) {
        val id = spotifyEntityId(show.id, "show") ?: return@withContext emptyList()
        latestCache.get(id)?.let { (time, cached) ->
            if (android.os.SystemClock.elapsedRealtime() - time < 120_000) return@withContext cached
        }
        publicPage(id, show)?.second.orEmpty().take(3)
    }

    private fun publicPage(id: String, fallback: SpotifyPodcastShow? = null): Pair<SpotifyPodcastShow, List<SpotifyPodcastEpisode>>? {
        val uri = "spotify:show:$id"
        val page = httpGet("https://open.spotify.com/show/$id")?.let { extractInitialState(it, uri) } ?: return null
        val show = SpotifyPodcastPayload.show(page, uri) ?: fallback ?: return null
        val rows = page["pages"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { el ->
            val data = el.objOrNull?.get("entity")?.objOrNull ?: el.objOrNull ?: return@mapNotNull null
            SpotifyPodcastPayload.episode(data, fallbackShow = show)
        }
        if (rows.isNotEmpty()) latestCache.put(id, android.os.SystemClock.elapsedRealtime() to rows.take(3))
        return show to rows
    }

    suspend fun showAndEpisodes(showId: String, offset: Int = 0, limit: Int = 20): Pair<SpotifyPodcastShow, List<SpotifyPodcastEpisode>> =
        withContext(Dispatchers.IO) {
            val bare = spotifyEntityId(showId, "show") ?: error("Mã podcast không hợp lệ")
            val cacheKey = "$bare:$offset:$limit"
            showCache.get(cacheKey)?.let { (stamp, result) ->
                if (android.os.SystemClock.elapsedRealtime() - stamp < 180_000) return@withContext result
            }
            var resolvedShow: SpotifyPodcastShow? = null
            var episodes: List<SpotifyPodcastEpisode> = emptyList()

            if (offset == 0) {
                runCatching {
                    publicPage(bare)?.let { (details, rows) ->
                        resolvedShow = details
                        episodes = rows
                    }
                }
            }
            if (resolvedShow == null) {
                resolvedShow = runCatching {
                    SpotifyPodcastPayload.show(spotify.webApiGet("https://api.spotify.com/v1/shows/$bare?market=VN"), "spotify:show:$bare")
                }.getOrNull() ?: runCatching {
                    val pf = spotify.pathfinder("queryShowMetadataV2", buildJsonObject {
                        put("uri", "spotify:show:$bare")
                        put("includeContentCapabilityTrait", false)
                        put("includeEpisodeContentRatingsV2", false)
                    })
                    pf["data"]?.objOrNull?.get("podcastUnionV2")?.objOrNull?.let {
                        SpotifyPodcastPayload.show(it, "spotify:show:$bare")
                    }
                }.getOrNull()
            }
            val show = resolvedShow ?: error("Không tìm thấy thông tin podcast")
            if (episodes.isEmpty()) {
                episodes = runCatching {
                    val v = spotify.webApiGet("https://api.spotify.com/v1/shows/$bare/episodes?limit=$limit&offset=$offset&market=VN")
                    v["items"]?.arrOrNull.orEmpty().mapNotNull { el ->
                        el.objOrNull?.let { SpotifyPodcastPayload.episode(it, fallbackShow = show) }
                    }
                }.getOrDefault(emptyList())
            }
            if (episodes.isEmpty()) {
                episodes = runCatching {
                    val pf = spotify.pathfinder("queryPodcastEpisodes", buildJsonObject {
                        put("uri", "spotify:show:$bare")
                        put("offset", offset)
                        put("limit", limit)
                        put("includeEpisodeContentRatingsV2", true)
                    })
                    val items = pf["data"]?.objOrNull?.get("podcastUnionV2")?.objOrNull?.get("episodesV2")?.objOrNull?.get("items")?.arrOrNull
                        ?: pf["data"]?.objOrNull?.get("show")?.objOrNull?.get("episodes")?.objOrNull?.get("items")?.arrOrNull
                        ?: JsonArray(emptyList())
                    items.mapNotNull { el ->
                        val obj = el.objOrNull?.get("entity")?.objOrNull ?: el.objOrNull ?: return@mapNotNull null
                        SpotifyPodcastPayload.episode(obj, fallbackShow = show)
                    }
                }.getOrDefault(emptyList())
            }
            if (offset == 0) {
                val feed = rss(show)
                val byTitle = feed.associateBy { it.title.trim().lowercase() }
                val merged = episodes.map { ep ->
                    val match = byTitle[ep.title.trim().lowercase()]
                    if (match == null) ep else ep.copy(audioPreviewURL = match.audioPreviewURL)
                }
                episodes = (merged + feed).distinctBy { it.title.trim().lowercase() }.take(limit)
            }
            val result = show to episodes
            if (episodes.isNotEmpty()) showCache.put(cacheKey, android.os.SystemClock.elapsedRealtime() to result)
            result
        }

    suspend fun audioUrl(ep: SpotifyPodcastEpisode): String? = withContext(Dispatchers.IO) {
        fun direct(e: SpotifyPodcastEpisode) = listOfNotNull(e.audioPreviewURL, e.previewURL?.takeUnless { e.videoPreview })
            .firstOrNull { it.startsWith("https://") }
        direct(ep)?.let { return@withContext it }
        ep.show?.let { show ->
            rss(show).firstOrNull { it.title.trim().equals(ep.title.trim(), true) }
                ?.audioPreviewURL?.let { return@withContext it }
        }
        val bare = spotifyEntityId(ep.id, "episode") ?: return@withContext null
        val raw = httpGet(ep.url)?.let { extractInitialState(it, "spotify:episode:$bare") }
            ?: runCatching { spotify.webApiGet("https://api.spotify.com/v1/episodes/$bare?market=VN") }.getOrNull()
        raw?.let { SpotifyPodcastPayload.episode(it, fallbackShow = ep.show) }?.let(::direct)
    }

    private fun rss(show: SpotifyPodcastShow): List<SpotifyPodcastEpisode> = runCatching {
        val cacheName = "rss_" + show.id.filter { it.isLetterOrDigit() }
        val feedUrl = readCache(cacheName) ?: run {
            val query = URLEncoder.encode(show.title, "UTF-8")
            val raw = httpGet("https://itunes.apple.com/search?term=$query&entity=podcast&limit=8") ?: return emptyList()
            fun norm(s: String) = s.filter { it.isLetterOrDigit() }.lowercase()
            val row = json.parseToJsonElement(raw).objOrNull?.get("results")?.arrOrNull?.mapNotNull { it.objOrNull }
                ?.firstOrNull {
                    val author = norm(it["artistName"]?.primOrNull?.contentOrNull.orEmpty())
                    norm(it["collectionName"]?.primOrNull?.contentOrNull.orEmpty()) == norm(show.title) &&
                        (show.publisher.isBlank() || author.contains(norm(show.publisher)))
                } ?: return emptyList()
            row["feedUrl"]?.primOrNull?.contentOrNull?.takeIf { it.startsWith("https://") }
                ?.also { writeCache(cacheName, it) } ?: return emptyList()
        }
        val xml = httpGet(feedUrl) ?: return emptyList()
        val parser = android.util.Xml.newPullParser()
        parser.setInput(xml.reader())
        val result = mutableListOf<SpotifyPodcastEpisode>()
        var inside = false
        var title = ""
        var audio = ""
        var duration = 0L
        while (parser.eventType != org.xmlpull.v1.XmlPullParser.END_DOCUMENT && result.size < 40) {
            if (parser.eventType == org.xmlpull.v1.XmlPullParser.START_TAG) {
                when (parser.name.substringAfter(':')) {
                    "item" -> { inside = true; title = ""; audio = ""; duration = 0L }
                    "title" -> if (inside) title = parser.nextText().trim()
                    "duration" -> if (inside) duration = parser.nextText().trim().split(':').fold(0L) { acc, v -> acc * 60 + (v.toLongOrNull() ?: 0) } * 1000L
                    "enclosure" -> if (inside && parser.getAttributeValue(null, "type").orEmpty().startsWith("audio/")) audio = parser.getAttributeValue(null, "url").orEmpty()
                }
            } else if (parser.eventType == org.xmlpull.v1.XmlPullParser.END_TAG && parser.name == "item") {
                inside = false
                if (title.isNotEmpty() && audio.startsWith("https://")) result += SpotifyPodcastEpisode(
                    id = "rss-" + java.util.UUID.nameUUIDFromBytes((show.id + title).toByteArray()), title = title,
                    show = show, artwork = show.artwork, durationMs = duration, audioPreviewURL = audio)
            }
            parser.next()
        }
        result.toList()
    }.getOrDefault(emptyList())

    suspend fun searchShows(query: String, offset: Int = 0): List<SpotifyPodcastShow> = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext emptyList()
        val pf = runCatching {
            val res = spotify.pathfinder("searchPodcasts", buildJsonObject {
                put("searchTerm", q)
                put("offset", offset)
                put("limit", 10)
                put("includeAudiobooks", false)
            })
            res["data"]?.objOrNull?.get("searchV2")?.objOrNull?.get("podcasts")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
                .mapNotNull { el ->
                    val o = el.objOrNull ?: return@mapNotNull null
                    SpotifyPodcastPayload.show(o["data"]?.objOrNull ?: o, o["uri"]?.primOrNull?.contentOrNull)
                }
        }.getOrDefault(emptyList())
        if (pf.isNotEmpty()) return@withContext pf
        runCatching {
            val enc = URLEncoder.encode(q, "UTF-8")
            val v = spotify.webApiGet("https://api.spotify.com/v1/search?q=$enc&type=show&market=VN&limit=10&offset=$offset")
            v["shows"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { el ->
                el.objOrNull?.let { SpotifyPodcastPayload.show(it) }
            }
        }.getOrDefault(emptyList())
    }

    suspend fun setShowFollowed(showId: String, follow: Boolean): Boolean = withContext(Dispatchers.IO) {
        val id = spotifyEntityId(showId, "show") ?: return@withContext false
        if (!spotify.isSignedIn) return@withContext false
        val op = if (follow) "addToLibrary" else "removeFromLibrary"
        val vars = buildJsonObject {
            put("libraryItemUris", buildJsonArray { add(JsonPrimitive("spotify:show:$id")) })
            if (follow) put("interactionId", kotlinx.serialization.json.JsonNull)
        }
        runCatching {
            val response = spotify.pathfinder(op, vars)
            check(response["data"]?.objOrNull != null && response["errors"]?.arrOrNull.orEmpty().isEmpty())
            true
        }.getOrElse {
            runCatching {
                spotify.webApiRequest("https://api.spotify.com/v1/me/library?uris=spotify:show:$id", if (follow) "PUT" else "DELETE")
                true
            }.getOrDefault(false)
        }
    }

    private fun extractInitialState(html: String, uri: String): JsonObject? {
        val marker = """<script id="initialState""""
        val start = html.indexOf(marker).takeIf { it >= 0 } ?: return null
        val gt = html.indexOf('>', start).takeIf { it >= 0 } ?: return null
        val end = html.indexOf("</script>", gt).takeIf { it > gt } ?: return null
        val encoded = html.substring(gt + 1, end).trim()
        return runCatching {
            val decoded = String(Base64.decode(encoded, Base64.DEFAULT), Charsets.UTF_8)
            json.parseToJsonElement(decoded).objOrNull?.get("entities")?.objOrNull?.get("items")?.objOrNull?.get(uri)?.objOrNull
        }.getOrNull()
    }

    private fun httpGet(url: String): String? = runCatching {
        http.newCall(Request.Builder().url(url).header("User-Agent", "Mozilla/5.0").build()).execute().use { r ->
            if (r.isSuccessful) r.body?.string() else null
        }
    }.getOrNull()

    private fun readCache(name: String): String? = runCatching {
        val f = File(cacheDir ?: return null, "$name.json")
        if (f.isFile && System.currentTimeMillis() - f.lastModified() < 7L * 86_400_000L) f.readText() else null
    }.getOrNull()

    private fun writeCache(name: String, body: String) {
        runCatching {
            val d = cacheDir ?: return
            d.mkdirs()
            File(d, "$name.json").writeText(body)
        }
    }
}

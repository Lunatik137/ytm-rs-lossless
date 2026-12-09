package com.ytmrs.lossless.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.net.URLEncoder
import java.util.concurrent.TimeUnit

class ApiClient(initialBaseUrl: String = DEFAULT_BASE_URL) {
    companion object {
        const val DEFAULT_BASE_URL = "http://127.0.0.1:26541"
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()
    }

    @Volatile
    var baseUrl: String = initialBaseUrl.trimEnd('/')

    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
        coerceInputValues = true
    }

    val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(15, TimeUnit.SECONDS)
        .build()

    private fun enc(v: String): String = URLEncoder.encode(v, "UTF-8")

    private suspend fun getRaw(path: String): String = withContext(Dispatchers.IO) {
        val req = Request.Builder()
            .url("${baseUrl.trimEnd('/')}$path")
            .get()
            .build()
        http.newCall(req).execute().use { resp ->
            val body = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                throw IllegalStateException("HTTP ${resp.code}: ${body.take(180)}")
            }
            body
        }
    }

    private suspend fun postRaw(path: String, jsonBody: String): String = withContext(Dispatchers.IO) {
        val req = Request.Builder()
            .url("${baseUrl.trimEnd('/')}$path")
            .post(jsonBody.toRequestBody(JSON_MEDIA))
            .build()
        http.newCall(req).execute().use { resp ->
            val body = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                throw IllegalStateException("HTTP ${resp.code}: ${body.take(180)}")
            }
            body
        }
    }

    suspend fun ping(): Boolean = runCatching {
        getRaw("/api/status").isNotBlank()
    }.getOrDefault(false)

    suspend fun ytmHome(): YtmHomeResponse {
        val raw = getRaw("/api/ytm/home")
        return json.decodeFromString(raw)
    }

    suspend fun spotifyHome(): SpotifyHomeResponse {
        val raw = getRaw("/api/spotify/home")
        return json.decodeFromString(raw)
    }

    suspend fun ytmLibrary(): YtmLibraryResponse {
        val raw = getRaw("/api/ytm/library")
        return json.decodeFromString(raw)
    }

    suspend fun spotifyLibrary(): SpotifyLibraryResponse {
        val raw = getRaw("/api/spotify/library")
        return json.decodeFromString(raw)
    }

    suspend fun suggest(mode: PlatformMode, query: String): SuggestResponse {
        val q = query.trim()
        if (q.isEmpty()) return SuggestResponse()
        val ep = when (mode) {
            PlatformMode.YOUTUBE -> "/api/ytm/suggest?q=${enc(q)}"
            PlatformMode.SPOTIFY -> "/api/spotify/suggest?q=${enc(q)}"
        }
        val raw = getRaw(ep)
        return json.decodeFromString(raw)
    }

    suspend fun search(mode: PlatformMode, query: String): SearchResponse {
        val q = query.trim()
        if (q.isEmpty()) return SearchResponse(query = q)
        val ep = when (mode) {
            PlatformMode.YOUTUBE -> "/api/ytm/search?q=${enc(q)}"
            PlatformMode.SPOTIFY -> "/api/spotify/search?q=${enc(q)}"
        }
        val raw = getRaw(ep)
        return json.decodeFromString(raw)
    }

    suspend fun prepareStream(track: TrackItem): StreamPrepareResponse {
        val payload = JsonObject(
            mapOf(
                "id" to JsonPrimitive(track.id),
                "title" to JsonPrimitive(track.title),
                "artist" to JsonPrimitive(track.artist),
                "album" to JsonPrimitive(track.album.orEmpty()),
                "duration_sec" to JsonPrimitive(track.effectiveDurationSec)
            )
        ).toString()
        val raw = postRaw("/api/stream/prepare", payload)
        val parsed = json.decodeFromString<StreamPrepareResponse>(raw)
        val absUrl = if (parsed.url.startsWith("http://") || parsed.url.startsWith("https://")) {
            parsed.url
        } else {
            "${baseUrl.trimEnd('/')}${parsed.url}"
        }
        return parsed.copy(url = absUrl)
    }

    suspend fun lyrics(track: TrackItem): LyricsResponse {
        val path = "/api/lyrics?id=${enc(track.id)}&title=${enc(track.title)}&artist=${enc(track.artist)}"
        val raw = getRaw(path)
        val obj = json.parseToJsonElement(raw).jsonObject
        val lines = obj["lines"]?.jsonArray?.mapNotNull { el ->
            val o = el.jsonObject
            val text = o["text"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            LyricLine(
                startMs = o["start_ms"]?.jsonPrimitive?.intOrNull?.toLong() ?: 0L,
                text = text,
                translation = o["translation"]?.jsonPrimitive?.contentOrNull
            )
        }.orEmpty()
        return LyricsResponse(
            lines = lines,
            plain = obj["plain"]?.jsonPrimitive?.contentOrNull,
            source = obj["source"]?.jsonPrimitive?.contentOrNull
        )
    }

    suspend fun setLiked(trackId: String, like: Boolean): Boolean = runCatching {
        val payload = JsonObject(
            mapOf(
                "id" to JsonPrimitive(trackId),
                "like" to JsonPrimitive(like)
            )
        ).toString()
        val raw = postRaw("/api/like", payload)
        json.parseToJsonElement(raw).jsonObject["ok"]?.jsonPrimitive?.booleanOrNull ?: true
    }.getOrDefault(false)
}

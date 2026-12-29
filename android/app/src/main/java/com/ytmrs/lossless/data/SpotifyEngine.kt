package com.ytmrs.lossless.data

import android.content.SharedPreferences
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import java.util.Base64
import java.util.TimeZone
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

private typealias SearchPage = Pair<SearchResponse, List<CardItem>>

class SpotifyEngine(
    private val http: OkHttpClient,
    private val prefs: SharedPreferences
) {
    @Volatile
    var spDc: String? = null

    private val mutex = Mutex()
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }
    private val jsonMime = "application/json".toMediaType()

    private fun jsonBody(payload: String) =
        payload.toByteArray(Charsets.UTF_8).toRequestBody(jsonMime)

    private data class Session(
        val spDcUsed: String?,
        val accessToken: String,
        val clientToken: String,
        val clientVersion: String,
        val deviceId: String,
        val bundleUrl: String,
        val hashes: Map<String, String>,
        val createdAtMs: Long
    )

    private var cachedSession: Session? = null
    // Suggestions and explicit searches for the same text share one request.
    private class SearchSlot {
        val mutex = Mutex()
        var page: SearchPage? = null
        var savedAt = 0L
    }
    private val searchCache = object : LinkedHashMap<Pair<Long, String>, SearchSlot>(24, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Pair<Long, String>, SearchSlot>?) = size > 24
    }
    private val accountVersion = java.util.concurrent.atomic.AtomicLong()
    private var cachedTotpSecret: Pair<Int, ByteArray>? = null

    val isSignedIn: Boolean
        get() = !spDc.isNullOrBlank()

    companion object {
        private const val OPEN_URL = "https://open.spotify.com/"
        private const val SECRETS_URL =
            "https://code.thetadev.de/ThetaDev/spotify-secrets/raw/branch/main/secrets/secretDict.json"
        private const val CDN_BASE = "https://open.spotifycdn.com/cdn/build/web-player/"
        private const val SESSION_TTL_MS = 30L * 60L * 1000L
        private const val UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"

        private const val FALLBACK_VER = 61
        private val FALLBACK_BYTES = byteArrayOf(
            44, 55, 47, 42, 70, 40, 34, 114, 76, 74, 50, 111, 120,
            97, 75, 76, 94, 102, 43, 69, 49, 120, 118, 80, 64, 78
        )

        private val REQUIRED_OPS = listOf(
            "home",
            "searchDesktop",
            "fetchPlaylist",
            "getAlbum",
            "queryArtistOverview",
            "fetchLibraryTracks",
            "libraryV3",
            "profileAttributes",
            "addToLibrary",
            "removeFromLibrary",
            "browseAll"
        )

        private val FALLBACK_HASHES = mapOf(
            "searchDesktop" to "dd4baf2c2759133c5422531bda654eadd8363589991778e0496abb8b9d9a40bc",
            "home" to "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b",
            "getAlbum" to "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f",
            "queryArtistOverview" to "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7",
            "addToLibrary" to "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
            "removeFromLibrary" to "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
            "browseAll" to "dbd8b55e09a58afc52eab438bc228ba28fd72ac2f2148c6c26354980e4579001"
        )

        internal fun parseStrictChunkUrls(js: String): List<String> {
            val nameMaps = mutableListOf<List<Pair<String, String>>>()
            val hashMaps = mutableListOf<Map<String, String>>()
            var idx = 0
            while (idx < js.length) {
                val start = js.indexOf('{', idx)
                if (start < 0) break
                val end = js.indexOf('}', start + 1)
                if (end < 0) break
                idx = start + 1
                val len = end - start - 1
                if (len < 8 || len > 25000) continue
                val body = js.substring(start + 1, end)
                if ('"' !in body) continue
                val pairs = parseIdMapBody(body) ?: continue
                val allHex8 = pairs.all { (_, v) -> isHex8(v) }
                if (allHex8) {
                    hashMaps.add(pairs.toMap())
                } else {
                    nameMaps.add(pairs)
                }
            }
            val urls = LinkedHashSet<String>()
            for (nm in nameMaps) {
                for (hm in hashMaps) {
                    for ((id, name) in nm) {
                        val h = hm[id] ?: continue
                        if (h == name) continue
                        urls.add("$CDN_BASE$name.$h.js")
                    }
                }
            }
            val priorityHints = listOf("search", "home", "playlist", "album", "artist", "library")
            return urls.sortedBy { u ->
                val lower = u.lowercase()
                val prio = priorityHints.indexOfFirst { lower.contains(it) }
                if (prio >= 0) prio else 100
            }
        }

        private fun parseIdMapBody(body: String): List<Pair<String, String>>? {
            val out = ArrayList<Pair<String, String>>()
            var pos = 0
            while (pos < body.length) {
                val comma = body.indexOf(',', pos).let { if (it < 0) body.length else it }
                val colon = body.indexOf(':', pos)
                if (colon <= pos || colon >= comma) return null
                // Validate numeric ID
                for (i in pos until colon) {
                    if (!body[i].isDigit()) return null
                }
                // Validate quoted value
                if (colon + 2 >= comma || body[colon + 1] != '"' || body[comma - 1] != '"') return null
                for (i in (colon + 2) until (comma - 1)) {
                    if (body[i] == '"') return null
                }
                val id = body.substring(pos, colon)
                val valStr = body.substring(colon + 2, comma - 1)
                if (id.isEmpty() || valStr.isEmpty()) return null
                out.add(id to valStr)
                pos = comma + 1
            }
            return if (out.size >= 2) out else null
        }

        private fun isHex8(s: String): Boolean {
            if (s.length != 8) return false
            for (c in s) {
                if (c !in '0'..'9' && c !in 'a'..'f' && c !in 'A'..'F') return false
            }
            return true
        }
    }

    fun invalidateSession() {
        accountVersion.incrementAndGet()
        synchronized(searchCache) { searchCache.clear() }
        cachedSession = null
    }

    private suspend fun ensureSession(force: Boolean = false): Session = mutex.withLock {
        val now = System.currentTimeMillis()
        val cur = cachedSession
        val dc = spDc?.takeIf { it.isNotBlank() }
        if (!force && cur != null && cur.spDcUsed == dc && now - cur.createdAtMs < SESSION_TTL_MS) {
            return cur
        }

        // 1. Bootstrap open.spotify.com HTML -> sp_t cookie, appServerConfig, web-player bundle URL
        val openReq = Request.Builder()
            .url(OPEN_URL)
            .header("User-Agent", UA)
            .header("Accept-Language", "en-US,en;q=0.9")
            .build()

        var deviceId = UUID.randomUUID().toString()
        val html: String
        http.newCall(openReq).execute().use { resp ->
            val spT = resp.headers("Set-Cookie")
                .firstNotNullOfOrNull { h ->
                    h.split(";")
                        .map { it.trim() }
                        .firstOrNull { it.startsWith("sp_t=") }
                        ?.substringAfter("sp_t=")
                }
            if (!spT.isNullOrBlank()) deviceId = spT
            html = resp.body?.string().orEmpty()
        }

        val configB64 = between(html, """<script id="appServerConfig" type="text/plain">""", "</script>")
            ?.trim()
            .orEmpty()
        val clientVersion = if (configB64.isNotBlank()) {
            runCatching {
                val decoded = String(Base64.getDecoder().decode(configB64), Charsets.UTF_8)
                json.parseToJsonElement(decoded).objOrNull?.get("clientVersion")?.primOrNull?.contentOrNull
            }.getOrNull()
        } else {
            null
        } ?: "1.2.58.0"

        val bundleUrl = Regex("""src="([^"]*web-player/web-player[^"]*\.js)"""")
            .find(html)?.groupValues?.getOrNull(1)
            ?.let { if (it.startsWith("http")) it else "https://open.spotify.com$it" }
            ?: error("Could not locate Spotify web-player JS bundle")

        // 2. Discover or reuse persisted GraphQL query hashes
        val cachedHashes = if (prefs.getString("sp_hashes_bundle_v2", null) == bundleUrl) {
            prefs.getString("sp_hashes_map_v2", null)?.let { raw ->
                runCatching { json.decodeFromString<Map<String, String>>(raw) }.getOrNull()
            }
        } else null
        val hashes = FALLBACK_HASHES + cachedHashes.orEmpty()

        // 3. TOTP + /api/token
        val (ver, secretBytes) = getTotpSecret()
        val totp = generateTotp(secretBytes, now / 1000L)
        val cookieHeader = buildString {
            append("sp_t=").append(deviceId)
            if (dc != null) append("; sp_dc=").append(dc)
        }
        val tokenUrl =
            "https://open.spotify.com/api/token?reason=init&productType=web-player&totp=$totp&totpServer=$totp&totpVer=$ver"
        val tokenReq = Request.Builder()
            .url(tokenUrl)
            .header("Cookie", cookieHeader)
            .header("User-Agent", UA)
            .header("Referer", OPEN_URL)
            .build()
        val (accessToken, clientId) = http.newCall(tokenReq).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) error("Spotify /api/token HTTP ${resp.code}")
            val obj = json.parseToJsonElement(raw).objOrNull ?: error("Invalid Spotify token JSON")
            if (dc != null && obj["isAnonymous"]?.primOrNull?.booleanOrNull != false) {
                error("Spotify session expired — please sign in again")
            }
            val at = obj["accessToken"]?.primOrNull?.contentOrNull ?: error("No accessToken")
            val cid = obj["clientId"]?.primOrNull?.contentOrNull ?: error("No clientId")
            at to cid
        }

        // 4. Client Token
        val ctBody = buildJsonObject {
            put("client_data", buildJsonObject {
                put("client_version", clientVersion)
                put("client_id", clientId)
                put("js_sdk_data", buildJsonObject {
                    put("device_brand", "unknown")
                    put("device_model", "unknown")
                    put("os", "windows")
                    put("os_version", "NT 10.0")
                    put("device_id", deviceId)
                    put("device_type", "computer")
                })
            })
        }
        val ctReq = Request.Builder()
            .url("https://clienttoken.spotify.com/v1/clienttoken")
            .post(jsonBody(ctBody.toString()))
            .header("Accept", "application/json")
            .header("User-Agent", UA)
            .build()
        val clientToken = http.newCall(ctReq).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) error("Spotify clienttoken HTTP ${resp.code}")
            val obj = json.parseToJsonElement(raw).objOrNull ?: error("Invalid Spotify clienttoken JSON")
            obj["granted_token"]?.objOrNull?.get("token")?.primOrNull?.contentOrNull
                ?: error("No granted client token")
        }

        Session(
            spDcUsed = dc,
            accessToken = accessToken,
            clientToken = clientToken,
            clientVersion = clientVersion,
            deviceId = deviceId,
            bundleUrl = bundleUrl,
            hashes = hashes,
            createdAtMs = now
        ).also { cachedSession = it }
    }

    private fun getTotpSecret(): Pair<Int, ByteArray> {
        cachedTotpSecret?.let { return it }
        val fetched = runCatching {
            val req = Request.Builder().url(SECRETS_URL).header("User-Agent", UA).build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@runCatching null
                val raw = resp.body?.string() ?: return@runCatching null
                val obj = json.parseToJsonElement(raw).objOrNull ?: return@runCatching null
                var bestVer = -1
                var bestBytes: ByteArray? = null
                for ((k, v) in obj) {
                    val ver = k.toIntOrNull() ?: continue
                    val arr = v as? JsonArray ?: continue
                    if (ver > bestVer) {
                        val b = arr.mapNotNull { it.primOrNull?.intOrNull?.toByte() }.toByteArray()
                        if (b.isNotEmpty()) {
                            bestVer = ver
                            bestBytes = b
                        }
                    }
                }
                if (bestVer > 0 && bestBytes != null) bestVer to bestBytes else null
            }
        }.getOrNull()

        return (fetched ?: (FALLBACK_VER to FALLBACK_BYTES)).also { cachedTotpSecret = it }
    }

    private fun generateTotp(secretBytes: ByteArray, unixSec: Long): String {
        val sb = StringBuilder()
        for (i in secretBytes.indices) {
            val v = (secretBytes[i].toInt() and 0xFF) xor ((i % 33) + 9)
            sb.append(v)
        }
        val keyBytes = sb.toString().toByteArray(Charsets.US_ASCII)
        val counter = unixSec / 30L
        val msg = ByteBuffer.allocate(8).putLong(counter).array()
        val mac = Mac.getInstance("HmacSHA1")
        mac.init(SecretKeySpec(keyBytes, "HmacSHA1"))
        val digest = mac.doFinal(msg)
        val offset = digest.last().toInt() and 0x0F
        val bin = ((digest[offset].toInt() and 0x7F) shl 24) or
            ((digest[offset + 1].toInt() and 0xFF) shl 16) or
            ((digest[offset + 2].toInt() and 0xFF) shl 8) or
            (digest[offset + 3].toInt() and 0xFF)
        return "%06d".format(bin % 1_000_000)
    }

    private suspend fun scanHashes(bundleUrl: String, operation: String, previous: Map<String, String>): Map<String, String> {
        val bundleJs = http.newCall(Request.Builder().url(bundleUrl).header("User-Agent", UA).build())
            .execute().use { resp ->
                if (!resp.isSuccessful) error("Failed to fetch Spotify web-player JS")
                resp.body?.string().orEmpty()
            }

        val found = java.util.concurrent.ConcurrentHashMap<String, String>()
        scanOps(bundleJs, found)

        if (operation !in found.keys) {
            val chunks = parseStrictChunkUrls(bundleJs)
            for (batch in chunks.take(80).chunked(8)) {
                if (operation in found.keys) break
                coroutineScope {
                    batch.map { chunkUrl ->
                        async(Dispatchers.IO) {
                            runCatching {
                                http.newCall(Request.Builder().url(chunkUrl).header("User-Agent", UA).build()).execute().use { r ->
                                    if (r.isSuccessful) r.body?.string()?.let { scanOps(it, found) }
                                }
                            }
                        }
                    }.awaitAll()
                }
            }
        }

        val merged = LinkedHashMap(previous).apply { putAll(found) }
        if (found.isNotEmpty()) {
            prefs.edit()
                .putString("sp_hashes_bundle_v2", bundleUrl)
                .putString("sp_hashes_map_v2", json.encodeToString(merged))
                .apply()
        }
        return merged
    }

    private fun scanOps(js: String, out: MutableMap<String, String>) {
        val hashRegex = Regex(""""([A-Za-z0-9_]+)","(?:query|mutation)","([0-9a-f]{64})"""")
        for (m in hashRegex.findAll(js)) {
            val op = m.groupValues[1]
            val hash = m.groupValues[2]
            if (op in REQUIRED_OPS && !out.containsKey(op)) {
                out[op] = hash
            }
        }
    }

    internal suspend fun pathfinder(operation: String, variables: JsonObject): JsonObject {
        var session = ensureSession(force = false)
        suspend fun discoverHashes() = mutex.withLock {
            val latest = cachedSession
            if (latest != null && latest.bundleUrl == session.bundleUrl && latest.hashes !== session.hashes &&
                latest.hashes.containsKey(operation)) latest.hashes
            else scanHashes(session.bundleUrl, operation, latest?.takeIf { it.bundleUrl == session.bundleUrl }?.hashes ?: session.hashes).also {
                if (latest?.bundleUrl == session.bundleUrl) cachedSession = latest.copy(hashes = it)
            }
        }
        var hashes = session.hashes
        if (operation !in hashes) hashes = discoverHashes()
        for (attempt in 0..1) {
            val hash = hashes[operation] ?: error("Missing Spotify hash for $operation")
            val body = buildJsonObject {
                put("variables", variables)
                put("operationName", operation)
                put("extensions", buildJsonObject {
                    put("persistedQuery", buildJsonObject {
                        put("version", 1)
                        put("sha256Hash", hash)
                    })
                })
            }
            val req = Request.Builder()
                .url("https://api-partner.spotify.com/pathfinder/v2/query")
                .post(jsonBody(body.toString()))
                .header("Authorization", "Bearer ${session.accessToken}")
                .header("Client-Token", session.clientToken)
                .header("Spotify-App-Version", session.clientVersion)
                .header("Accept-Language", "en")
                .header("User-Agent", UA)
                .build()
            var refreshSession = false
            var refreshHashes = false
            val parsedResult = http.newCall(req).execute().use { resp ->
                if (resp.code == 401 && attempt == 0) {
                    refreshSession = true
                    return@use null
                }
                val raw = resp.body?.string().orEmpty()
                if (attempt == 0 && raw.contains("PersistedQueryNotFound", ignoreCase = true)) {
                    refreshHashes = true
                    return@use null
                }
                if (!resp.isSuccessful) error("Spotify $operation HTTP ${resp.code}")
                val parsed = json.parseToJsonElement(raw).objOrNull ?: error("Invalid Spotify $operation JSON")
                parsed
            }
            if (refreshSession) session = ensureSession(force = true)
            if (refreshHashes) hashes = discoverHashes()
            if (parsedResult != null) return parsedResult
        }
        error("Spotify $operation unauthorized")
    }

    private class WebApiError(val code: Int) : java.io.IOException("Spotify Web API HTTP $code")

    internal suspend fun webApiGet(url: String): JsonObject =
        webApiRequest(url) ?: error("Invalid Spotify Web API JSON")

    suspend fun fetchTrackLyrics(trackId: String, durationMs: Long): LyricsResponse? = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext null
        val cleanId = trackId.trim().removePrefix("sp:").removePrefix("spotify:track:")
        if (!cleanId.matches(Regex("[A-Za-z0-9]{22}"))) return@withContext null
        val url = "https://spclient.wg.spotify.com/color-lyrics/v2/track/$cleanId?format=json&vocalRemoval=false&market=from_token"
        val root = runCatching { webApiRequest(url) }.getOrNull() ?: return@withContext null
        parseColorLyrics(root, durationMs)
    }

    internal fun parseColorLyrics(root: JsonObject, durationMs: Long): LyricsResponse? {
        val lyricsObj = root["lyrics"]?.objOrNull ?: return null
        val syncType = lyricsObj["syncType"]?.primOrNull?.contentOrNull.orEmpty().uppercase()
        val rawLines = lyricsObj["lines"]?.arrOrNull.orEmpty()
        if (rawLines.isEmpty()) return null

        val parsed = ArrayList<LyricLine>(rawLines.size)
        val plainLines = ArrayList<String>(rawLines.size)
        for (entry in rawLines) {
            val obj = entry.objOrNull ?: continue
            val text = obj["words"]?.primOrNull?.contentOrNull?.trim().orEmpty()
            if (text.isEmpty() || text == "♪" || text == "♫") continue
            plainLines.add(text)
            val startMs = obj["startTimeMs"]?.primOrNull?.contentOrNull?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
            val endMs = obj["endTimeMs"]?.primOrNull?.contentOrNull?.toLongOrNull() ?: 0L
            parsed.add(LyricLine(startMs = startMs, endMs = if (endMs > startMs) endMs else 0L, text = text))
        }
        if (plainLines.isEmpty()) return null
        val plain = plainLines.joinToString("\n")
        if (syncType == "LINE_SYNCED" || parsed.any { it.startMs > 0L }) {
            val finalized = LyricsParser.finalizeLines(parsed, durationMs)
            if (finalized.isNotEmpty()) {
                return LyricsResponse(
                    lines = finalized,
                    plain = plain,
                    source = "Spotify",
                    isWordSynced = false,
                    sourceId = LyricSourceId.SPOTIFY
                )
            }
        }
        return LyricsResponse(plain = plain, source = "Spotify", isWordSynced = false, sourceId = LyricSourceId.SPOTIFY)
    }

    internal suspend fun rawSpclientGet(url: String): String? = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext null
        val session = runCatching { ensureSession(force = false) }.getOrNull() ?: return@withContext null
        val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${session.accessToken}")
            .header("Client-Token", session.clientToken)
            .header("Spotify-App-Version", session.clientVersion)
            .header("app-platform", "WebPlayer")
            .header("Origin", "https://open.spotify.com")
            .header("Referer", "https://open.spotify.com/")
            .header("Accept", "application/json")
            .header("User-Agent", UA)
            .build()
        runCatching {
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) null else resp.body?.string()
            }
        }.getOrNull()
    }

    internal suspend fun webApiRequest(url: String, method: String = "GET", body: JsonObject? = null): JsonObject? {
        val session = ensureSession(force = false)
        val req = Request.Builder()
            .url(url)
            .method(method, body?.let { jsonBody(it.toString()) })
            .header("Authorization", "Bearer ${session.accessToken}")
            .header("Client-Token", session.clientToken)
            .header("Spotify-App-Version", session.clientVersion)
            .header("User-Agent", UA)
            .apply {
                if (url.contains("/color-lyrics/") || url.contains("/transcript-read-along/")) {
                    header("Accept", "application/json")
                }
            }
            .build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) throw WebApiError(resp.code)
            val raw = resp.body?.string().orEmpty()
            return if (raw.isBlank()) null else json.parseToJsonElement(raw).objOrNull
        }
    }

    suspend fun createPlaylist(name: String): CardItem = withContext(Dispatchers.IO) {
        check(isSignedIn) { "Hãy đăng nhập Spotify" }
        val title = name.trim()
        require(title.isNotEmpty()) { "Nhập tên playlist" }
        val body = buildJsonObject {
            put("name", title)
            put("public", false)
        }
        val result = try {
            webApiRequest("https://api.spotify.com/v1/me/playlists", "POST", body)
        } catch (error: WebApiError) {
            if (error.code !in listOf(404, 405)) throw error
            val owner = webApiGet("https://api.spotify.com/v1/me")["id"]?.primOrNull?.contentOrNull
                ?.takeIf { it.isNotBlank() } ?: error("Spotify chưa trả về mã tài khoản")
            val url = "https://api.spotify.com/v1/users".toHttpUrl().newBuilder()
                .addPathSegment(owner).addPathSegment("playlists").build()
            webApiRequest(url.toString(), "POST", body)
        }
        val id = result?.get("id")?.primOrNull?.contentOrNull
            ?.takeIf { it.matches(Regex("[A-Za-z0-9]+")) } ?: error("Spotify chưa trả về mã playlist")
        CardItem(title = title, kind = "playlist", id = id)
    }

    suspend fun firstPlaylistTrackMatches(id: String, track: TrackItem): Boolean = withContext(Dispatchers.IO) {
        require(id.matches(Regex("[A-Za-z0-9]+")))
        val url = "https://api.spotify.com/v1/playlists/$id"
        val page = try {
            webApiGet("$url/items?limit=1")
        } catch (error: WebApiError) {
            if (error.code !in listOf(404, 405)) throw error
            webApiGet("$url/tracks?limit=1")
        }
        val row = page["items"]?.arrOrNull?.firstOrNull().objOrNull ?: return@withContext false
        val item = (row["item"] ?: row["track"]).objOrNull
        item?.get("id")?.primOrNull?.contentOrNull == track.spotifyTrackId
    }

    suspend fun editPlaylist(id: String, track: TrackItem? = null, from: Int = 0, to: Int = 0,
                             rows: List<TrackItem> = emptyList()) = withContext(Dispatchers.IO) {
        check(isSignedIn) { "Hãy đăng nhập Spotify" }
        val clean = id.substringAfterLast(":")
        require(clean.matches(Regex("[A-Za-z0-9]+")))
        val url = "https://api.spotify.com/v1/playlists/$clean"
        val body = if (track != null) buildJsonObject {
            require(track.isSpotify && track.spotifyTrackId.matches(Regex("[A-Za-z0-9]{22}"))) { "Bài hát chưa có mã Spotify hợp lệ" }
            put("uris", buildJsonArray { add(kotlinx.serialization.json.JsonPrimitive("spotify:track:" + track.spotifyTrackId)) })
        } else {
            require(kotlin.math.abs(from - to) == 1)
            val offset = minOf(from, to)
            require(offset >= 0 && offset + 1 < rows.size) { "Vị trí bài hát không hợp lệ" }
            val snapshot = webApiGet("$url?fields=snapshot_id")["snapshot_id"]?.primOrNull?.contentOrNull
                ?: error("Thiếu phiên bản playlist")
            val page = try {
                webApiGet("$url/items?offset=$offset&limit=2")["items"]?.arrOrNull.orEmpty()
            } catch (error: WebApiError) {
                if (error.code !in listOf(404, 405)) throw error
                webApiGet("$url/tracks?offset=$offset&limit=2")["items"]?.arrOrNull.orEmpty()
            }
            check(page.size == 2 && page.indices.all { i ->
                val row = page[i].objOrNull
                val item = (row?.get("item") ?: row?.get("track")).objOrNull
                item?.get("id")?.primOrNull?.contentOrNull == rows[offset + i].spotifyTrackId
            }) { "Danh sách đã thay đổi. Hãy mở lại playlist." }
            buildJsonObject {
                put("range_start", offset + 1)
                put("insert_before", offset)
                put("range_length", 1)
                put("snapshot_id", snapshot)
            }
        }
        val method = if (track == null) "PUT" else "POST"
        try {
            webApiRequest("$url/items", method, body)
        } catch (error: WebApiError) {
            if (error.code !in listOf(404, 405)) throw error
            webApiRequest("$url/tracks", method, body)
        }
    }

    // ---- Public High-Level Operations ----

    suspend fun home(): SpotifyHomeResponse = withContext(Dispatchers.IO) {
        val session = ensureSession()
        val tz = runCatching { TimeZone.getDefault().id }.getOrElse { "UTC" }
        val recent = async {
            if (!isSignedIn) return@async emptyList<TrackItem>()
            runCatching {
                val response = webApiGet("https://api.spotify.com/v1/me/player/recently-played?limit=36")
                response["items"]?.arrOrNull.orEmpty().mapNotNull {
                    parseRestTrack(it.objOrNull?.get("track")?.objOrNull)
                }.distinctBy { it.id }
            }.getOrDefault(emptyList())
        }
        val homeJson = runCatching {
            pathfinder(
                "home",
                buildJsonObject {
                    put("timeZone", tz)
                    put("sp_t", session.deviceId)
                    put("facet", "")
                    put("sectionItemsLimit", 12)
                    put("homeEndUserIntegration", "INTEGRATION_WEB_PLAYER")
                    put("includeHomeChapterVideoCards", false)
                    put("includeEpisodeContentRatingsV2", false)
                }
            )
        }.getOrNull()

        var greeting = ""
        val shelves = mutableListOf<ShelfItem>()
        val recTracks = mutableListOf<TrackItem>()

        if (homeJson != null) {
            val homeData = homeJson["data"]?.objOrNull?.get("home")?.objOrNull
            greeting = homeData?.get("greeting")?.objOrNull?.get("transformedLabel")?.primOrNull?.contentOrNull
                ?: homeData?.get("greeting")?.objOrNull?.get("translatedBaseText")?.primOrNull?.contentOrNull
                ?: ""

            val sections = homeData?.get("sectionContainer")?.objOrNull
                ?.get("sections")?.objOrNull
                ?.get("items")?.arrOrNull.orEmpty()
            for (sec in sections) {
                val secObj = sec as? JsonObject ?: continue
                val title = secObj["data"]?.objOrNull?.get("title")?.objOrNull?.get("transformedLabel")?.primOrNull?.contentOrNull
                    ?: secObj["data"]?.objOrNull?.get("title")?.objOrNull?.get("translatedBaseText")?.primOrNull?.contentOrNull
                    ?: ""
                val items = secObj["sectionItems"]?.objOrNull?.get("items")?.arrOrNull.orEmpty()
                val cards = mutableListOf<CardItem>()
                for (it in items) {
                    val content = (it as? JsonObject)?.get("content")?.objOrNull ?: continue
                    val data = content["data"]?.objOrNull ?: continue
                    val typeName = data["__typename"]?.primOrNull?.contentOrNull.orEmpty()
                    when {
                        typeName.contains("Track", true) -> {
                            parsePfTrack(data, content["uri"]?.primOrNull?.contentOrNull)?.let { tr ->
                                recTracks.add(tr)
                                cards.add(CardItem(tr.title, tr.artist, tr.thumb, "song", tr.id, track = tr))
                            }
                        }
                        typeName.contains("Playlist", true) -> {
                            val uri = content["uri"]?.primOrNull?.contentOrNull ?: data["uri"]?.primOrNull?.contentOrNull.orEmpty()
                            val pid = uri.substringAfterLast(":")
                            val name = data["name"]?.primOrNull?.contentOrNull.orEmpty()
                            val owner = data["ownerV2"]?.objOrNull?.get("data")?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: "Playlist"
                            val thumb = pickPfImages(data["images"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull?.get("sources")?.arrOrNull)
                            if (pid.isNotBlank() && name.isNotBlank()) {
                                cards.add(CardItem(name, owner, thumb, "playlist", pid))
                            }
                        }
                        typeName.contains("Album", true) -> {
                            val uri = content["uri"]?.primOrNull?.contentOrNull ?: data["uri"]?.primOrNull?.contentOrNull.orEmpty()
                            val aid = uri.substringAfterLast(":")
                            val name = data["name"]?.primOrNull?.contentOrNull.orEmpty()
                            val artist = data["artists"]?.objOrNull?.get("items")?.arrOrNull
                                ?.mapNotNull { it.objOrNull?.get("profile")?.objOrNull?.get("name")?.primOrNull?.contentOrNull }
                                ?.joinToString(", ").orEmpty()
                            val thumb = pickPfImages(data["coverArt"]?.objOrNull?.get("sources")?.arrOrNull)
                            if (aid.isNotBlank() && name.isNotBlank()) {
                                cards.add(CardItem(name, artist.ifBlank { "Album" }, thumb, "album", aid))
                            }
                        }
                        typeName.contains("Artist", true) -> {
                            val uri = content["uri"]?.primOrNull?.contentOrNull ?: data["uri"]?.primOrNull?.contentOrNull.orEmpty()
                            val arid = uri.substringAfterLast(":")
                            val name = data["profile"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull.orEmpty()
                            val thumb = pickPfImages(data["visuals"]?.objOrNull?.get("avatarImage")?.objOrNull?.get("sources")?.arrOrNull)
                            if (arid.isNotBlank() && name.isNotBlank()) {
                                cards.add(CardItem(name, "Artist", thumb, "artist", arid, round = true))
                            }
                        }
                    }
                }
                if (cards.isNotEmpty()) {
                    shelves.add(ShelfItem(title = title.ifBlank { "Jump back in" }, cards = cards))
                }
            }
        }

        // Anonymous fallback: populate vibrant Spotify Discover playlists + trending tracks right away
        if (shelves.isEmpty() && recTracks.isEmpty()) {
            val (top, chill, vpop) = coroutineScope {
                listOf("Today's Top Hits", "Chill Pop Hits", "V-Pop Trending").map { query ->
                    async { runCatching { search(query) }.getOrNull() }
                }.awaitAll()
            }
            top?.tracks?.let { recTracks.addAll(it.take(10)) }
            listOfNotNull(
                top?.playlists?.takeIf { it.isNotEmpty() }?.let { ShelfItem("Top Hits Playlists", cards = it.take(8)) },
                top?.albums?.takeIf { it.isNotEmpty() }?.let { ShelfItem("Popular Albums", cards = it.take(8)) },
                chill?.playlists?.takeIf { it.isNotEmpty() }?.let { ShelfItem("Chill & Late Night", cards = it.take(8)) },
                vpop?.playlists?.takeIf { it.isNotEmpty() }?.let { ShelfItem("Trending Picks", cards = it.take(8)) }
            ).forEach(shelves::add)
        }

        val hour = java.util.Calendar.getInstance().get(java.util.Calendar.HOUR_OF_DAY)
        val fallbackGreeting = when (hour) {
            in 5..11 -> "Good morning"
            in 12..17 -> "Good afternoon"
            else -> "Good evening"
        }

        SpotifyHomeResponse(
            greeting = greeting.ifBlank { fallbackGreeting },
            recentlyPlayed = recent.await(),
            recommendedTracks = recTracks.distinctBy { it.id }.take(12),
            shelves = shelves
        )
    }

    suspend fun suggestions(query: String): SuggestResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SuggestResponse()
        val (sr, topHits) = searchResults(q)

        val terms = LinkedHashSet<String>()
        val addTerm = { raw: String ->
            val clean = raw.trim()
            if (clean.length in 1..64 && !clean.equals(q, ignoreCase = true)) {
                terms.add(clean)
            }
        }
        topHits.forEach { addTerm(it.title) }
        sr.artists.take(3).forEach { addTerm(it.title) }
        sr.tracks.take(4).forEach {
            addTerm(it.title)
            if (it.artist.isNotBlank()) addTerm("${it.title} ${it.artist.substringBefore(",")}")
        }
        sr.albums.take(2).forEach { addTerm(it.title) }

        val combinedHits = (topHits + sr.artists.take(2) + sr.albums.take(2) +
            sr.tracks.take(3).map { t ->
                CardItem(t.title, t.artist, t.thumb, "song", t.id, track = t)
            })
            .distinctBy { "${it.kind}:${it.id}" }
            .take(6)

        SuggestResponse(
            suggestions = terms.take(6).map { SuggestTerm(text = it) },
            hits = combinedHits
        )
    }

    private suspend fun radio(seed: TrackItem): List<TrackItem> = withContext(Dispatchers.IO) {
        val id = seed.spotifyTrackId
        if (!id.matches(Regex("[A-Za-z0-9]{22}"))) return@withContext emptyList()
        val root = webApiGet("https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/spotify:track:$id?response-format=json")
        val playlist = (root["mediaItems"].arrOrNull.orEmpty().mapNotNull {
            it.objOrNull?.get("uri").primOrNull?.contentOrNull
        } + listOfNotNull(root["uri"].primOrNull?.contentOrNull)).firstOrNull { it.startsWith("spotify:playlist:") }
            ?: return@withContext emptyList()
        collection(playlist, "playlist", seed.title, seed.thumb).tracks.take(25)
    }

    suspend fun similarMix(seed: TrackItem): List<TrackItem> = coroutineScope {
        suspend fun <T> fetch(block: suspend () -> T): T? = try {
            block()
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        val station = async { fetch { radio(seed) }.orEmpty() }
        val discovery = async { fetch { search(seed.artist.ifBlank { seed.title } + " radio") } }
        val artistPage = async {
            val card = fetch { search(seed.artist.ifBlank { seed.title }) }?.artists?.firstOrNull()
                ?: return@async null
            val url = "spotify:artist:" + card.id.substringAfterLast(":")
            fetch {
                pathfinder("queryArtistOverview", buildJsonObject {
                    put("uri", url)
                    put("locale", "")
                    put("includePrerelease", true)
                })
            }?.get("data").objOrNull?.get("artistUnion").objOrNull
        }
        val fallback = discovery.await()
        val playlist = async {
            val card = fallback?.playlists?.firstOrNull() ?: return@async emptyList()
            fetch { collection(card.id, "playlist", card.title, card.thumb).tracks.take(25) }.orEmpty()
        }
        val page = artistPage.await()
        val artistTracks = page?.get("discography").objOrNull?.get("topTracks").objOrNull?.get("items").arrOrNull
            .orEmpty().mapNotNull { item ->
                val track = item.objOrNull?.get("track").objOrNull
                parsePfTrack(track, track?.get("uri").primOrNull?.contentOrNull)
            }
        val related = page?.get("relatedContent").objOrNull?.get("relatedArtists").objOrNull?.get("items").arrOrNull
            .orEmpty().mapNotNull { raw -> raw.objOrNull?.let { row ->
                row["id"].primOrNull?.contentOrNull ?: row["uri"].primOrNull?.contentOrNull?.substringAfterLast(":")
            } }.take(3).map { id ->
                async { fetch { collection(id, "artist", "Spotify", null).tracks.take(5) }.orEmpty() }
            }.awaitAll().flatten()
        val pools = listOf(station.await(), related, playlist.await(), artistTracks, fallback?.tracks.orEmpty())
        interleaveRadioPools(seed, pools, limit = 30)
    }

    suspend fun search(query: String): SearchResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SearchResponse()
        val page = searchResults(q).first
        if (page.top.isNotEmpty()) return@withContext page
        val top = page.artists.firstOrNull()?.takeIf { it.title.equals(q, true) }
            ?: page.tracks.firstOrNull()?.let { CardItem(it.title, it.artist, it.thumb, "song", it.id, track = it) }
        page.copy(top = listOfNotNull(top))
    }

    private suspend fun searchResults(q: String): SearchPage {
        val key = accountVersion.get() to q
        val slot = synchronized(searchCache) { searchCache.getOrPut(key) { SearchSlot() } }
        return slot.mutex.withLock {
            slot.page?.let {
                if (android.os.SystemClock.elapsedRealtime() - slot.savedAt < 300_000) return@withLock it
            }
            val result = searchDesktopRaw(q, limit = 15, topResults = 5)
            val (page, hits) = result
            if (page.tracks.isNotEmpty() || page.albums.isNotEmpty() || page.artists.isNotEmpty() ||
                page.playlists.isNotEmpty() || page.shows.isNotEmpty() || page.episodes.isNotEmpty() || hits.isNotEmpty()) {
                slot.page = result
                slot.savedAt = android.os.SystemClock.elapsedRealtime()
            }
            result
        }
    }

    private suspend fun searchDesktopRaw(q: String, limit: Int, topResults: Int): Pair<SearchResponse, List<CardItem>> {
        val pf = runCatching {
            pathfinder(
                "searchDesktop",
                buildJsonObject {
                    put("searchTerm", q)
                    put("offset", 0)
                    put("limit", limit)
                    put("numberOfTopResults", topResults)
                    put("includeAudiobooks", false)
                    put("includeArtistHasConcertsField", false)
                    put("includePreReleases", true)
                    put("includeLocalConcertsField", false)
                    put("includeAuthors", false)
                }
            )
        }.getOrNull()

        if (pf != null) {
            val s = pf["data"]?.objOrNull?.get("searchV2")?.objOrNull
            if (s != null) {
                val page = parseSearchPage(q, s)
                val hasAny = page.tracks.isNotEmpty() || page.artists.isNotEmpty() || page.albums.isNotEmpty() ||
                    page.playlists.isNotEmpty() || page.shows.isNotEmpty() || page.episodes.isNotEmpty() || page.top.isNotEmpty()
                if (hasAny) return page to page.top
            }
        }

        // REST API fallback
        val encQ = URLEncoder.encode(q, StandardCharsets.UTF_8.toString())
        val v = webApiGet("https://api.spotify.com/v1/search?q=$encQ&type=track,artist,album,playlist,show,episode&limit=${limit.coerceAtMost(10)}&market=VN&best_match=true")
        val tracks = v["tracks"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull {
            parseRestTrack(it as? JsonObject)
        }
        val artists = v["artists"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val thumb = pickPfImages(o["images"]?.arrOrNull)
            CardItem(name, "Artist", thumb, "artist", id, round = true)
        }
        val albums = v["albums"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val art = o["artists"]?.arrOrNull?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }?.joinToString(", ").orEmpty()
            val thumb = pickPfImages(o["images"]?.arrOrNull)
            CardItem(name, art.ifBlank { "Album" }, thumb, "album", id)
        }
        val playlists = v["playlists"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
            val owner = o["owner"]?.objOrNull?.get("display_name")?.primOrNull?.contentOrNull ?: "Spotify"
            val thumb = pickPfImages(o["images"]?.arrOrNull)
            CardItem(name, owner, thumb, "playlist", id)
        }
        val extra = parseSearchPage(q, v, rest = true)
        val top = searchItems(v["best_match"]).mapNotNull { row ->
            val id = row["id"]?.primOrNull?.contentOrNull
            when (row["type"]?.primOrNull?.contentOrNull) {
                "track" -> parseRestTrack(row)?.let { CardItem(it.title, it.artist, it.thumb, "song", it.id, track = it) }
                "show", "episode" -> podcastCard(row)
                else -> (artists + albums + playlists).find { it.id == id }
            }
        }
        return extra.copy(tracks = tracks, albums = albums, artists = artists, playlists = playlists, top = top) to top
    }

    private fun searchItems(group: JsonElement?): List<JsonObject> {
        val obj = group?.objOrNull ?: return emptyList()
        val rows = obj["itemsV2"]?.arrOrNull?.takeIf { it.isNotEmpty() } ?: obj["items"]?.arrOrNull
        return rows.orEmpty().mapNotNull { row ->
            val item = row.objOrNull ?: return@mapNotNull null
            (item["itemV2"] ?: item["item"] ?: item["entity"])?.objOrNull ?: item
        }
    }

    private fun podcastCard(item: JsonObject, expected: String? = null): CardItem? {
        val data = item["data"]?.objOrNull ?: item
        val uri = (item["_uri"] ?: item["uri"] ?: data["uri"])?.primOrNull?.contentOrNull
        val type = uri?.split(":")?.getOrNull(1) ?: (data["type"] ?: data["__typename"])?.primOrNull?.contentOrNull
        val kind = when (type?.lowercase()) {
            "podcast", "show" -> "show"
            "episode", "podcast_episode" -> "episode"
            null -> expected ?: return null
            else -> return null
        }
        val id = uri?.substringAfterLast(":") ?: data["id"]?.primOrNull?.contentOrNull ?: return null
        if (!id.matches(Regex("[a-zA-Z0-9]+"))) return null
        val name = data["name"]?.primOrNull?.contentOrNull ?: return null
        val art = pickPfImages(data["coverArt"]?.objOrNull?.get("sources")?.arrOrNull ?: data["images"]?.arrOrNull)
        val series = (data["showOrAudiobook"] ?: data["show"] ?: data["podcastV2"])?.objOrNull
        val sub = (series?.get("data")?.objOrNull ?: series)?.get("name")?.primOrNull?.contentOrNull
            ?: data["publisher"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull
            ?: data["publisher"]?.primOrNull?.contentOrNull
        return CardItem(name, sub ?: if (kind == "show") "Podcast" else "Tập podcast", art, kind, id)
    }

    internal fun parseSearchPage(q: String, s: JsonObject, rest: Boolean = false): SearchResponse {
        fun data(item: JsonObject): JsonObject {
            val raw = item["data"]?.objOrNull ?: item
            val row = raw["track"]?.objOrNull ?: raw["artist"]?.objOrNull ?: raw
            val uri = item["uri"] ?: item["_uri"] ?: return row
            return if (row["uri"] != null) row else JsonObject(row + ("uri" to uri))
        }
        val shows = searchItems(s["podcasts"] ?: s["shows"]).mapNotNull { podcastCard(it, "show") }
        val episodes = searchItems(s["episodesV2"] ?: s["episodes"]).mapNotNull { podcastCard(it, "episode") }
        if (rest) return SearchResponse(query = q, shows = shows, episodes = episodes)
        val top = searchItems(s["topResultsV2"]).mapNotNull { item ->
            val row = data(item)
            val type = row["uri"]?.primOrNull?.contentOrNull?.split(":")?.getOrNull(1)
            when (type) {
                "track" -> parsePfTrack(row, null)?.let { CardItem(it.title, it.artist, it.thumb, "song", it.id, track = it) }
                "album" -> parsePfAlbumCard(row)
                "artist" -> parsePfArtistCard(row)
                "playlist" -> parsePfPlaylistCard(row)
                else -> podcastCard(item)
            }
        }
        return SearchResponse(query = q, top = top, shows = shows, episodes = episodes,
            tracks = searchItems(s["tracksV2"]).mapNotNull { parsePfTrack(data(it), null) },
            artists = searchItems(s["artists"]).mapNotNull { parsePfArtistCard(data(it)) },
            albums = searchItems(s["albumsV2"]).mapNotNull { parsePfAlbumCard(data(it)) },
            playlists = searchItems(s["playlists"]).mapNotNull { parsePfPlaylistCard(data(it)) })
    }

    suspend fun library(): SpotifyLibraryResponse = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext SpotifyLibraryResponse()

        var likedTotal = 0
        val likedTracks = mutableListOf<TrackItem>()
        val likedPf = runCatching {
            pathfinder(
                "fetchLibraryTracks",
                buildJsonObject {
                    put("offset", 0)
                    put("limit", 50)
                }
            )
        }.getOrNull()
        val tracksNode = likedPf?.get("data")?.objOrNull?.get("me")?.objOrNull?.get("library")?.objOrNull?.get("tracks")?.objOrNull
        if (tracksNode != null) {
            likedTotal = tracksNode["totalCount"]?.primOrNull?.intOrNull ?: 0
            for (item in tracksNode["items"]?.arrOrNull.orEmpty()) {
                val tWrap = (item as? JsonObject)?.get("track")?.objOrNull ?: continue
                val uri = tWrap["_uri"]?.primOrNull?.contentOrNull ?: tWrap["uri"]?.primOrNull?.contentOrNull
                parsePfTrack(tWrap["data"]?.objOrNull, uri)?.let(likedTracks::add)
            }
        }
        if (likedTracks.isEmpty()) {
            runCatching { webApiGet("https://api.spotify.com/v1/me/tracks?limit=50") }.getOrNull()?.let { page ->
                likedTotal = page["total"]?.primOrNull?.intOrNull ?: 0
                for (it in page["items"]?.arrOrNull.orEmpty()) {
                    parseRestTrack((it as? JsonObject)?.get("track")?.objOrNull)?.let(likedTracks::add)
                }
            }
        }

        val playlists = mutableListOf<CardItem>()
        val libV3 = runCatching {
            pathfinder(
                "libraryV3",
                buildJsonObject {
                    put("filters", buildJsonArray { add(kotlinx.serialization.json.JsonPrimitive("Playlists")) })
                    put("order", null as String?)
                    put("textFilter", "")
                    put("features", buildJsonArray {
                        add(kotlinx.serialization.json.JsonPrimitive("LIKED_SONGS"))
                        add(kotlinx.serialization.json.JsonPrimitive("YOUR_EPISODES"))
                    })
                    put("limit", 50)
                    put("offset", 0)
                    put("flatten", false)
                    put("expandedFolders", buildJsonArray {})
                    put("folderUri", null as String?)
                    put("includeFoldersWhenFlattening", true)
                }
            )
        }.getOrNull()

        val libItems = libV3?.get("data")?.objOrNull?.get("me")?.objOrNull?.get("libraryV3")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
        for (it in libItems) {
            val itemObj = (it as? JsonObject)?.get("item")?.objOrNull ?: continue
            val data = itemObj["data"]?.objOrNull ?: continue
            val uri = itemObj["_uri"]?.primOrNull?.contentOrNull ?: itemObj["uri"]?.primOrNull?.contentOrNull.orEmpty()
            if (!uri.contains(":playlist:")) continue
            val pid = uri.substringAfterLast(":")
            val name = data["name"]?.primOrNull?.contentOrNull.orEmpty()
            val owner = data["ownerV2"]?.objOrNull?.get("data")?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: "Spotify"
            val thumb = pickPfImages(data["images"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull?.get("sources")?.arrOrNull)
            if (pid.isNotBlank() && name.isNotBlank()) {
                playlists.add(CardItem(name, owner, thumb, "playlist", pid))
            }
        }

        if (playlists.isEmpty()) {
            runCatching { webApiGet("https://api.spotify.com/v1/me/playlists?limit=50") }.getOrNull()?.let { page ->
                for (it in page["items"]?.arrOrNull.orEmpty()) {
                    val o = it as? JsonObject ?: continue
                    val id = o["id"]?.primOrNull?.contentOrNull ?: continue
                    val name = o["name"]?.primOrNull?.contentOrNull ?: continue
                    val owner = o["owner"]?.objOrNull?.get("display_name")?.primOrNull?.contentOrNull ?: "Spotify"
                    val thumb = pickPfImages(o["images"]?.arrOrNull)
                    playlists.add(CardItem(name, owner, thumb, "playlist", id))
                }
            }
        }

        SpotifyLibraryResponse(
            likedTotal = likedTotal.coerceAtLeast(likedTracks.size),
            likedTracks = likedTracks,
            playlists = playlists.distinctBy { it.id }
        )
    }

    suspend fun collection(
        id: String,
        kind: String,
        fallbackTitle: String,
        fallbackThumb: String?
    ): CollectionDetail = withContext(Dispatchers.IO) {
        val cleanId = id.substringAfterLast(":")
        when (kind.lowercase()) {
            "album" -> {
                val pf = runCatching {
                    pathfinder(
                        "getAlbum",
                        buildJsonObject {
                            put("uri", "spotify:album:$cleanId")
                            put("locale", "")
                            put("offset", 0)
                            put("limit", 100)
                        }
                    )
                }.getOrNull()
                val album = pf?.get("data")?.objOrNull?.get("albumUnion")?.objOrNull
                if (album != null) {
                    val title = album["name"]?.primOrNull?.contentOrNull ?: fallbackTitle
                    val thumb = pickPfImages(album["coverArt"]?.objOrNull?.get("sources")?.arrOrNull) ?: fallbackThumb
                    val albumArtist = album["artists"]?.objOrNull?.get("items")?.arrOrNull
                        ?.mapNotNull { it.objOrNull?.get("profile")?.objOrNull?.get("name")?.primOrNull?.contentOrNull }
                        ?.joinToString(", ").orEmpty()
                    val tracks = album["tracksV2"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { row ->
                        val tObj = (row as? JsonObject)?.get("track")?.objOrNull ?: return@mapNotNull null
                        parsePfTrack(tObj, tObj["uri"]?.primOrNull?.contentOrNull)?.copy(
                            album = title,
                            thumb = thumb ?: fallbackThumb
                        )
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "album", title, albumArtist.ifBlank { "Album" }, thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val v = webApiGet("https://api.spotify.com/v1/albums/$cleanId")
                val title = v["name"]?.primOrNull?.contentOrNull ?: fallbackTitle
                val thumb = pickPfImages(v["images"]?.arrOrNull) ?: fallbackThumb
                val artistLine = v["artists"]?.arrOrNull?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }?.joinToString(", ").orEmpty()
                val tracks = v["tracks"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { it ->
                    val o = it as? JsonObject ?: return@mapNotNull null
                    val tid = o["id"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
                    val tname = o["name"]?.primOrNull?.contentOrNull ?: return@mapNotNull null
                    val tArt = o["artists"]?.arrOrNull?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }?.joinToString(", ").orEmpty()
                    val dur = o["duration_ms"]?.primOrNull?.longOrNull?.let { ((it + 500) / 1000).toInt() }
                    TrackItem(id = "sp:$tid", title = tname, artist = tArt.ifBlank { artistLine }, album = title, thumb = thumb, durationSec = dur, spotify = true)
                }
                CollectionDetail(cleanId, "album", title, artistLine.ifBlank { "Album" }, thumb, tracks, PlatformMode.SPOTIFY)
            }

            "artist" -> {
                val pf = runCatching {
                    pathfinder(
                        "queryArtistOverview",
                        buildJsonObject {
                            put("uri", "spotify:artist:$cleanId")
                            put("locale", "")
                            put("includePrerelease", true)
                        }
                    )
                }.getOrNull()
                val artist = pf?.get("data")?.objOrNull?.get("artistUnion")?.objOrNull
                if (artist != null) {
                    val name = artist["profile"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: fallbackTitle
                    val thumb = pickPfImages(artist["visuals"]?.objOrNull?.get("avatarImage")?.objOrNull?.get("sources")?.arrOrNull) ?: fallbackThumb
                    val tracks = artist["discography"]?.objOrNull?.get("topTracks")?.objOrNull?.get("items")?.arrOrNull.orEmpty().mapNotNull { row ->
                        val tObj = (row as? JsonObject)?.get("track")?.objOrNull ?: return@mapNotNull null
                        parsePfTrack(tObj, tObj["uri"]?.primOrNull?.contentOrNull)
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "artist", name, "Top Tracks", thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val top = webApiGet("https://api.spotify.com/v1/artists/$cleanId/top-tracks?market=US")
                val tracks = top["tracks"]?.arrOrNull.orEmpty().mapNotNull { parseRestTrack(it as? JsonObject) }
                CollectionDetail(cleanId, "artist", fallbackTitle, "Top Tracks", fallbackThumb, tracks, PlatformMode.SPOTIFY)
            }

            else -> {
                val pageSize = 100
                suspend fun playlistPage(offset: Int): JsonObject? = pathfinder(
                    "fetchPlaylist",
                    buildJsonObject {
                        put("uri", "spotify:playlist:$cleanId")
                        put("offset", offset)
                        put("limit", pageSize)
                        put("enableWatchFeedEntrypoint", false)
                    }
                )["data"]?.objOrNull?.get("playlistV2")?.objOrNull

                val p = runCatching { playlistPage(0) }.getOrNull()
                if (p != null) {
                    val title = p["name"]?.primOrNull?.contentOrNull ?: fallbackTitle
                    val owner = p["ownerV2"]?.objOrNull?.get("data")?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: "Spotify"
                    val thumb = pickPfImages(p["images"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull?.get("sources")?.arrOrNull) ?: fallbackThumb
                    val content = p["content"]?.objOrNull
                    var total = content?.get("totalCount")?.primOrNull?.intOrNull
                    var page = content?.get("items")?.arrOrNull.orEmpty()
                    val rows = page.toMutableList()
                    while (page.isNotEmpty() && (total?.let { rows.size < it } ?: (page.size == pageSize))) {
                        val next = playlistPage(rows.size)?.get("content")?.objOrNull
                            ?: error("Spotify trả về danh sách phát chưa đầy đủ")
                        total = next["totalCount"]?.primOrNull?.intOrNull ?: total
                        val nextRows = next["items"]?.arrOrNull.orEmpty()
                        check(nextRows != page && (nextRows.isNotEmpty() || total?.let { rows.size >= it } != false)) {
                            "Spotify trả về danh sách phát chưa đầy đủ"
                        }
                        rows.addAll(nextRows)
                        page = nextRows
                    }
                    val tracks = rows.mapNotNull { row ->
                        val rowObj = row as? JsonObject ?: return@mapNotNull null
                        val wrap = rowObj["itemV2"]?.objOrNull ?: rowObj["item"]?.objOrNull ?: rowObj
                        val uri = wrap["_uri"]?.primOrNull?.contentOrNull ?: wrap["uri"]?.primOrNull?.contentOrNull ?: wrap["data"]?.objOrNull?.get("uri")?.primOrNull?.contentOrNull
                        val data = wrap["data"]?.objOrNull ?: wrap
                        parsePfTrack(data, uri)
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "playlist", title, owner, thumb ?: tracks.firstOrNull()?.thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val v = webApiGet("https://api.spotify.com/v1/playlists/$cleanId")
                val title = v["name"]?.primOrNull?.contentOrNull ?: fallbackTitle
                val owner = v["owner"]?.objOrNull?.get("display_name")?.primOrNull?.contentOrNull ?: "Spotify"
                val thumb = pickPfImages(v["images"]?.arrOrNull) ?: fallbackThumb
                var page = v["items"]?.objOrNull ?: v["tracks"]?.objOrNull
                val tracks = mutableListOf<TrackItem>()
                val seen = mutableSetOf<String>()
                while (page != null) {
                    tracks += page["items"]?.arrOrNull.orEmpty().mapNotNull { row ->
                        val item = row.objOrNull
                        parseRestTrack(item?.get("item")?.objOrNull ?: item?.get("track")?.objOrNull)
                    }
                    val next = page["next"]?.primOrNull?.contentOrNull ?: break
                    check(next.startsWith("https://api.spotify.com/v1/") && seen.add(next)) {
                        "Đường dẫn trang tiếp theo của Spotify không hợp lệ"
                    }
                    page = webApiGet(next)
                }
                CollectionDetail(cleanId, "playlist", title, owner, thumb ?: tracks.firstOrNull()?.thumb, tracks, PlatformMode.SPOTIFY)
            }
        }
    }

    suspend fun setLiked(spotifyTrackId: String, like: Boolean): Boolean = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext false
        val cleanId = spotifyTrackId.removePrefix("sp:").trim()
        if (cleanId.isBlank()) return@withContext false
        val op = if (like) "addToLibrary" else "removeFromLibrary"
        val pfOk = runCatching {
            pathfinder(
                op,
                buildJsonObject {
                    put("libraryItemUris", buildJsonArray {
                        add(kotlinx.serialization.json.JsonPrimitive("spotify:track:$cleanId"))
                    })
                }
            )
            true
        }.getOrDefault(false)
        if (pfOk) return@withContext true

        runCatching {
            val session = ensureSession(force = false)
            val url = "https://api.spotify.com/v1/me/tracks?ids=$cleanId"
            val builder = Request.Builder()
                .url(url)
                .header("Authorization", "Bearer ${session.accessToken}")
                .header("Client-Token", session.clientToken)
                .header("Spotify-App-Version", session.clientVersion)
                .header("User-Agent", UA)
            if (like) {
                builder.put(jsonBody("{\"ids\":[\"$cleanId\"]}"))
            } else {
                builder.delete()
            }
            http.newCall(builder.build()).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    // ---- Parsers ----

    private fun parsePfTrack(data: JsonObject?, uriHint: String?): TrackItem? {
        if (data == null) return null
        val uri = uriHint ?: data["uri"]?.primOrNull?.contentOrNull ?: return null
        if (!uri.contains(":track:")) return null
        val id = uri.substringAfterLast(":")
        val title = data["name"]?.primOrNull?.contentOrNull?.trim().orEmpty()
        if (id.isBlank() || title.isBlank()) return null

        val artists = data["artists"]?.objOrNull?.get("items")?.arrOrNull
            ?.mapNotNull { it.objOrNull?.get("profile")?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: it.objOrNull?.get("name")?.primOrNull?.contentOrNull }
            ?.joinToString(", ")
            .orEmpty()
        val albumObj = data["albumOfTrack"]?.objOrNull
        val albumName = albumObj?.get("name")?.primOrNull?.contentOrNull
        val thumb = pickPfImages(albumObj?.get("coverArt")?.objOrNull?.get("sources")?.arrOrNull)
        val durMs = data["trackDuration"]?.objOrNull?.get("totalMilliseconds")?.primOrNull?.longOrNull
            ?: data["duration"]?.objOrNull?.get("totalMilliseconds")?.primOrNull?.longOrNull
            ?: data["duration_ms"]?.primOrNull?.longOrNull
        val durSec = durMs?.let { ((it + 500) / 1000).toInt() }
        val explicit = data["contentRating"]?.objOrNull?.get("label")?.primOrNull?.contentOrNull == "EXPLICIT"

        return TrackItem(
            id = "sp:$id",
            title = title,
            artist = artists,
            album = albumName,
            thumb = thumb,
            durationSec = durSec,
            explicit = explicit,
            spotify = true
        )
    }

    private fun parsePfArtistCard(data: JsonObject?): CardItem? {
        if (data == null) return null
        val uri = data["uri"]?.primOrNull?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = (data["profile"]?.objOrNull?.get("name") ?: data["name"])?.primOrNull?.contentOrNull ?: return null
        val thumb = pickPfImages(data["visuals"]?.objOrNull?.get("avatarImage")?.objOrNull?.get("sources")?.arrOrNull)
        return CardItem(name, "Artist", thumb, "artist", id, round = true)
    }

    private fun parsePfAlbumCard(data: JsonObject?): CardItem? {
        if (data == null) return null
        val uri = data["uri"]?.primOrNull?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = data["name"]?.primOrNull?.contentOrNull ?: return null
        val artist = data["artists"]?.objOrNull?.get("items")?.arrOrNull
            ?.mapNotNull { it.objOrNull?.get("profile")?.objOrNull?.get("name")?.primOrNull?.contentOrNull }
            ?.joinToString(", ").orEmpty()
        val thumb = pickPfImages(data["coverArt"]?.objOrNull?.get("sources")?.arrOrNull)
        return CardItem(name, artist.ifBlank { "Album" }, thumb, "album", id)
    }

    private fun parsePfPlaylistCard(data: JsonObject?): CardItem? {
        if (data == null) return null
        val uri = data["uri"]?.primOrNull?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = data["name"]?.primOrNull?.contentOrNull ?: return null
        val owner = data["ownerV2"]?.objOrNull?.get("data")?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: "Spotify"
        val thumb = pickPfImages(data["images"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull?.get("sources")?.arrOrNull)
        return CardItem(name, owner, thumb, "playlist", id)
    }

    private fun parseRestTrack(o: JsonObject?): TrackItem? {
        if (o == null) return null
        val id = o["id"]?.primOrNull?.contentOrNull ?: return null
        val title = o["name"]?.primOrNull?.contentOrNull ?: return null
        val artist = o["artists"]?.arrOrNull?.mapNotNull { it.objOrNull?.get("name")?.primOrNull?.contentOrNull }?.joinToString(", ").orEmpty()
        val albumObj = o["album"]?.objOrNull
        val albumName = albumObj?.get("name")?.primOrNull?.contentOrNull
        val thumb = pickPfImages(albumObj?.get("images")?.arrOrNull)
        val durSec = o["duration_ms"]?.primOrNull?.longOrNull?.let { ((it + 500) / 1000).toInt() }
        val isrc = o["external_ids"]?.objOrNull?.get("isrc")?.primOrNull?.contentOrNull
        return TrackItem(
            id = "sp:$id",
            title = title,
            artist = artist,
            album = albumName,
            thumb = thumb,
            durationSec = durSec,
            isrc = isrc,
            explicit = o["explicit"]?.primOrNull?.booleanOrNull == true,
            spotify = true
        )
    }

    private fun pickPfImages(sources: JsonArray?): String? {
        val list = sources?.mapNotNull { it as? JsonObject }.orEmpty()
        if (list.isEmpty()) return null
        return list.maxByOrNull { it["width"]?.primOrNull?.intOrNull ?: 0 }?.get("url")?.primOrNull?.contentOrNull
            ?: list.lastOrNull()?.get("url")?.primOrNull?.contentOrNull
    }

    private fun between(text: String, start: String, end: String): String? {
        val i = text.indexOf(start)
        if (i < 0) return null
        val from = i + start.length
        val j = text.indexOf(end, from)
        if (j < 0) return null
        return text.substring(from, j)
    }

    // ---- Browse / Genres (Spotify iOS 4-section parity) ----

    suspend fun fetchBrowseAll(): List<SpotifyBrowseSection> = coroutineScope {
        val allTask = async(Dispatchers.IO) {
            runCatching {
                pathfinder(
                    "browseAll",
                    buildJsonObject {
                        put("pagePagination", buildJsonObject { put("offset", 0); put("limit", 10) })
                        put("sectionPagination", buildJsonObject { put("offset", 0); put("limit", 99) })
                        put("browseEndUserIntegration", "INTEGRATION_WEB_PLAYER")
                    }
                )
            }.getOrNull()
        }
        val podcastCatsTask = async(Dispatchers.IO) {
            runCatching {
                pathfinder(
                    "browsePage",
                    buildJsonObject {
                        put("pagePagination", buildJsonObject { put("offset", 0); put("limit", 15) })
                        put("sectionPagination", buildJsonObject { put("offset", 0); put("limit", 50) })
                        put("uri", "spotify:page:0JQ5DArNBzkmxXHCqFLx2U")
                        put("browseEndUserIntegration", "INTEGRATION_WEB_PLAYER")
                        put("includeEpisodeContentRatingsV2", false)
                    }
                )
            }.getOrNull()
        }

        val allRoot = allTask.await()
        val podcastRoot = podcastCatsTask.await()

        val flatCats = mutableListOf<SpotifyBrowseCategory>()
        if (allRoot != null) {
            val data = allRoot["data"]?.objOrNull
            val container = data?.get("browseStart")?.objOrNull ?: data?.get("browse")?.objOrNull
            val rawSections = container?.get("sections")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
            val seen = HashSet<String>()
            for (sec in rawSections) {
                val items = sec.objOrNull?.get("sectionItems")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
                for (item in items) {
                    val cat = parseBrowseCategory(item.objOrNull ?: continue) ?: continue
                    if (seen.add(cat.uri)) flatCats.add(cat)
                }
            }
        }

        val podcastCats = mutableListOf<SpotifyBrowseCategory>()
        if (podcastRoot != null) {
            val browse = podcastRoot["data"]?.objOrNull?.get("browse")?.objOrNull
            val rawSections = browse?.get("sections")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
            val seenPod = HashSet<String>()
            val withArt = mutableListOf<SpotifyBrowseCategory>()
            val withoutArt = mutableListOf<SpotifyBrowseCategory>()
            for (sec in rawSections) {
                val items = sec.objOrNull?.get("sectionItems")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
                for (item in items) {
                    val cat = parseBrowseCategory(item.objOrNull ?: continue) ?: continue
                    if (seenPod.add(cat.uri)) {
                        if (cat.artworkUrl.isNotBlank()) withArt.add(cat) else withoutArt.add(cat)
                    }
                }
            }
            podcastCats.addAll(withArt)
            podcastCats.addAll(withoutArt)
        }

        if (flatCats.isNotEmpty()) {
            return@coroutineScope groupBrowseCategories(flatCats, podcastCats)
        }

        // Fallback: Spotify REST v1 browse categories (localized vi_VN)
        val rest = runCatching {
            webApiGet("https://api.spotify.com/v1/browse/categories?locale=vi_VN&limit=50")
        }.getOrNull()
        val rawItems = rest?.get("categories")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
        val palette = listOf("#477D95", "#BA5D07", "#8D1F34", "#E8115B", "#E13300", "#1E78E8", "#8D67AB", "#148A08", "#0D73EC", "#7358FF")
        val cats = rawItems.mapIndexedNotNull { idx, el ->
            val item = el.objOrNull ?: return@mapIndexedNotNull null
            val id = item["id"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: return@mapIndexedNotNull null
            val name = item["name"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: return@mapIndexedNotNull null
            val icon = pickPfImages(item["icons"]?.arrOrNull).orEmpty()
            SpotifyBrowseCategory(uri = "spotify:page:$id", title = name, colorHex = palette[idx % palette.size], artworkUrl = icon)
        }
        if (cats.isNotEmpty()) {
            listOf(SpotifyBrowseSection(id = "browse-all", title = "Thể loại", categories = cats))
        } else {
            emptyList()
        }
    }

    private fun groupBrowseCategories(
        all: List<SpotifyBrowseCategory>,
        podcastCategories: List<SpotifyBrowseCategory>
    ): List<SpotifyBrowseSection> {
        val genreOrder = listOf(
            "spotify:page:0JQ5DAqbMKFLIOWOrpNSUR", // Nhạc Việt
            "spotify:page:0JQ5DAqbMKFEZPnFQSFB1T", // R&B
            "spotify:page:0JQ5DAqbMKFGvOw3O4nLAf", // K-Pop
            "spotify:page:0JQ5DAqbMKFEC4WFtoNRpw", // Pop
            "spotify:page:0JQ5DAqbMKFQ00XGBls6ym", // Hip-Hop
            "spotify:page:0JQ5DAqbMKFDXXwE9BDJAr", // Rock
            "spotify:page:0JQ5DAqbMKFxXaXKP7zcDp", // La-tinh
            "spotify:page:0JQ5DAqbMKFHOzuVTgTizF", // Dance/Điện tử
            "spotify:page:0JQ5DAqbMKFCWjUTdzaG0e", // Indie
            "spotify:page:0JQ5DAqbMKFKLfwjuJMoNC", // Đồng quê
            "spotify:page:0JQ5DAqbMKFDkd668ypn6O", // Metal
            "spotify:page:0JQ5DAqbMKFAJ5xb0fwo9m", // Jazz
            "spotify:page:0JQ5DAqbMKFPrEiAOxgac3", // Cổ điển
            "spotify:page:0JQ5DAqbMKFy78wprEpAjl", // Dân gian & Acoustic
            "spotify:page:0JQ5DAqbMKFIpEuaCnimBj", // Soul
            "spotify:page:0JQ5DAqbMKFFoimhOqWzLB", // Trẻ em & Gia đình
            "spotify:page:0JQ5DAqbMKFziKOShCi009", // Anime
            "spotify:page:0JQ5DAqbMKFRieVZLLoo9m", // Nhạc không lời
            "spotify:page:0JQ5DAqbMKFAjfauKLOZiv", // Punk
            "spotify:page:0JQ5DAqbMKFLjmiZRss79w", // Ambient
            "spotify:page:0JQ5DAqbMKFQiK2EHwyjcU", // Blues
            "spotify:page:0JQ5DAqbMKFFtlLYUHv8bT", // Alternative
            "spotify:page:0JQ5DAqbMKFObNLOHydSW8", // Caribe
            "spotify:page:0JQ5DAqbMKFNQ0fGp4byGU", // Gốc Phi
            "spotify:page:0JQ5DAqbMKFFsW9N8maB6z", // Funk
            "spotify:page:0JQ5DAqbMKFDKyRxRDLIbk"  // Nghỉ lễ vui vẻ
        )
        val moodUris = setOf(
            "spotify:page:0JQ5DAqbMKFzHmL4tf05da", "spotify:page:0JQ5DAqbMKFFzDl7qN9Apr",
            "spotify:page:0JQ5DAqbMKFCuoRTxhYWow", "spotify:page:0JQ5DAqbMKFA6SOHvT3gck",
            "spotify:page:0JQ5DAqbMKFx0uLQR2okcc", "spotify:page:0JQ5DAqbMKFCbimwdOYlsl",
            "spotify:page:0JQ5DAqbMKFAXlCG6QvYQ4", "spotify:page:0JQ5DAqbMKFAUsdyVjCQuL",
            "spotify:page:0JQ5DAqbMKFCfObibaOZbv", "spotify:page:0JQ5DAqbMKFLb2EqgLtpjC",
            "spotify:page:0JQ5DAqbMKFRY5ok2pxXJ0", "spotify:page:0JQ5DAqbMKFAQy4HL4XU2D",
            "spotify:page:0JQ5DAqbMKFI3pNLtYMD9S", "spotify:page:0JQ5DAqbMKFNwFFRSG0HRv",
            "spotify:page:0JQ5DAqbMKFIVNxQgRNSg0"
        )
        val podcastUris = setOf(
            "spotify:page:0JQ5DArNBzkmxXHCqFLx2J", "spotify:page:0JQ5DAqbMKFDr3oFeQnVxq",
            "spotify:page:0JQ5IMCbQBLl5gxKLgufp8", "spotify:page:0JQ5IMCbQBLjfX9OdDrA5X",
            "spotify:page:0JQ5IMCbQBLyUJhSxhaPc6"
        )
        val skipWrapperUris = setOf("spotify:page:0JQ5DAqbMKFSi39LMRT0Cy")

        val byUri = all.associateBy { it.uri }
        val genreSet = genreOrder.toSet()
        val genres = genreOrder.mapNotNull { byUri[it] }
        val moods = mutableListOf<SpotifyBrowseCategory>()
        val discover = mutableListOf<SpotifyBrowseCategory>()
        val extraPodcasts = mutableListOf<SpotifyBrowseCategory>()
        for (cat in all) {
            val lower = cat.title.lowercase()
            if (lower.contains("sách nói") || lower.contains("audiobook") || cat.uri == "spotify:page:0JQ5DAixnpI6dkTTgG4G74") continue
            if (cat.uri in genreSet || cat.uri in skipWrapperUris) continue
            when (cat.uri) {
                in moodUris -> moods.add(cat)
                in podcastUris -> extraPodcasts.add(cat)
                else -> discover.add(cat)
            }
        }
        val mergedPodcasts = mutableListOf<SpotifyBrowseCategory>()
        val seenPod = HashSet<String>()
        for (cat in podcastCategories + extraPodcasts) {
            if (cat.uri == "spotify:page:0JQ5DArNBzkmxXHCqFLx2J") continue
            if (seenPod.add(cat.uri)) mergedPodcasts.add(cat)
        }
        val out = mutableListOf<SpotifyBrowseSection>()
        if (genres.isNotEmpty()) out.add(SpotifyBrowseSection("genres", "Thể loại", genres))
        if (mergedPodcasts.isNotEmpty()) out.add(SpotifyBrowseSection("podcasts", "Podcast", mergedPodcasts))
        if (moods.isNotEmpty()) out.add(SpotifyBrowseSection("moods", "Tâm trạng và hoạt động", moods))
        if (discover.isNotEmpty()) out.add(SpotifyBrowseSection("discover", "Khám phá thêm", discover))
        if (out.isEmpty()) out.add(SpotifyBrowseSection("browse-all", "Thể loại", all))
        return out
    }

    suspend fun fetchBrowsePage(uri: String, fallbackTitle: String = ""): SpotifyBrowsePage = withContext(Dispatchers.IO) {
        val root = pathfinder(
            "browsePage",
            buildJsonObject {
                put("pagePagination", buildJsonObject { put("offset", 0); put("limit", 15) })
                put("sectionPagination", buildJsonObject { put("offset", 0); put("limit", 20) })
                put("uri", uri)
                put("browseEndUserIntegration", "INTEGRATION_WEB_PLAYER")
                put("includeEpisodeContentRatingsV2", false)
            }
        )
        val browse = root["data"]?.objOrNull?.get("browse")?.objOrNull
        val headerData = browse?.get("header")?.objOrNull?.get("data")?.objOrNull
        val pageTitle = headerData?.get("title")?.objOrNull?.get("transformedLabel")?.primOrNull?.contentOrNull
            ?: headerData?.get("title")?.primOrNull?.contentOrNull
            ?: fallbackTitle

        val subcategories = mutableListOf<SpotifyBrowseCategory>()
        val shelves = mutableListOf<ShelfItem>()
        val rawSections = browse?.get("sections")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
        for (secEl in rawSections) {
            val sec = secEl.objOrNull ?: continue
            val secData = sec["data"]?.objOrNull
            val secTitle = secData?.get("title")?.objOrNull?.get("transformedLabel")?.primOrNull?.contentOrNull
                ?: secData?.get("title")?.primOrNull?.contentOrNull.orEmpty()
            val items = sec["sectionItems"]?.objOrNull?.get("items")?.arrOrNull.orEmpty()
            val cats = items.mapNotNull { it.objOrNull?.let(::parseBrowseCategory) }
            if (cats.isNotEmpty()) {
                subcategories.addAll(cats)
                continue
            }
            val cards = items.mapNotNull { it.objOrNull?.let(::parseBrowseContentCard) }
            if (cards.isNotEmpty()) {
                shelves.add(ShelfItem(title = secTitle.ifBlank { pageTitle }, cards = cards))
            }
        }
        SpotifyBrowsePage(uri = uri, title = pageTitle, subcategories = subcategories, shelves = shelves)
    }

    private fun parseBrowseCategory(item: JsonObject): SpotifyBrowseCategory? {
        val content = item["content"]?.objOrNull ?: item
        val outer = content["data"]?.objOrNull ?: content
        val inner = outer["data"]?.objOrNull ?: outer
        val card = inner["cardRepresentation"]?.objOrNull ?: outer["cardRepresentation"]?.objOrNull ?: return null
        val title = card["title"]?.objOrNull?.get("transformedLabel")?.primOrNull?.contentOrNull
            ?: card["title"]?.primOrNull?.contentOrNull.orEmpty()
        val uri = item["uri"]?.primOrNull?.contentOrNull
            ?: outer["uri"]?.primOrNull?.contentOrNull
            ?: inner["uri"]?.primOrNull?.contentOrNull
            ?: outer["featureUri"]?.primOrNull?.contentOrNull
            ?: inner["featureUri"]?.primOrNull?.contentOrNull.orEmpty()
        if (title.isBlank() || uri.isBlank()) return null
        val colorHex = card["backgroundColor"]?.objOrNull?.get("hex")?.primOrNull?.contentOrNull ?: "#477D95"
        val art = pickPfImages(card["artwork"]?.objOrNull?.get("sources")?.arrOrNull).orEmpty()
        return SpotifyBrowseCategory(uri = uri, title = title, colorHex = colorHex, artworkUrl = art)
    }

    private fun parseBrowseContentCard(item: JsonObject): CardItem? {
        val content = item["content"]?.objOrNull ?: item
        val wrapper = content["data"]?.objOrNull ?: content
        val typename = wrapper["__typename"]?.primOrNull?.contentOrNull.orEmpty()
        val inner = wrapper["data"]?.objOrNull ?: wrapper
        val uri = inner["uri"]?.primOrNull?.contentOrNull.orEmpty()
        if (typename.contains("Playlist") || uri.startsWith("spotify:playlist:")) {
            val card = parsePfPlaylistCard(inner) ?: return null
            val cleanDesc = cleanPlaylistDescription(inner["description"]?.primOrNull?.contentOrNull)
            return if (!cleanDesc.isNullOrBlank()) card.copy(subtitle = cleanDesc) else card
        }
        if (typename.contains("Album") || uri.startsWith("spotify:album:")) {
            return parsePfAlbumCard(inner)
        }
        if (typename.contains("Artist") || uri.startsWith("spotify:artist:")) {
            return parsePfArtistCard(inner)
        }
        if (typename.contains("Podcast") || uri.startsWith("spotify:show:")) {
            val name = inner["name"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: return null
            val id = uri.substringAfterLast(':')
            val pub = inner["publisher"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull ?: "Podcast"
            val thumb = pickPfImages(inner["coverArt"]?.objOrNull?.get("sources")?.arrOrNull)
            return CardItem(title = name, subtitle = pub, thumb = thumb, kind = "podcast", id = id)
        }
        return null
    }

    internal fun cleanPlaylistDescription(raw: String?): String? {
        var s = raw?.trim().orEmpty()
        if (s.isEmpty()) return null
        s = s.replace(Regex("<[^>]+>"), "")
            .replace("&amp;", "&")
            .replace("&quot;", "\"")
            .replace("&#x27;", "'")
            .replace("&#39;", "'")
            .replace("&apos;", "'")
        val lower = s.lowercase()
        for (marker in listOf("ảnh bìa:", "cover:")) {
            val pos = lower.lastIndexOf(marker)
            if (pos >= 0) {
                s = s.substring(0, pos)
                break
            }
        }
        while (s.isNotEmpty() && (s.last().isWhitespace() || s.last() in charArrayOf('.', '|', '-', '•', '·'))) {
            s = s.dropLast(1)
        }
        return s.trim().ifEmpty { null }
    }
}

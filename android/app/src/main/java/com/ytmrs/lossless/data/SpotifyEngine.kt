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
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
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
        val hashes: Map<String, String>,
        val createdAtMs: Long
    )

    private var cachedSession: Session? = null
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
            "removeFromLibrary"
        )

        private val FALLBACK_HASHES = mapOf(
            "searchDesktop" to "dd4baf2c2759133c5422531bda654eadd8363589991778e0496abb8b9d9a40bc",
            "home" to "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b",
            "getAlbum" to "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f",
            "queryArtistOverview" to "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7",
            "addToLibrary" to "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
            "removeFromLibrary" to "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148"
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
                json.parseToJsonElement(decoded).jsonObject["clientVersion"]?.jsonPrimitive?.contentOrNull
            }.getOrNull()
        } else {
            null
        } ?: "1.2.58.0"

        val bundleUrl = Regex("""src="([^"]*web-player/web-player[^"]*\.js)"""")
            .find(html)?.groupValues?.getOrNull(1)
            ?.let { if (it.startsWith("http")) it else "https://open.spotify.com$it" }
            ?: error("Could not locate Spotify web-player JS bundle")

        // 2. Discover or reuse persisted GraphQL query hashes
        val hashes = loadOrScanHashes(bundleUrl, force = force)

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
            val obj = json.parseToJsonElement(raw).jsonObject
            if (dc != null && obj["isAnonymous"]?.jsonPrimitive?.booleanOrNull != false) {
                error("Spotify session expired — please sign in again")
            }
            val at = obj["accessToken"]?.jsonPrimitive?.contentOrNull ?: error("No accessToken")
            val cid = obj["clientId"]?.jsonPrimitive?.contentOrNull ?: error("No clientId")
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
            val obj = json.parseToJsonElement(raw).jsonObject
            obj["granted_token"]?.jsonObject?.get("token")?.jsonPrimitive?.contentOrNull
                ?: error("No granted client token")
        }

        Session(
            spDcUsed = dc,
            accessToken = accessToken,
            clientToken = clientToken,
            clientVersion = clientVersion,
            deviceId = deviceId,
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
                val obj = json.parseToJsonElement(raw).jsonObject
                var bestVer = -1
                var bestBytes: ByteArray? = null
                for ((k, v) in obj) {
                    val ver = k.toIntOrNull() ?: continue
                    val arr = v as? JsonArray ?: continue
                    if (ver > bestVer) {
                        val b = arr.mapNotNull { it.jsonPrimitive.intOrNull?.toByte() }.toByteArray()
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

    private suspend fun loadOrScanHashes(bundleUrl: String, force: Boolean = false): Map<String, String> {
        val cachedBundle = prefs.getString("sp_hashes_bundle_v2", null)
        val cachedJson = prefs.getString("sp_hashes_map_v2", null)
        if (!force && cachedBundle == bundleUrl && !cachedJson.isNullOrBlank()) {
            val map = runCatching { json.decodeFromString<Map<String, String>>(cachedJson) }.getOrNull()
            if (map != null && map.containsKey("searchDesktop") && map.containsKey("fetchPlaylist")) {
                return FALLBACK_HASHES + map
            }
        }

        val bundleJs = http.newCall(Request.Builder().url(bundleUrl).header("User-Agent", UA).build())
            .execute().use { resp ->
                if (!resp.isSuccessful) error("Failed to fetch Spotify web-player JS")
                resp.body?.string().orEmpty()
            }

        val found = java.util.concurrent.ConcurrentHashMap<String, String>()
        scanOps(bundleJs, found)

        if (REQUIRED_OPS.any { !found.containsKey(it) }) {
            val chunks = parseStrictChunkUrls(bundleJs)
            for (batch in chunks.take(80).chunked(8)) {
                if (REQUIRED_OPS.all { found.containsKey(it) }) break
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

        val merged = LinkedHashMap<String, String>(FALLBACK_HASHES).apply { putAll(found) }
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

    private suspend fun pathfinder(operation: String, variables: JsonObject): JsonObject {
        var session = ensureSession(force = false)
        val hash = session.hashes[operation] ?: error("Missing Spotify hash for $operation")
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

        for (attempt in 0..1) {
            if (attempt == 1) {
                session = ensureSession(force = true)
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
            var shouldRetry = false
            val parsedResult = http.newCall(req).execute().use { resp ->
                if (resp.code == 401 && attempt == 0) {
                    shouldRetry = true
                    return@use null
                }
                val raw = resp.body?.string().orEmpty()
                if (attempt == 0 && raw.contains("PersistedQueryNotFound", ignoreCase = true)) {
                    shouldRetry = true
                    return@use null
                }
                if (!resp.isSuccessful) error("Spotify $operation HTTP ${resp.code}")
                val parsed = json.parseToJsonElement(raw).jsonObject
                if (attempt == 0 && parsed["errors"] != null && parsed["data"] == null) {
                    shouldRetry = true
                    return@use null
                }
                parsed
            }
            if (shouldRetry) continue
            if (parsedResult != null) return parsedResult
        }
        error("Spotify $operation unauthorized")
    }

    private suspend fun webApiGet(url: String): JsonObject {
        val session = ensureSession(force = false)
        val req = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${session.accessToken}")
            .header("Client-Token", session.clientToken)
            .header("Spotify-App-Version", session.clientVersion)
            .header("User-Agent", UA)
            .build()
        http.newCall(req).execute().use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) error("Spotify Web API HTTP ${resp.code}")
            return json.parseToJsonElement(raw).jsonObject
        }
    }

    // ---- Public High-Level Operations ----

    suspend fun home(): SpotifyHomeResponse = withContext(Dispatchers.IO) {
        val session = ensureSession()
        val tz = runCatching { TimeZone.getDefault().id }.getOrElse { "UTC" }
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
            val homeData = homeJson["data"]?.jsonObject?.get("home")?.jsonObject
            greeting = homeData?.get("greeting")?.jsonObject?.get("transformedLabel")?.jsonPrimitive?.contentOrNull
                ?: homeData?.get("greeting")?.jsonObject?.get("translatedBaseText")?.jsonPrimitive?.contentOrNull
                ?: ""

            val sections = homeData?.get("sectionContainer")?.jsonObject
                ?.get("sections")?.jsonObject
                ?.get("items")?.jsonArray.orEmpty()
            for (sec in sections) {
                val secObj = sec as? JsonObject ?: continue
                val title = secObj["data"]?.jsonObject?.get("title")?.jsonObject?.get("transformedLabel")?.jsonPrimitive?.contentOrNull
                    ?: secObj["data"]?.jsonObject?.get("title")?.jsonObject?.get("translatedBaseText")?.jsonPrimitive?.contentOrNull
                    ?: ""
                val items = secObj["sectionItems"]?.jsonObject?.get("items")?.jsonArray.orEmpty()
                val cards = mutableListOf<CardItem>()
                for (it in items) {
                    val content = (it as? JsonObject)?.get("content")?.jsonObject ?: continue
                    val data = content["data"]?.jsonObject ?: continue
                    val typeName = data["__typename"]?.jsonPrimitive?.contentOrNull.orEmpty()
                    when {
                        typeName.contains("Track", true) -> {
                            parsePfTrack(data, content["uri"]?.jsonPrimitive?.contentOrNull)?.let { tr ->
                                recTracks.add(tr)
                                cards.add(CardItem(tr.title, tr.artist, tr.thumb, "song", tr.id, track = tr))
                            }
                        }
                        typeName.contains("Playlist", true) -> {
                            val uri = content["uri"]?.jsonPrimitive?.contentOrNull ?: data["uri"]?.jsonPrimitive?.contentOrNull.orEmpty()
                            val pid = uri.substringAfterLast(":")
                            val name = data["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                            val owner = data["ownerV2"]?.jsonObject?.get("data")?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: "Playlist"
                            val thumb = pickPfImages(data["images"]?.jsonObject?.get("items")?.jsonArray?.firstOrNull()?.jsonObject?.get("sources")?.jsonArray)
                            if (pid.isNotBlank() && name.isNotBlank()) {
                                cards.add(CardItem(name, owner, thumb, "playlist", pid))
                            }
                        }
                        typeName.contains("Album", true) -> {
                            val uri = content["uri"]?.jsonPrimitive?.contentOrNull ?: data["uri"]?.jsonPrimitive?.contentOrNull.orEmpty()
                            val aid = uri.substringAfterLast(":")
                            val name = data["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
                            val artist = data["artists"]?.jsonObject?.get("items")?.jsonArray
                                ?.mapNotNull { it.jsonObject["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull }
                                ?.joinToString(", ").orEmpty()
                            val thumb = pickPfImages(data["coverArt"]?.jsonObject?.get("sources")?.jsonArray)
                            if (aid.isNotBlank() && name.isNotBlank()) {
                                cards.add(CardItem(name, artist.ifBlank { "Album" }, thumb, "album", aid))
                            }
                        }
                        typeName.contains("Artist", true) -> {
                            val uri = content["uri"]?.jsonPrimitive?.contentOrNull ?: data["uri"]?.jsonPrimitive?.contentOrNull.orEmpty()
                            val arid = uri.substringAfterLast(":")
                            val name = data["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull.orEmpty()
                            val thumb = pickPfImages(data["visuals"]?.jsonObject?.get("avatarImage")?.jsonObject?.get("sources")?.jsonArray)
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
            val top = runCatching { search("Today's Top Hits") }.getOrNull()
            val chill = runCatching { search("Chill Pop Hits") }.getOrNull()
            val vpop = runCatching { search("V-Pop Trending") }.getOrNull()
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
            recommendedTracks = recTracks.distinctBy { it.id }.take(12),
            shelves = shelves
        )
    }

    suspend fun suggestions(query: String): SuggestResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SuggestResponse()
        val (sr, topHits) = searchDesktopRaw(q, limit = 6, topResults = 4)

        val terms = LinkedHashSet<String>()
        val addTerm = { raw: String ->
            val clean = raw.trim()
            if (clean.length in 2..64 && !clean.equals(q, ignoreCase = true)) {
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

    suspend fun search(query: String): SearchResponse = withContext(Dispatchers.IO) {
        val q = query.trim()
        if (q.isEmpty()) return@withContext SearchResponse()
        searchDesktopRaw(q, limit = 15, topResults = 5).first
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
            val s = pf["data"]?.jsonObject?.get("searchV2")?.jsonObject
            if (s != null) {
                val tracks = s["tracksV2"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { it ->
                    val item = (it as? JsonObject)?.get("item")?.jsonObject ?: return@mapNotNull null
                    val rawData = item["data"]?.jsonObject
                    val data = rawData?.get("track")?.jsonObject ?: rawData
                    val uri = item["uri"]?.jsonPrimitive?.contentOrNull
                        ?: item["_uri"]?.jsonPrimitive?.contentOrNull
                        ?: data?.get("uri")?.jsonPrimitive?.contentOrNull
                    parsePfTrack(data, uri)
                }
                val artists = s["artists"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull {
                    parsePfArtistCard((it as? JsonObject)?.get("data")?.jsonObject)
                }
                val albums = s["albumsV2"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull {
                    parsePfAlbumCard((it as? JsonObject)?.get("data")?.jsonObject)
                }
                val playlists = s["playlists"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull {
                    parsePfPlaylistCard((it as? JsonObject)?.get("data")?.jsonObject)
                }
                val topHits = s["topResultsV2"]?.jsonObject?.get("itemsV2")?.jsonArray.orEmpty().mapNotNull { item ->
                    val wrap = (item as? JsonObject)?.get("item")?.jsonObject ?: return@mapNotNull null
                    val rawData = wrap["data"]?.jsonObject ?: return@mapNotNull null
                    val data = rawData["track"]?.jsonObject ?: rawData
                    val tn = data["__typename"]?.jsonPrimitive?.contentOrNull.orEmpty()
                    val uri = wrap["uri"]?.jsonPrimitive?.contentOrNull ?: wrap["_uri"]?.jsonPrimitive?.contentOrNull ?: data["uri"]?.jsonPrimitive?.contentOrNull
                    when {
                        tn.contains("Track", true) || uri?.contains(":track:") == true -> parsePfTrack(data, uri)?.let { tr ->
                            CardItem(tr.title, "Song · ${tr.artist}", tr.thumb, "song", tr.id, track = tr)
                        }
                        tn.contains("Artist", true) -> parsePfArtistCard(data)
                        tn.contains("Album", true) -> parsePfAlbumCard(data)
                        tn.contains("Playlist", true) -> parsePfPlaylistCard(data)
                        else -> null
                    }
                }
                return SearchResponse(
                    query = q,
                    tracks = tracks,
                    albums = albums,
                    artists = artists,
                    playlists = playlists
                ) to topHits
            }
        }

        // REST API fallback
        val encQ = URLEncoder.encode(q, StandardCharsets.UTF_8.toString())
        val v = webApiGet("https://api.spotify.com/v1/search?q=$encQ&type=track,artist,album,playlist&limit=$limit")
        val tracks = v["tracks"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull {
            parseRestTrack(it as? JsonObject)
        }
        val artists = v["artists"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val thumb = o["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
            CardItem(name, "Artist", thumb, "artist", id, round = true)
        }
        val albums = v["albums"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val art = o["artists"]?.jsonArray?.mapNotNull { it.jsonObject["name"]?.jsonPrimitive?.contentOrNull }?.joinToString(", ").orEmpty()
            val thumb = o["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
            CardItem(name, art.ifBlank { "Album" }, thumb, "album", id)
        }
        val playlists = v["playlists"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { obj ->
            val o = obj as? JsonObject ?: return@mapNotNull null
            val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val name = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val owner = o["owner"]?.jsonObject?.get("display_name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
            val thumb = o["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
            CardItem(name, owner, thumb, "playlist", id)
        }
        return SearchResponse(q, tracks, albums, artists, playlists) to emptyList()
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
        val tracksNode = likedPf?.get("data")?.jsonObject?.get("me")?.jsonObject?.get("library")?.jsonObject?.get("tracks")?.jsonObject
        if (tracksNode != null) {
            likedTotal = tracksNode["totalCount"]?.jsonPrimitive?.intOrNull ?: 0
            for (item in tracksNode["items"]?.jsonArray.orEmpty()) {
                val tWrap = (item as? JsonObject)?.get("track")?.jsonObject ?: continue
                val uri = tWrap["_uri"]?.jsonPrimitive?.contentOrNull ?: tWrap["uri"]?.jsonPrimitive?.contentOrNull
                parsePfTrack(tWrap["data"]?.jsonObject, uri)?.let(likedTracks::add)
            }
        }
        if (likedTracks.isEmpty()) {
            runCatching { webApiGet("https://api.spotify.com/v1/me/tracks?limit=50") }.getOrNull()?.let { page ->
                likedTotal = page["total"]?.jsonPrimitive?.intOrNull ?: 0
                for (it in page["items"]?.jsonArray.orEmpty()) {
                    parseRestTrack((it as? JsonObject)?.get("track")?.jsonObject)?.let(likedTracks::add)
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

        val libItems = libV3?.get("data")?.jsonObject?.get("me")?.jsonObject?.get("libraryV3")?.jsonObject?.get("items")?.jsonArray.orEmpty()
        for (it in libItems) {
            val itemObj = (it as? JsonObject)?.get("item")?.jsonObject ?: continue
            val data = itemObj["data"]?.jsonObject ?: continue
            val uri = itemObj["_uri"]?.jsonPrimitive?.contentOrNull ?: itemObj["uri"]?.jsonPrimitive?.contentOrNull.orEmpty()
            if (!uri.contains(":playlist:")) continue
            val pid = uri.substringAfterLast(":")
            val name = data["name"]?.jsonPrimitive?.contentOrNull.orEmpty()
            val owner = data["ownerV2"]?.jsonObject?.get("data")?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
            val thumb = pickPfImages(data["images"]?.jsonObject?.get("items")?.jsonArray?.firstOrNull()?.jsonObject?.get("sources")?.jsonArray)
            if (pid.isNotBlank() && name.isNotBlank()) {
                playlists.add(CardItem(name, owner, thumb, "playlist", pid))
            }
        }

        if (playlists.isEmpty()) {
            runCatching { webApiGet("https://api.spotify.com/v1/me/playlists?limit=50") }.getOrNull()?.let { page ->
                for (it in page["items"]?.jsonArray.orEmpty()) {
                    val o = it as? JsonObject ?: continue
                    val id = o["id"]?.jsonPrimitive?.contentOrNull ?: continue
                    val name = o["name"]?.jsonPrimitive?.contentOrNull ?: continue
                    val owner = o["owner"]?.jsonObject?.get("display_name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
                    val thumb = o["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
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
                val album = pf?.get("data")?.jsonObject?.get("albumUnion")?.jsonObject
                if (album != null) {
                    val title = album["name"]?.jsonPrimitive?.contentOrNull ?: fallbackTitle
                    val thumb = pickPfImages(album["coverArt"]?.jsonObject?.get("sources")?.jsonArray) ?: fallbackThumb
                    val albumArtist = album["artists"]?.jsonObject?.get("items")?.jsonArray
                        ?.mapNotNull { it.jsonObject["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull }
                        ?.joinToString(", ").orEmpty()
                    val tracks = album["tracksV2"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { row ->
                        val tObj = (row as? JsonObject)?.get("track")?.jsonObject ?: return@mapNotNull null
                        parsePfTrack(tObj, tObj["uri"]?.jsonPrimitive?.contentOrNull)?.copy(
                            album = title,
                            thumb = thumb ?: fallbackThumb
                        )
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "album", title, albumArtist.ifBlank { "Album" }, thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val v = webApiGet("https://api.spotify.com/v1/albums/$cleanId")
                val title = v["name"]?.jsonPrimitive?.contentOrNull ?: fallbackTitle
                val thumb = v["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull ?: fallbackThumb
                val artistLine = v["artists"]?.jsonArray?.mapNotNull { it.jsonObject["name"]?.jsonPrimitive?.contentOrNull }?.joinToString(", ").orEmpty()
                val tracks = v["tracks"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { it ->
                    val o = it as? JsonObject ?: return@mapNotNull null
                    val tid = o["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                    val tname = o["name"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                    val tArt = o["artists"]?.jsonArray?.mapNotNull { it.jsonObject["name"]?.jsonPrimitive?.contentOrNull }?.joinToString(", ").orEmpty()
                    val dur = o["duration_ms"]?.jsonPrimitive?.longOrNull?.let { ((it + 500) / 1000).toInt() }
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
                val artist = pf?.get("data")?.jsonObject?.get("artistUnion")?.jsonObject
                if (artist != null) {
                    val name = artist["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: fallbackTitle
                    val thumb = pickPfImages(artist["visuals"]?.jsonObject?.get("avatarImage")?.jsonObject?.get("sources")?.jsonArray) ?: fallbackThumb
                    val tracks = artist["discography"]?.jsonObject?.get("topTracks")?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { row ->
                        val tObj = (row as? JsonObject)?.get("track")?.jsonObject ?: return@mapNotNull null
                        parsePfTrack(tObj, tObj["uri"]?.jsonPrimitive?.contentOrNull)
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "artist", name, "Top Tracks", thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val top = webApiGet("https://api.spotify.com/v1/artists/$cleanId/top-tracks?market=US")
                val tracks = top["tracks"]?.jsonArray.orEmpty().mapNotNull { parseRestTrack(it as? JsonObject) }
                CollectionDetail(cleanId, "artist", fallbackTitle, "Top Tracks", fallbackThumb, tracks, PlatformMode.SPOTIFY)
            }

            else -> {
                val pf = runCatching {
                    pathfinder(
                        "fetchPlaylist",
                        buildJsonObject {
                            put("uri", "spotify:playlist:$cleanId")
                            put("offset", 0)
                            put("limit", 100)
                            put("enableWatchFeedEntrypoint", false)
                        }
                    )
                }.getOrNull()
                val p = pf?.get("data")?.jsonObject?.get("playlistV2")?.jsonObject
                if (p != null) {
                    val title = p["name"]?.jsonPrimitive?.contentOrNull ?: fallbackTitle
                    val owner = p["ownerV2"]?.jsonObject?.get("data")?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
                    val thumb = pickPfImages(p["images"]?.jsonObject?.get("items")?.jsonArray?.firstOrNull()?.jsonObject?.get("sources")?.jsonArray) ?: fallbackThumb
                    val tracks = p["content"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull { row ->
                        val rowObj = row as? JsonObject ?: return@mapNotNull null
                        val wrap = rowObj["itemV2"]?.jsonObject ?: rowObj["item"]?.jsonObject ?: rowObj
                        val uri = wrap["_uri"]?.jsonPrimitive?.contentOrNull ?: wrap["uri"]?.jsonPrimitive?.contentOrNull ?: wrap["data"]?.jsonObject?.get("uri")?.jsonPrimitive?.contentOrNull
                        val data = wrap["data"]?.jsonObject ?: wrap
                        parsePfTrack(data, uri)
                    }
                    if (tracks.isNotEmpty()) {
                        return@withContext CollectionDetail(cleanId, "playlist", title, owner, thumb ?: tracks.firstOrNull()?.thumb, tracks, PlatformMode.SPOTIFY)
                    }
                }
                val v = webApiGet("https://api.spotify.com/v1/playlists/$cleanId")
                val title = v["name"]?.jsonPrimitive?.contentOrNull ?: fallbackTitle
                val owner = v["owner"]?.jsonObject?.get("display_name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
                val thumb = v["images"]?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull ?: fallbackThumb
                val tracks = v["tracks"]?.jsonObject?.get("items")?.jsonArray.orEmpty().mapNotNull {
                    parseRestTrack((it as? JsonObject)?.get("track")?.jsonObject)
                }
                CollectionDetail(cleanId, "playlist", title, owner, thumb ?: tracks.firstOrNull()?.thumb, tracks, PlatformMode.SPOTIFY)
            }
        }
    }

    suspend fun setLiked(spotifyTrackId: String, like: Boolean): Boolean = withContext(Dispatchers.IO) {
        if (!isSignedIn) return@withContext false
        val op = if (like) "addToLibrary" else "removeFromLibrary"
        runCatching {
            pathfinder(
                op,
                buildJsonObject {
                    put("libraryItemUris", buildJsonArray {
                        add(kotlinx.serialization.json.JsonPrimitive("spotify:track:$spotifyTrackId"))
                    })
                }
            )
            true
        }.getOrDefault(false)
    }

    // ---- Parsers ----

    private fun parsePfTrack(data: JsonObject?, uriHint: String?): TrackItem? {
        if (data == null) return null
        val uri = uriHint ?: data["uri"]?.jsonPrimitive?.contentOrNull ?: return null
        if (!uri.contains(":track:")) return null
        val id = uri.substringAfterLast(":")
        val title = data["name"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
        if (id.isBlank() || title.isBlank()) return null

        val artists = data["artists"]?.jsonObject?.get("items")?.jsonArray
            ?.mapNotNull { it.jsonObject["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: it.jsonObject["name"]?.jsonPrimitive?.contentOrNull }
            ?.joinToString(", ")
            .orEmpty()
        val albumObj = data["albumOfTrack"]?.jsonObject
        val albumName = albumObj?.get("name")?.jsonPrimitive?.contentOrNull
        val thumb = pickPfImages(albumObj?.get("coverArt")?.jsonObject?.get("sources")?.jsonArray)
        val durMs = data["trackDuration"]?.jsonObject?.get("totalMilliseconds")?.jsonPrimitive?.longOrNull
            ?: data["duration"]?.jsonObject?.get("totalMilliseconds")?.jsonPrimitive?.longOrNull
            ?: data["duration_ms"]?.jsonPrimitive?.longOrNull
        val durSec = durMs?.let { ((it + 500) / 1000).toInt() }
        val explicit = data["contentRating"]?.jsonObject?.get("label")?.jsonPrimitive?.contentOrNull == "EXPLICIT"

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
        val uri = data["uri"]?.jsonPrimitive?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = data["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: return null
        val thumb = pickPfImages(data["visuals"]?.jsonObject?.get("avatarImage")?.jsonObject?.get("sources")?.jsonArray)
        return CardItem(name, "Artist", thumb, "artist", id, round = true)
    }

    private fun parsePfAlbumCard(data: JsonObject?): CardItem? {
        if (data == null) return null
        val uri = data["uri"]?.jsonPrimitive?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = data["name"]?.jsonPrimitive?.contentOrNull ?: return null
        val artist = data["artists"]?.jsonObject?.get("items")?.jsonArray
            ?.mapNotNull { it.jsonObject["profile"]?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull }
            ?.joinToString(", ").orEmpty()
        val thumb = pickPfImages(data["coverArt"]?.jsonObject?.get("sources")?.jsonArray)
        return CardItem(name, artist.ifBlank { "Album" }, thumb, "album", id)
    }

    private fun parsePfPlaylistCard(data: JsonObject?): CardItem? {
        if (data == null) return null
        val uri = data["uri"]?.jsonPrimitive?.contentOrNull ?: return null
        val id = uri.substringAfterLast(":")
        val name = data["name"]?.jsonPrimitive?.contentOrNull ?: return null
        val owner = data["ownerV2"]?.jsonObject?.get("data")?.jsonObject?.get("name")?.jsonPrimitive?.contentOrNull ?: "Spotify"
        val thumb = pickPfImages(data["images"]?.jsonObject?.get("items")?.jsonArray?.firstOrNull()?.jsonObject?.get("sources")?.jsonArray)
        return CardItem(name, owner, thumb, "playlist", id)
    }

    private fun parseRestTrack(o: JsonObject?): TrackItem? {
        if (o == null) return null
        val id = o["id"]?.jsonPrimitive?.contentOrNull ?: return null
        val title = o["name"]?.jsonPrimitive?.contentOrNull ?: return null
        val artist = o["artists"]?.jsonArray?.mapNotNull { it.jsonObject["name"]?.jsonPrimitive?.contentOrNull }?.joinToString(", ").orEmpty()
        val albumObj = o["album"]?.jsonObject
        val albumName = albumObj?.get("name")?.jsonPrimitive?.contentOrNull
        val thumb = albumObj?.get("images")?.jsonArray?.firstOrNull()?.jsonObject?.get("url")?.jsonPrimitive?.contentOrNull
        val durSec = o["duration_ms"]?.jsonPrimitive?.longOrNull?.let { ((it + 500) / 1000).toInt() }
        val isrc = o["external_ids"]?.jsonObject?.get("isrc")?.jsonPrimitive?.contentOrNull
        return TrackItem(
            id = "sp:$id",
            title = title,
            artist = artist,
            album = albumName,
            thumb = thumb,
            durationSec = durSec,
            isrc = isrc,
            explicit = o["explicit"]?.jsonPrimitive?.booleanOrNull == true,
            spotify = true
        )
    }

    private fun pickPfImages(sources: JsonArray?): String? {
        val list = sources?.mapNotNull { it as? JsonObject }.orEmpty()
        if (list.isEmpty()) return null
        return list.maxByOrNull { it["width"]?.jsonPrimitive?.intOrNull ?: 0 }?.get("url")?.jsonPrimitive?.contentOrNull
            ?: list.lastOrNull()?.get("url")?.jsonPrimitive?.contentOrNull
    }

    private fun between(text: String, start: String, end: String): String? {
        val i = text.indexOf(start)
        if (i < 0) return null
        val from = i + start.length
        val j = text.indexOf(end, from)
        if (j < 0) return null
        return text.substring(from, j)
    }
}

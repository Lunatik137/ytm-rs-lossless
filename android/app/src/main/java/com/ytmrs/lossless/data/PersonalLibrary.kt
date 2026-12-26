package com.ytmrs.lossless.data

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.graphics.Typeface
import android.util.Base64
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID

internal fun spotifyEntityId(raw: String, kind: String): String? {
    val trimmed = raw.trim()
    val bare = trimmed
        .removePrefix("spotify:$kind:")
        .let { if (kind == "track") it.removePrefix("sp:") else it }
        .substringBefore('?')
        .substringBefore('#')
    return bare.takeIf { it.length == 22 && it.all { c -> c in 'A'..'Z' || c in 'a'..'z' || c in '0'..'9' } }
}

enum class LibrarySortOrder(val label: String) {
    RECENT("Gần đây"),
    RECENTLY_ADDED("Mới thêm gần đây"),
    ALPHABETICAL("Thứ tự chữ cái")
}

/**
 * 100% wire-compatible with iOS `.spotubeplaylist` (`PersonalPlaylist` in `PersonalLibrary.swift`).
 * REQUIRED keys are always serialized (`encodeDefaults = true`).
 * Optional null keys are omitted (`explicitNulls = false`).
 */
@Serializable
data class PersonalPlaylist(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val title: String,
    val description: String = "",
    val cover: String? = null,
    val tracks: List<TrackItem> = emptyList(),
    val podcastEpisodes: List<JsonElement>? = null
) {
    val episodes: List<JsonElement> get() = podcastEpisodes.orEmpty()

    val itemSummary: String
        get() = when {
            tracks.isEmpty() && episodes.isEmpty() -> "Trống"
            episodes.isEmpty() -> "${tracks.size} bài hát"
            tracks.isEmpty() -> "${episodes.size} tập"
            else -> "${tracks.size} bài hát · ${episodes.size} tập"
        }

    fun portableCopy(): PersonalPlaylist {
        val seenTracks = HashSet<String>()
        val cleanTracks = tracks.mapNotNull { t ->
            val valid = if (t.isSpotify) {
                spotifyEntityId(t.spotifyTrackId, "track") != null
            } else {
                val bare = t.id.removePrefix("yt:")
                bare.length == 11 && bare.all { it.isLetterOrDigit() || it == '_' || it == '-' }
            }
            if (!valid) return@mapNotNull null
            val key = if (t.isSpotify) "sp:${t.spotifyTrackId}" else "yt:${t.id.removePrefix("yt:")}"
            if (!seenTracks.add(key)) return@mapNotNull null
            t.copy(localPath = null, thumb = PersonalLibrary.sanitizeRemoteThumb(t.thumb))
        }
        val seenEps = HashSet<String>()
        val cleanEps = episodes.mapNotNull { el ->
            val obj = el as? JsonObject ?: return@mapNotNull null
            val id = (obj["id"] as? JsonPrimitive)?.content ?: return@mapNotNull null
            if (spotifyEntityId(id, "episode") != id || !seenEps.add(id)) return@mapNotNull null
            buildJsonObject {
                obj.forEach { (k, v) ->
                    if (k != "previewURL" && k != "audioPreviewURL") put(k, v)
                }
                put("videoPreview", JsonPrimitive(false))
            }
        }
        return copy(
            tracks = cleanTracks,
            podcastEpisodes = cleanEps.takeIf { it.isNotEmpty() }
        )
    }

    fun exportBytes(): ByteArray = PersonalLibrary.wireJson.encodeToString(portableCopy()).toByteArray(Charsets.UTF_8)

    fun exportFilename(): String {
        val safe = title.take(48).map { if (it.isLetterOrDigit() || it == ' ') it else '-' }.joinToString("").trim()
        return "${safe.ifEmpty { "Playlist" }}.spotubeplaylist"
    }

    fun toCollectionDetail(platform: PlatformMode): CollectionDetail = CollectionDetail(
        id = "personal:$id",
        kind = "playlist",
        title = title,
        subtitle = itemSummary,
        thumb = null,
        tracks = tracks,
        platform = platform
    )
}

@Serializable
data class EntryActivity(
    val addedAt: Double = 0.0,
    val openedAt: Double = 0.0,
    val playedAt: Double = 0.0,
    val playCount: Long = 0L
) {
    val recentAt: Double get() = maxOf(addedAt, openedAt)
}

@Serializable
data class PersonalLibraryData(
    val playlists: List<PersonalPlaylist> = emptyList(),
    val pinnedIds: Set<String> = emptySet(),
    val activity: Map<String, EntryActivity> = emptyMap()
)

class PersonalLibrary(private val filesDir: File, val platform: PlatformMode) {
    private val dir = File(filesDir, "personal_library")
    private val file = File(dir, "Library-${platform.name}.json")
    var data: PersonalLibraryData = load()
        private set

    private fun load(): PersonalLibraryData = runCatching {
        if (!file.isFile) PersonalLibraryData()
        else wireJson.decodeFromString<PersonalLibraryData>(file.readText(Charsets.UTF_8))
    }.getOrDefault(PersonalLibraryData())

    @Synchronized
    fun save() {
        runCatching {
            dir.mkdirs()
            val tmp = File(dir, "${file.name}.tmp")
            tmp.writeText(wireJson.encodeToString(data), Charsets.UTF_8)
            tmp.renameTo(file)
        }
    }

    fun nextTitle(): String {
        val base = "Danh sách phát của tôi"
        val lower = data.playlists.map { it.title.lowercase() }.toSet()
        if (base.lowercase() !in lower) return base
        var n = 2
        while ("$base $n".lowercase() in lower) n++
        return "$base $n"
    }

    fun createPlaylist(title: String, description: String = "", cover: String? = null): PersonalPlaylist {
        val resolvedTitle = title.trim().ifEmpty { nextTitle() }
        val p = PersonalPlaylist(title = resolvedTitle, description = description, cover = cover)
        val now = System.currentTimeMillis() / 1000.0
        data = data.copy(
            playlists = listOf(p) + data.playlists,
            activity = data.activity + (p.id to EntryActivity(addedAt = now))
        )
        save()
        return p
    }

    fun updateMetadata(id: String, title: String, description: String, cover: String?): Boolean {
        val clean = title.trim()
        if (clean.isEmpty()) return false
        val idx = data.playlists.indexOfFirst { it.id == id }
        if (idx < 0) return false
        val updated = data.playlists.toMutableList()
        updated[idx] = updated[idx].copy(title = clean, description = description, cover = cover)
        data = data.copy(playlists = updated)
        save()
        return true
    }

    fun deletePlaylist(id: String) {
        data = data.copy(
            playlists = data.playlists.filterNot { it.id == id },
            pinnedIds = data.pinnedIds - id,
            activity = data.activity - id
        )
        save()
    }

    fun togglePin(id: String) {
        val pins = if (id in data.pinnedIds) data.pinnedIds - id else data.pinnedIds + id
        data = data.copy(pinnedIds = pins)
        save()
    }

    fun addTrack(playlistId: String, track: TrackItem): Boolean {
        val idx = data.playlists.indexOfFirst { it.id == playlistId }
        if (idx < 0) return false
        val cur = data.playlists[idx]
        val key = if (track.isSpotify) "sp:${track.spotifyTrackId}" else "yt:${track.id.removePrefix("yt:")}"
        if (cur.tracks.any { (if (it.isSpotify) "sp:${it.spotifyTrackId}" else "yt:${it.id.removePrefix("yt:")}") == key }) return false
        val updated = data.playlists.toMutableList()
        updated[idx] = cur.copy(tracks = cur.tracks + track.copy(localPath = null))
        data = data.copy(playlists = updated)
        save()
        return true
    }

    fun saveItems(playlistId: String, tracks: List<TrackItem>): Boolean {
        val idx = data.playlists.indexOfFirst { it.id == playlistId }
        if (idx < 0) return false
        val updated = data.playlists.toMutableList()
        updated[idx] = updated[idx].copy(tracks = tracks)
        data = data.copy(playlists = updated)
        save()
        return true
    }

    fun sortedPlaylists(order: LibrarySortOrder): List<PersonalPlaylist> =
        data.playlists.sortedWith(compareByDescending<PersonalPlaylist> { it.id in data.pinnedIds }.thenComparator { a, b ->
            when (order) {
                LibrarySortOrder.RECENT -> {
                    val ra = data.activity[a.id]?.recentAt ?: 0.0
                    val rb = data.activity[b.id]?.recentAt ?: 0.0
                    rb.compareTo(ra)
                }
                LibrarySortOrder.RECENTLY_ADDED -> {
                    val ra = data.activity[a.id]?.addedAt ?: 0.0
                    val rb = data.activity[b.id]?.addedAt ?: 0.0
                    rb.compareTo(ra)
                }
                LibrarySortOrder.ALPHABETICAL -> a.title.compareTo(b.title, ignoreCase = true)
            }
        })

    fun importBytes(bytes: ByteArray): PersonalPlaylist {
        val imported = importPlaylistBytes(bytes, platform)
        val now = System.currentTimeMillis() / 1000.0
        data = data.copy(
            playlists = listOf(imported) + data.playlists,
            activity = data.activity + (imported.id to EntryActivity(addedAt = now))
        )
        save()
        return imported
    }

    companion object {
        const val MAX_IMPORT_BYTES = 10 * 1024 * 1024
        const val MAX_COVER_BASE64_BYTES = 256 * 1024
        const val MAX_COVER_IMPORT_BYTES = 512 * 1024

        @OptIn(ExperimentalSerializationApi::class)
        val wireJson: Json = Json {
            ignoreUnknownKeys = true
            isLenient = true
            encodeDefaults = true
            explicitNulls = false
        }

        fun sanitizeRemoteThumb(raw: String?): String? {
            val t = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            if (t.startsWith("spotify:image:")) return "https://i.scdn.co/image/${t.removePrefix("spotify:image:")}"
            val normalized = when {
                t.startsWith("//") -> "https:$t"
                t.startsWith("http://") -> {
                    val host = t.removePrefix("http://").substringBefore('/')
                    if (host in setOf("i.ytimg.com", "i.scdn.co", "lh3.googleusercontent.com", "yt3.ggpht.com", "img.youtube.com")) {
                        "https://${t.removePrefix("http://")}"
                    } else return null
                }
                else -> t
            }
            return normalized.takeIf { it.startsWith("https://") }
        }

        fun importPlaylistBytes(bytes: ByteArray, platform: PlatformMode?): PersonalPlaylist {
            require(bytes.size <= MAX_IMPORT_BYTES) { "Tệp playlist vượt quá 10 MB" }
            val parsed = wireJson.decodeFromString<PersonalPlaylist>(bytes.toString(Charsets.UTF_8))
            val hadItems = parsed.tracks.isNotEmpty() || parsed.episodes.isNotEmpty()
            var clean = parsed.portableCopy().let { it.copy(title = it.title.trim()) }
            require(clean.title.isNotEmpty()) { "Tên playlist trống" }
            if (platform != null) {
                val filteredTracks = clean.tracks.filter { (platform == PlatformMode.SPOTIFY) == it.isSpotify }
                val filteredEps = if (platform == PlatformMode.YOUTUBE) null else clean.podcastEpisodes
                require(!hadItems || filteredTracks.isNotEmpty() || !filteredEps.isNullOrEmpty()) {
                    "Playlist không có nội dung cho thư viện đang mở."
                }
                clean = clean.copy(tracks = filteredTracks, podcastEpisodes = filteredEps)
            }
            val safeCover = clean.cover?.let { b64 ->
                runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull()
                    ?.takeIf { it.size <= MAX_COVER_IMPORT_BYTES }
                    ?.let { b64 }
            }
            return clean.copy(id = UUID.randomUUID().toString().uppercase(), cover = safeCover)
        }

        fun encodeCoverBitmap(src: Bitmap): String? {
            val side = minOf(src.width, src.height)
            val cropped = Bitmap.createBitmap(src, (src.width - side) / 2, (src.height - side) / 2, side, side)
            val scaled = Bitmap.createScaledBitmap(cropped, 512, 512, true)
            for (quality in listOf(88, 72, 55, 35)) {
                val out = ByteArrayOutputStream()
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
                val b64 = Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
                if (b64.length <= MAX_COVER_BASE64_BYTES) return b64
            }
            return null
        }

        fun decodeCoverBitmap(b64: String?): Bitmap? {
            if (b64.isNullOrBlank()) return null
            return runCatching {
                val raw = Base64.decode(b64, Base64.DEFAULT)
                BitmapFactory.decodeByteArray(raw, 0, raw.size)
            }.getOrNull()
        }

        fun renderShareCardPng(playlist: PersonalPlaylist, story: Boolean): ByteArray {
            val w = 1080
            val h = if (story) 1920 else 1080
            val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bmp)
            val bg = Paint().apply {
                shader = LinearGradient(0f, 0f, w.toFloat(), h.toFloat(), Color.rgb(42, 24, 62), Color.rgb(12, 16, 26), Shader.TileMode.CLAMP)
            }
            canvas.drawRect(0f, 0f, w.toFloat(), h.toFloat(), bg)
            val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE
                textSize = 64f
                typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            }
            val subPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb(200, 230, 230, 240)
                textSize = 36f
            }
            val yStart = if (story) 320f else 140f
            decodeCoverBitmap(playlist.cover)?.let { cover ->
                val dest = android.graphics.Rect(140, yStart.toInt(), 540, yStart.toInt() + 400)
                canvas.drawBitmap(cover, null, dest, null)
            }
            canvas.drawText(playlist.title.take(28), 140f, yStart + 500f, titlePaint)
            canvas.drawText(playlist.itemSummary, 140f, yStart + 565f, subPaint)
            playlist.tracks.take(4).forEachIndexed { idx, t ->
                canvas.drawText("${idx + 1}. ${t.title.take(36)}", 140f, yStart + 650f + idx * 54f, subPaint)
            }
            canvas.drawText("Spotube", 140f, h - 100f, titlePaint.apply { textSize = 38f })
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
            bmp.recycle()
            return out.toByteArray()
        }
    }
}

object PlaylistSuggestions {
    fun page(sources: List<TrackItem>, existing: List<TrackItem>, platform: PlatformMode, offset: Int): List<TrackItem> {
        val excluded = existing.map { if (it.isSpotify) "sp:${it.spotifyTrackId}" else "yt:${it.id.removePrefix("yt:")}" }.toSet()
        val seen = HashSet<String>()
        val pool = sources.filter { t ->
            t.id.isNotBlank() && t.title.isNotBlank() &&
                ((platform == PlatformMode.SPOTIFY) == t.isSpotify) &&
                run {
                    val key = if (t.isSpotify) "sp:${t.spotifyTrackId}" else "yt:${t.id.removePrefix("yt:")}"
                    key !in excluded && seen.add(key)
                }
        }
        if (pool.isEmpty()) return emptyList()
        val count = minOf(5, pool.size)
        return (0 until count).map { pool[(offset + it) % pool.size] }
    }
}

package com.ytmrs.lossless.data

import android.content.Context
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.coroutineContext

class DownloadManager internal constructor(
    private val dir: File,
    private val http: OkHttpClient
) {
    constructor(context: Context, http: OkHttpClient) : this(
        File(context.filesDir, "downloads").apply { mkdirs() },
        http
    )

    private val indexFile = File(dir, "index.json")
    private val mutex = Mutex()
    private val activeCalls = ConcurrentHashMap<String, Call>()
    private val cancelledIds = ConcurrentHashMap.newKeySet<String>()
    private val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
        coerceInputValues = true
    }

    private fun safeId(id: String): String =
        id.replace(Regex("[^A-Za-z0-9_-]"), "_").take(96).ifBlank { "track" }

    private fun readIndexLocked(): MutableList<TrackItem> {
        if (!indexFile.exists()) return mutableListOf()
        return runCatching {
            json.decodeFromString<List<TrackItem>>(indexFile.readText()).toMutableList()
        }.getOrElse { mutableListOf() }
    }

    private fun writeIndexLocked(list: List<TrackItem>) {
        runCatching {
            indexFile.writeText(json.encodeToString(list))
        }
    }

    suspend fun listDownloaded(): List<TrackItem> = withContext(Dispatchers.IO) {
        mutex.withLock {
            readIndexLocked().filter { item ->
                val p = item.localPath
                !p.isNullOrBlank() && File(p).let { it.exists() && it.length() > 0L }
            }
        }
    }

    fun getLocalFile(trackId: String): File? {
        val base = safeId(trackId)
        for (ext in listOf("flac", "m4a", "webm", "mp3", "opus", "ts")) {
            val f = File(dir, "$base.$ext")
            if (f.exists() && f.length() > 4096L) return f
        }
        return null
    }

    fun isDownloaded(trackId: String): Boolean = getLocalFile(trackId) != null

    suspend fun download(
        track: TrackItem,
        audio: ResolvedAudio,
        onProgress: (Float) -> Unit = {}
    ): File = withContext(Dispatchers.IO) {
        cancelledIds.remove(track.id)
        if (audio.isLocal) {
            val existing = getLocalFile(track.id)
            if (existing != null) {
                onProgress(1f)
                return@withContext existing
            }
        }
        val ext = when {
            audio.isHls -> "ts"
            audio.lossless || audio.codec.contains("FLAC", ignoreCase = true) -> "flac"
            audio.codec.contains("MP3", ignoreCase = true) -> "mp3"
            audio.codec.contains("OPUS", ignoreCase = true) -> "webm"
            else -> "m4a"
        }
        val target = File(dir, "${safeId(track.id)}.$ext")
        val tmp = File(dir, "${safeId(track.id)}.$ext.part")
        if (tmp.exists()) tmp.delete()

        try {
            if (audio.isHls) {
                downloadHlsSegments(track.id, audio.url, tmp, onProgress)
            } else {
                val req = Request.Builder()
                    .url(audio.url)
                    .header("User-Agent", YtmEngine.VISIONOS_UA)
                    .build()
                val call = http.newCall(req)
                activeCalls[track.id] = call

                call.execute().use { resp ->
                    if (!resp.isSuccessful) {
                        error("Download HTTP ${resp.code}")
                    }
                    val body = resp.body ?: error("Empty download body")
                    val total = body.contentLength().takeIf { it > 0L } ?: audio.sizeBytes ?: -1L
                    val buf = ByteArray(32 * 1024)
                    var written = 0L
                    var lastEmit = 0L
                    onProgress(0.01f)
                    body.byteStream().use { input ->
                        FileOutputStream(tmp).use { out ->
                            while (true) {
                                coroutineContext.ensureActive()
                                if (cancelledIds.contains(track.id)) {
                                    throw CancellationException("Đã huỷ tải xuống")
                                }
                                val read = input.read(buf)
                                if (read < 0) break
                                out.write(buf, 0, read)
                                written += read
                                val now = System.currentTimeMillis()
                                if (now - lastEmit >= 65L) {
                                    lastEmit = now
                                    val pct = if (total > 0L) {
                                        (written.toFloat() / total.toFloat()).coerceIn(0.01f, 0.99f)
                                    } else {
                                        (written.toFloat() / (written.toFloat() + 2_500_000f)).coerceIn(0.02f, 0.92f)
                                    }
                                    onProgress(pct)
                                }
                            }
                        }
                    }
                }
            }
            if (cancelledIds.contains(track.id)) {
                throw CancellationException("Đã huỷ tải xuống")
            }
            if (!tmp.exists() || tmp.length() < 4096L) {
                tmp.delete()
                error("Tệp tải xuống quá nhỏ")
            }
            // Remove older format variants for this track
            for (oldExt in listOf("flac", "m4a", "webm", "mp3", "opus", "ts")) {
                val f = File(dir, "${safeId(track.id)}.$oldExt")
                if (f != target && f.exists()) f.delete()
            }
            if (target.exists()) target.delete()
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }

            mutex.withLock {
                val current = readIndexLocked().filterNot { it.id == track.id }.toMutableList()
                current.add(0, track.copy(localPath = target.absolutePath))
                writeIndexLocked(current)
            }
            onProgress(1f)
            target
        } catch (t: Throwable) {
            tmp.delete()
            throw t
        } finally {
            activeCalls.remove(track.id)
            cancelledIds.remove(track.id)
        }
    }

    fun cancel(trackId: String) {
        cancelledIds.add(trackId)
        activeCalls.remove(trackId)?.cancel()
        val base = safeId(trackId)
        for (ext in listOf("flac", "m4a", "webm", "mp3", "opus", "ts")) {
            File(dir, "$base.$ext.part").delete()
        }
    }

    private suspend fun downloadHlsSegments(
        trackId: String,
        manifestUrl: String,
        outFile: File,
        onProgress: (Float) -> Unit
    ) {
        var playlistUrl = manifestUrl
        var playlistText = fetchText(trackId, playlistUrl)

        // If master playlist, pick best audio / highest-bandwidth variant
        if (playlistText.contains("#EXT-X-STREAM-INF") || playlistText.contains("#EXT-X-MEDIA:")) {
            val mediaUri = Regex("""#EXT-X-MEDIA:[^\n]*TYPE=AUDIO[^\n]*URI="([^"]+)"""")
                .find(playlistText)?.groupValues?.getOrNull(1)
            val chosenVariant = mediaUri ?: run {
                val lines = playlistText.lines()
                var bestBw = -1L
                var bestUri: String? = null
                for (i in lines.indices) {
                    if (lines[i].startsWith("#EXT-X-STREAM-INF")) {
                        val bw = Regex("""BANDWIDTH=(\d+)""").find(lines[i])?.groupValues?.getOrNull(1)?.toLongOrNull() ?: 0L
                        val nextLine = lines.getOrNull(i + 1)?.trim().orEmpty()
                        if (nextLine.isNotBlank() && !nextLine.startsWith("#") && bw >= bestBw) {
                            bestBw = bw
                            bestUri = nextLine
                        }
                    }
                }
                bestUri
            }
            if (!chosenVariant.isNullOrBlank()) {
                playlistUrl = URL(URL(playlistUrl), chosenVariant).toString()
                playlistText = fetchText(trackId, playlistUrl)
            }
        }

        val initUri = Regex("""#EXT-X-MAP:[^\n]*URI="([^"]+)"""")
            .find(playlistText)?.groupValues?.getOrNull(1)
            ?.let { URL(URL(playlistUrl), it).toString() }
        val segments = playlistText.lines()
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith("#") }
            .map { URL(URL(playlistUrl), it).toString() }
        if (segments.isEmpty()) error("Playlist HLS không có phân đoạn âm thanh")

        val allUrls = buildList {
            if (initUri != null) add(initUri)
            addAll(segments)
        }
        val buf = ByteArray(16 * 1024)
        FileOutputStream(outFile).use { out ->
            allUrls.forEachIndexed { idx, segUrl ->
                coroutineContext.ensureActive()
                if (cancelledIds.contains(trackId)) throw CancellationException("Đã huỷ tải xuống")
                val req = Request.Builder().url(segUrl).header("User-Agent", YtmEngine.VISIONOS_UA).build()
                val call = http.newCall(req)
                activeCalls[trackId] = call
                call.execute().use { resp ->
                    if (!resp.isSuccessful) error("HLS segment HTTP ${resp.code}")
                    val body = resp.body ?: return@use
                    body.byteStream().use { input ->
                        while (true) {
                            coroutineContext.ensureActive()
                            if (cancelledIds.contains(trackId)) throw CancellationException("Đã huỷ tải xuống")
                            val r = input.read(buf)
                            if (r < 0) break
                            out.write(buf, 0, r)
                        }
                    }
                }
                onProgress(((idx + 1).toFloat() / allUrls.size.toFloat()).coerceIn(0.02f, 0.99f))
            }
        }
    }

    private fun fetchText(trackId: String, url: String): String {
        val req = Request.Builder().url(url).header("User-Agent", YtmEngine.VISIONOS_UA).build()
        val call = http.newCall(req)
        activeCalls[trackId] = call
        return call.execute().use { resp ->
            if (!resp.isSuccessful) error("Manifest HTTP ${resp.code}")
            resp.body?.string().orEmpty()
        }
    }

    suspend fun delete(trackId: String) = withContext(Dispatchers.IO) {
        val base = safeId(trackId)
        for (ext in listOf("flac", "m4a", "webm", "mp3", "opus", "ts")) {
            File(dir, "$base.$ext").delete()
        }
        mutex.withLock {
            val updated = readIndexLocked().filterNot { it.id == trackId }
            writeIndexLocked(updated)
        }
    }
}

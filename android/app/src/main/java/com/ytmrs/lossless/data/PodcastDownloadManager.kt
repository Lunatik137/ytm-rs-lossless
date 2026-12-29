package com.ytmrs.lossless.data

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ConcurrentHashMap

@Serializable
data class DownloadedPodcastEntry(
    val episode: SpotifyPodcastEpisode,
    val fileName: String,
    val sizeBytes: Long,
    val downloadedAtMs: Long
)

class PodcastDownloadManager(
    context: Context,
    private val http: OkHttpClient
) {
    private val dir = File(context.filesDir, "podcast_downloads").apply { mkdirs() }
    private val indexFile = File(dir, "index.json")
    private val json = Json { ignoreUnknownKeys = true; isLenient = true; encodeDefaults = true }
    private val activeCalls = ConcurrentHashMap<String, Call>()

    @Synchronized
    private fun loadIndex(): LinkedHashMap<String, DownloadedPodcastEntry> {
        if (!indexFile.isFile) return LinkedHashMap()
        return runCatching {
            val list = json.decodeFromString<List<DownloadedPodcastEntry>>(indexFile.readText())
            LinkedHashMap<String, DownloadedPodcastEntry>().apply {
                for (entry in list) {
                    val f = File(dir, entry.fileName)
                    if (f.name == entry.fileName && f.isFile && f.length() > 1024L) {
                        put(entry.episode.id, entry)
                    }
                }
            }
        }.getOrElse { LinkedHashMap() }
    }

    @Synchronized
    private fun saveIndex(map: Map<String, DownloadedPodcastEntry>) {
        dir.mkdirs()
        val tmp = File(dir, "index.json.tmp")
        tmp.writeText(json.encodeToString(map.values.toList()))
        java.nio.file.Files.move(tmp.toPath(), indexFile.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
    }

    fun localFileFor(episodeId: String): File? {
        val entry = loadIndex()[episodeId] ?: return null
        val f = File(dir, entry.fileName)
        return f.takeIf { it.isFile && it.length() > 1024L }
    }

    fun listDownloaded(): List<DownloadedPodcastEntry> =
        loadIndex().values.sortedByDescending { it.downloadedAtMs }

    fun downloadedIds(): Set<String> = loadIndex().keys.toSet()

    fun cancel(episodeId: String) {
        activeCalls.remove(episodeId)?.cancel()
    }

    @Synchronized
    fun delete(episodeId: String): Boolean {
        cancel(episodeId)
        val map = loadIndex()
        val removed = map.remove(episodeId) ?: return false
        if (!File(dir, removed.fileName).delete()) return false
        return runCatching { saveIndex(map) }.isSuccess
    }

    suspend fun download(
        episode: SpotifyPodcastEpisode,
        streamUrl: String,
        onProgress: (Float) -> Unit
    ): DownloadedPodcastEntry = withContext(Dispatchers.IO) {
        dir.mkdirs()
        val ext = when {
            streamUrl.contains(".mp3", ignoreCase = true) -> "mp3"
            streamUrl.contains(".aac", ignoreCase = true) -> "aac"
            streamUrl.contains(".opus", ignoreCase = true) -> "opus"
            else -> "m4a"
        }
        val safeId = episode.id.replace(Regex("[^A-Za-z0-9_-]"), "_")
        val fileName = "$safeId.$ext"
        val encoded = File(dir, "$safeId.part.m4a")
        val tmpFile = File(dir, "$fileName.part")

        val req = Request.Builder()
            .url(streamUrl)
            .header("User-Agent", "Mozilla/5.0")
            .build()
        val call = http.newCall(req)
        check(activeCalls.putIfAbsent(episode.id, call) == null)
        try {
            call.execute().use { resp ->
                if (!resp.isSuccessful) error("Tải podcast thất bại (HTTP ${resp.code})")
                val body = resp.body ?: error("Luồng podcast rỗng")
                val mime = body.contentType()?.toString().orEmpty()
                require(!mime.startsWith("text/") && !mime.contains("json") && !mime.contains("mpegurl")) { "Nguồn không phải tệp âm thanh" }
                val total = body.contentLength()
                var written = 0L
                var lastPct = -1
                body.byteStream().use { input ->
                    FileOutputStream(tmpFile).use { output ->
                        val buf = ByteArray(16 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            output.write(buf, 0, n)
                            written += n
                            if (total > 0L) {
                                val pct = ((written * 100L) / total).toInt().coerceIn(0, 100)
                                if (pct != lastPct) {
                                    lastPct = pct
                                    onProgress(pct / 100f)
                                }
                            } else {
                                onProgress(-1f)
                            }
                        }
                    }
                }
                if (written < 1024L) {
                    tmpFile.delete()
                    error("Tệp podcast tải về quá nhỏ hoặc lỗi")
                }
                val job = kotlin.coroutines.coroutineContext[kotlinx.coroutines.Job]
                val compressed = PodcastAac.compress(tmpFile, encoded) { call.isCanceled() || job?.isActive == false }
                val finalName = if (compressed) "$safeId.m4a" else fileName
                val outFile = File(dir, finalName)
                val payload = if (compressed) encoded else tmpFile
                val entry = DownloadedPodcastEntry(episode, finalName, payload.length(), System.currentTimeMillis())
                synchronized(this@PodcastDownloadManager) {
                    check(!call.isCanceled() && job?.isActive != false)
                    java.nio.file.Files.move(payload.toPath(), outFile.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
                    val map = loadIndex()
                    map[episode.id] = entry
                    saveIndex(map)
                }
                onProgress(1f)
                entry
            }
        } catch (t: Throwable) {
            tmpFile.delete()
            throw t
        } finally {
            tmpFile.delete()
            encoded.delete()
            activeCalls.remove(episode.id, call)
        }
    }
}

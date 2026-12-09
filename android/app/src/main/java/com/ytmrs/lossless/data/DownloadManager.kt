package com.ytmrs.lossless.data

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream

class DownloadManager(
    context: Context,
    private val http: OkHttpClient
) {
    private val dir = File(context.filesDir, "downloads").apply { mkdirs() }
    private val indexFile = File(dir, "index.json")
    private val mutex = Mutex()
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
        for (ext in listOf("flac", "m4a", "webm", "mp3", "opus")) {
            val f = File(dir, "$base.$ext")
            if (f.exists() && f.length() > 4096L) return f
        }
        return null
    }

    fun isDownloaded(trackId: String): Boolean = getLocalFile(trackId) != null

    suspend fun download(track: TrackItem, audio: ResolvedAudio): File = withContext(Dispatchers.IO) {
        if (audio.isHls) {
            error("HLS streams cannot be saved directly as single files")
        }
        if (audio.isLocal) {
            val existing = getLocalFile(track.id)
            if (existing != null) return@withContext existing
        }
        val ext = when {
            audio.lossless || audio.codec.contains("FLAC", ignoreCase = true) -> "flac"
            audio.codec.contains("MP3", ignoreCase = true) -> "mp3"
            audio.codec.contains("OPUS", ignoreCase = true) -> "webm"
            else -> "m4a"
        }
        val target = File(dir, "${safeId(track.id)}.$ext")
        val tmp = File(dir, "${safeId(track.id)}.$ext.part")

        val req = Request.Builder()
            .url(audio.url)
            .header("User-Agent", YtmEngine.VISIONOS_UA)
            .build()

        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) {
                error("Download HTTP ${resp.code}")
            }
            val body = resp.body ?: error("Empty download body")
            body.byteStream().use { input ->
                FileOutputStream(tmp).use { out ->
                    input.copyTo(out, bufferSize = 32 * 1024)
                }
            }
        }
        if (!tmp.exists() || tmp.length() < 4096L) {
            tmp.delete()
            error("Downloaded file too small")
        }
        // Remove older format variants for this track
        for (oldExt in listOf("flac", "m4a", "webm", "mp3", "opus")) {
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
        target
    }

    suspend fun delete(trackId: String) = withContext(Dispatchers.IO) {
        val base = safeId(trackId)
        for (ext in listOf("flac", "m4a", "webm", "mp3", "opus")) {
            File(dir, "$base.$ext").delete()
        }
        mutex.withLock {
            val updated = readIndexLocked().filterNot { it.id == trackId }
            writeIndexLocked(updated)
        }
    }
}

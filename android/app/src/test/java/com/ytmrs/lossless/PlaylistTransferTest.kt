package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.CollectionDownload
import com.ytmrs.lossless.player.CollectionTrackStatus
import com.ytmrs.lossless.player.pendingDownloads
import kotlinx.coroutines.*
import okhttp3.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

class PlaylistTransferTest {
    @Test fun pausedAndCancelledListsKeepOnlySharedWork() {
        val tracks = listOf(TrackItem(id = "1"), TrackItem(id = "2"))
        val a = CollectionDownload("a", "A", tracks, listOf(CollectionTrackStatus.DOWNLOADING, CollectionTrackStatus.WAITING))
        val b = CollectionDownload("b", "B", tracks.take(1), listOf(CollectionTrackStatus.WAITING))
        assertEquals(listOf("1", "2"), pendingDownloads(emptyMap(), listOf(b, a)).keys.toList())
        assertEquals(listOf("1"), pendingDownloads(emptyMap(), listOf(b, a.copy(paused = true))).keys.toList())
        assertTrue(pendingDownloads(emptyMap(), listOf(b.copy(stopping = true), a.copy(paused = true))).isEmpty())
    }

    @Test fun cancelInterruptsStalledHttpBody() = runBlocking {
        val dir = Files.createTempDirectory("playlist-stall").toFile()
        try {
            java.net.ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1")).use { socket ->
                socket.soTimeout = 5000
                val manager = DownloadManager(dir, OkHttpClient())
                val firstBytes = CompletableDeferred<Unit>()
                val job = async(Dispatchers.IO) {
                    runCatching {
                        manager.download(TrackItem(id = "blocked"),
                            ResolvedAudio(url = "http://127.0.0.1:${socket.localPort}/track"),
                            onBytes = { _, _ -> firstBytes.complete(Unit) })
                    }
                }
                socket.accept().use { peer ->
                    val header = "HTTP/1.1 200 OK\r\nContent-Length: 90000\r\n\r\n"
                    peer.getOutputStream().apply {
                        write(header.toByteArray())
                        write(ByteArray(8192))
                        flush()
                    }
                    withTimeout(5000) { firstBytes.await() }
                    manager.cancel("blocked")
                    assertTrue(withTimeout(3000) { job.await() }.isFailure)
                    assertFalse(manager.isDownloaded("blocked"))
                    assertFalse(dir.resolve("blocked.m4a.part").exists())
                }
            }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test fun clampOptions() {
        assertEquals(2, AppSettings(parallelDownloads = 1).clamped().parallelDownloads)
        assertEquals(6, AppSettings(parallelDownloads = 10, strictFlac = true).clamped().parallelDownloads)
        assertTrue(AppSettings(strictFlac = true).clamped().strictFlac)
    }

    @Test fun rejectMislabeledFlacAndKeepPreviousCopy() = runBlocking {
        val dir = Files.createTempDirectory("playlist-download").toFile()
        try {
            val data = ByteArray(8192)
            "fLaC".encodeToByteArray().copyInto(data)
            val client = OkHttpClient.Builder().addInterceptor { chain ->
                Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                    .code(200).message("OK").body(data.toResponseBody()).build()
            }.build()
            val manager = DownloadManager(dir, client)
            val old = dir.resolve("song.m4a").apply { writeBytes(ByteArray(8192)) }
            val track = TrackItem(id = "song", title = "Demo")
            val audio = ResolvedAudio(url = "https://example.invalid/music", codec = "FLAC", lossless = true)
            assertTrue(runCatching { manager.download(track, audio, strict = true) }.isFailure)
            assertFalse(manager.available(track.id, true))
            assertTrue(old.exists())
            assertFalse(dir.resolve("song.flac.part").exists())
            assertTrue(runCatching { manager.download(track, audio.copy(codec = "AAC", lossless = false), strict = true) }.isFailure)
            var bytes = 0L
            manager.download(track, audio.copy(codec = "AAC", lossless = false), onBytes = { n, _ -> bytes = n })
            assertEquals(data.size.toLong(), bytes)
            assertTrue(manager.available(track.id, false))
        } finally {
            dir.deleteRecursively()
        }
    }
}

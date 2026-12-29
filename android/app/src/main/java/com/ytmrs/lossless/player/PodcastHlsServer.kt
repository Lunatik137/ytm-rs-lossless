package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.PodcastHls
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Lightweight loopback HTTP server (127.0.0.1:0) that serves in-memory HLS v7 VOD playlists
 * (`master.m3u8`, `audio.m3u8`, `video-{id}.m3u8`) generated from Spotify fMP4 manifests.
 * Actual media segments are fetched directly by ExoPlayer from Spotify CDN.
 */
class PodcastHlsServer {
    private val executor = Executors.newCachedThreadPool()
    private var serverSocket: ServerSocket? = null
    @Volatile private var activeHls: PodcastHls? = null
    @Volatile private var activeToken: String = ""

    fun start(hls: PodcastHls): String {
        ensureListening()
        activeHls = hls
        val token = UUID.randomUUID().toString().replace("-", "")
        activeToken = token
        val port = serverSocket?.localPort ?: error("HLS loopback socket failed")
        return "http://127.0.0.1:$port/$token/master.m3u8"
    }

    @Synchronized
    private fun ensureListening() {
        if (serverSocket != null && serverSocket?.isClosed == false) return
        val ss = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        serverSocket = ss
        executor.execute {
            while (!ss.isClosed) {
                val client = runCatching { ss.accept() }.getOrNull() ?: break
                executor.execute { handle(client) }
            }
        }
    }

    private fun handle(socket: Socket) {
        socket.use { s ->
            val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.US_ASCII))
            val reqLine = reader.readLine() ?: return
            val path = reqLine.split(" ").getOrNull(1)?.substringBefore('?') ?: return
            val parts = path.trimStart('/').split('/')
            val out = s.getOutputStream()
            if (parts.size != 2 || parts[0] != activeToken) {
                out.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                return
            }
            val body = activeHls?.playlist(parts[1])?.toByteArray(Charsets.UTF_8)
            if (body == null) {
                out.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                return
            }
            val header = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n"
            out.write(header.toByteArray(Charsets.US_ASCII))
            out.write(body)
            out.flush()
        }
    }

    fun stop() {
        activeHls = null
        activeToken = ""
        runCatching { serverSocket?.close() }
        serverSocket = null
    }
}

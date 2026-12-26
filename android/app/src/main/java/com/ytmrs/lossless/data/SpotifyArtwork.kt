package com.ytmrs.lossless.data

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import okhttp3.OkHttpClient
import okhttp3.Request

object SpotifyArtwork {
    private val album = Regex("""https://i\.scdn\.co/image/ab67616d0000(?:4851|1e02|b273|82c1)([a-fA-F0-9]+)""")
    private val mosaic = Regex("""https://mosaic\.scdn\.co/(?:60|300|640)/(.+)""")

    fun variants(raw: String?, pixels: Int): List<String> {
        if (raw.isNullOrBlank()) return emptyList()
        val url = if (raw.startsWith("spotify:image:")) "https://i.scdn.co/image/" + raw.substringAfterLast(':') else raw
        val hash = album.matchEntire(url)?.groupValues?.get(1)
        if (hash != null) {
            val prefix = "https://i.scdn.co/image/ab67616d0000"
            return listOfNotNull(
                if (pixels >= 544) prefix + "82c1" + hash else null,
                prefix + (if (pixels <= 64) "4851" else if (pixels <= 300) "1e02" else "b273") + hash,
                url
            ).distinct()
        }
        val tiles = mosaic.matchEntire(url)?.groupValues?.get(1) ?: return listOf(url)
        val size = if (pixels <= 64) 60 else if (pixels <= 300) 300 else 640
        return listOf("https://mosaic.scdn.co/$size/$tiles", url).distinct()
    }

    fun embed(file: File, format: String, thumb: String?, http: OkHttpClient) {
        if (format !in listOf("mp3", "flac")) return
        val urls = variants(thumb, 1500).filter { album.matches(it) }
        for (url in urls) {
            val jpeg = runCatching {
                http.newCall(Request.Builder().url(url).build()).execute().use { response ->
                    if (!response.isSuccessful) return@use null
                    response.peekBody(1_048_577).bytes().takeIf {
                        it.size in 4..1_048_576 && it[0] == (-1).toByte() && it[1] == (-40).toByte() &&
                            it[it.lastIndex - 1] == (-1).toByte() && it.last() == (-39).toByte()
                    }
                }
            }.getOrNull() ?: continue
            val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
            android.graphics.BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) continue
            insertPicture(file, format, jpeg, bounds.outWidth, bounds.outHeight)
            return
        }
    }

    // Write a replacement file so artwork errors can never truncate the original.
    internal fun insertPicture(file: File, format: String, jpeg: ByteArray, width: Int, height: Int) {
        val tmp = File.createTempFile("art", ".part", file.parentFile)
        try {
            DataInputStream(file.inputStream().buffered()).use { input ->
                DataOutputStream(tmp.outputStream().buffered()).use { out ->
                    if (format == "flac") {
                        val header = ByteArray(42).also { input.readFully(it) }
                        if (header.decodeToString(0, 4) != "fLaC" || header[4].toInt() and 127 != 0 ||
                            header[5].toInt() != 0 || header[6].toInt() != 0 || header[7].toInt() != 34) return
                        val last = header[4].toInt() and 128
                        header[4] = 0
                        out.write(header)
                        out.writeInt(((last or 6) shl 24) or (42 + jpeg.size))
                        out.writeInt(3)
                        out.writeInt(10)
                        out.writeBytes("image/jpeg")
                        for (v in listOf(0, width, height, 24, 0, jpeg.size)) out.writeInt(v)
                    } else {
                        input.mark(10)
                        val head = ByteArray(10).also { input.readFully(it) }
                        val tagged = head.decodeToString(0, 3) == "ID3"
                        if (!tagged) input.reset()
                        val version = if (tagged) head[3].toInt() else 3
                        if (tagged && (version !in 3..4 || head[5].toInt() != 0 || head.drop(6).any { it < 0 })) return
                        val old = if (tagged) head.drop(6).fold(0) { n, b -> n * 128 + b } else 0
                        if (old > file.length() || old > 16_777_216) return
                        fun syncSafe(n: Int) { for (shift in 21 downTo 0 step 7) out.writeByte((n shr shift) and 127) }
                        out.writeBytes("ID3")
                        out.writeByte(version)
                        out.writeShort(0)
                        syncSafe(old + jpeg.size + 24)
                        out.writeBytes("APIC")
                        if (version == 4) syncSafe(jpeg.size + 14) else out.writeInt(jpeg.size + 14)
                        out.writeShort(0)
                        out.writeByte(0)
                        out.writeBytes("image/jpeg")
                        out.write(byteArrayOf(0, 3, 0))
                    }
                    out.write(jpeg)
                    input.copyTo(out)
                }
            }
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } finally { tmp.delete() }
    }
}

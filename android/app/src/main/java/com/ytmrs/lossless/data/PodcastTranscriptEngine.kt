package com.ytmrs.lossless.data

import android.content.SharedPreferences
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import org.xmlpull.v1.XmlPullParser
import org.xmlpull.v1.XmlPullParserFactory
import java.io.File
import java.io.StringReader
import java.net.URLEncoder
import java.security.MessageDigest
import java.text.Normalizer
import kotlin.math.abs
import kotlin.math.ceil

@Serializable
data class TranscriptBundle(
    val source: String = "",
    val cues: List<PodcastPreviewCue> = emptyList(),
    val paragraphs: List<String> = emptyList(),
    val audioUrl: String? = null,
    val hasUnverifiedSources: Boolean = false
)

@Serializable
data class AlignmentPoint(
    val position: Double,
    val offset: Double,
    val previous: Double? = null,
    val ramp: Double? = null
)

@Serializable
data class TranscriptAlignment(
    val points: MutableList<AlignmentPoint> = mutableListOf(),
    var manualMs: Long = 0L
) {
    fun record(position: Double, offset: Double) {
        if (!position.isFinite() || position < 0.0 || !offset.isFinite()) return
        points.removeAll { abs(it.position - position) < 4.0 }
        points.add(AlignmentPoint(position, offset))
        points.sortBy { it.position }
        if (points.size > 512) points.removeAt(0)
    }

    fun transition(position: Double, toOffset: Double) {
        val prev = offsetAt(position)
        if (abs(prev - toOffset) < 0.3) return
        points.removeAll { abs(it.position - position) < 1e-6 }
        points.add(AlignmentPoint(position, toOffset, previous = prev, ramp = maxOf(2.0, abs(toOffset - prev) * 2.0)))
        points.sortBy { it.position }
        if (points.size > 512) points.removeAt(0)
    }

    fun compensate(gapStart: Double, gapEnd: Double, confirmedShift: Double): Boolean {
        val len = gapEnd - gapStart
        val before = offsetAt(gapStart)
        if (len <= 3.0 || abs(before - len - confirmedShift) >= 1.0) return false
        if (points.any { it.position >= gapStart && it.position < gapEnd }) return false
        points.add(AlignmentPoint(gapStart, before - len, previous = before, ramp = len))
        points.sortBy { it.position }
        return true
    }

    fun offsetAt(position: Double): Double {
        val p = points.lastOrNull { it.position <= position } ?: return 0.0
        val from = p.previous
        val ramp = p.ramp
        return if (from != null && ramp != null && ramp > 0.0) {
            from + (p.offset - from) * ((position - p.position) / ramp).coerceIn(0.0, 1.0)
        } else p.offset
    }

    fun correctedTime(position: Double): Double =
        (position + offsetAt(position) + manualMs / 1000.0).coerceAtLeast(0.0)

    fun seekTime(targetTime: Double, fromPos: Double): Double {
        val target = targetTime - manualMs / 1000.0
        var best = (target - offsetAt(fromPos)).coerceAtLeast(0.0)
        var bestErr = abs(best + offsetAt(best) - target)
        val candidates = mutableListOf<Double>()
        for (i in -1 until points.size) {
            val p = if (i < 0) AlignmentPoint(0.0, 0.0) else points[i]
            val limit = points.getOrNull(i + 1)?.position ?: Double.POSITIVE_INFINITY
            if (p.previous != null && p.ramp != null && p.offset - p.previous > -p.ramp) {
                val elapsed = (target - p.position - p.previous) / (1.0 + (p.offset - p.previous) / p.ramp)
                if (elapsed >= 0.0 && elapsed < p.ramp && p.position + elapsed < limit) {
                    candidates.add(p.position + elapsed)
                }
            }
            val t = target - p.offset
            if (t >= p.position + (p.ramp ?: 0.0) && t < limit) candidates.add(t)
            val boundary = abs(p.position + (p.previous ?: p.offset) - target)
            if (boundary < bestErr) {
                bestErr = boundary
                best = p.position
            }
        }
        return candidates.minByOrNull { abs(it - fromPos) } ?: best
    }

    companion object {
        fun matchSample(cues: List<PodcastPreviewCue>, sample: List<PodcastPreviewCue>, sampleStart: Double): Double? {
            fun flatten(src: List<PodcastPreviewCue>): List<Pair<String, Double>> {
                val out = mutableListOf<Pair<String, Double>>()
                for (c in src) {
                    val words = c.text.lowercase().split(Regex("[^\\p{L}\\p{N}]+")).filter { it.isNotEmpty() }
                    val n = words.size.coerceAtLeast(1).toDouble()
                    words.forEachIndexed { idx, w -> out.add(w to (c.start + (c.end - c.start) * (idx / n))) }
                }
                return out
            }
            val heard = flatten(sample).take(48)
            if (heard.size < 6 || heard.map { it.first }.toSet().size < 4) return null
            val full = flatten(cues)
            if (full.size < 6) return null
            val pairs = HashMap<String, MutableList<Int>>()
            for (j in 1 until heard.size) {
                pairs.getOrPut("${heard[j - 1].first} ${heard[j].first}") { mutableListOf() }.add(j)
            }
            val votes = HashMap<Int, Int>()
            for (i in 1 until full.size) {
                pairs["${full[i - 1].first} ${full[i].first}"]?.forEach { j ->
                    votes[i - j] = (votes[i - j] ?: 0) + 1
                }
            }
            val minVotes = maxOf(2, heard.size / 6)
            val seeds = votes.filter { it.value >= minVotes }.keys
            if (seeds.isEmpty() || seeds.size > 256) return null
            val band = 3
            val width = band * 2 + 1
            val n = heard.size
            val minMatches = maxOf(6, ceil(n * 0.7).toInt())
            val scores = mutableListOf<Triple<Int, Double, Int>>()
            for (base in seeds) {
                val dp = Array(n) { IntArray(width) }
                val shifts = mutableListOf<Double>()
                for (j in 0 until n) {
                    for (k in 0 until width) {
                        val i = base + j + (k - band)
                        if (i !in full.indices) continue
                        val eq = full[i].first == heard[j].first
                        var best = if (eq) 1 else 0
                        if (j > 0) {
                            best = maxOf(best, dp[j - 1][k] + if (eq) 1 else 0)
                            if (k + 1 < width) best = maxOf(best, dp[j - 1][k + 1])
                        }
                        if (k > 0) best = maxOf(best, dp[j][k - 1])
                        dp[j][k] = best
                        if (eq) shifts.add(full[i].second - heard[j].second - sampleStart)
                    }
                }
                val best = dp[n - 1].maxOrNull() ?: 0
                if (best >= minMatches && shifts.isNotEmpty()) {
                    shifts.sort()
                    val median = shifts[shifts.size / 2]
                    val agree = shifts.count { abs(it - median) <= 1.8 }
                    if (agree * 4 >= shifts.size * 3) scores.add(Triple(best, median, base))
                }
            }
            scores.sortByDescending { it.first }
            val top = scores.firstOrNull() ?: return null
            if (scores.drop(1).any { it.first + 1 >= top.first && (abs(it.second - top.second) > 2.0 || abs(it.third - top.third) > 4) }) {
                return null
            }
            return if (abs(top.second) < 0.3) 0.0 else top.second
        }
    }
}

data class AuditObservation(
    val kind: String = "absent",
    val source: String = "",
    val firstMs: Long? = null,
    val lastMs: Long? = null,
    val durationMs: Long? = null,
    val gapCount: Int = 0,
    val detail: String = ""
)

data class AuditRow(
    val episodeId: String,
    val title: String,
    val status: String,
    val full: AuditObservation
)

class PodcastTranscriptEngine(
    private val http: OkHttpClient,
    private val spotify: SpotifyEngine?,
    private val ytm: YtmEngine?,
    cacheDir: File?
) {
    private val json = Json { ignoreUnknownKeys = true; isLenient = true; encodeDefaults = true }
    private val diskDir = cacheDir?.let { File(it, "podcast_transcripts") }
    private val diskLimitBytes = 20_000_000L
    private val diskExpiryMs = 30L * 86_400_000L

    private fun cacheFile(epId: String, durMs: Long): File? {
        val d = diskDir ?: return null
        val key = MessageDigest.getInstance("SHA-256").digest("full|$epId|$durMs".toByteArray())
            .joinToString("") { "%02x".format(it) }.take(32)
        return File(d, "$key.json")
    }

    private fun readDisk(epId: String, durMs: Long): TranscriptBundle? {
        val f = cacheFile(epId, durMs) ?: return null
        if (!f.isFile) return null
        val expired = System.currentTimeMillis() - f.lastModified() > diskExpiryMs
        if (expired || f.length() > diskLimitBytes) {
            f.delete()
            return null
        }
        return runCatching { json.decodeFromString<TranscriptBundle>(f.readText()) }.getOrNull()
            ?.takeIf { it.cues.isNotEmpty() || it.paragraphs.isNotEmpty() }
    }

    private fun saveDisk(epId: String, durMs: Long, bundle: TranscriptBundle) {
        if (bundle.cues.isEmpty() && bundle.paragraphs.isEmpty()) return
        val f = cacheFile(epId, durMs) ?: return
        runCatching {
            diskDir?.mkdirs()
            val text = json.encodeToString(bundle)
            if (text.length <= diskLimitBytes) f.writeText(text)
            pruneDisk()
        }
    }

    private fun pruneDisk() {
        val d = diskDir ?: return
        val files = d.listFiles()?.filter { it.isFile && it.extension == "json" }?.sortedByDescending { it.lastModified() } ?: return
        var total = 0L
        val now = System.currentTimeMillis()
        for (f in files) {
            if (now - f.lastModified() > diskExpiryMs || total + f.length() > diskLimitBytes) f.delete()
            else total += f.length()
        }
    }

    suspend fun fetchBest(episode: SpotifyPodcastEpisode, refresh: Boolean = false, audio: File? = null): TranscriptBundle = withContext(Dispatchers.IO) {
        if (!refresh) {
            readDisk(episode.id, episode.durationMs)?.let { if (!needsRecovery(it.cues, episode.durationMs)) return@withContext it }
        }
        val official = runCatching { fetchSpotifyOfficial(episode) }.getOrNull()
        if (official != null && !needsRecovery(official.cues, episode.durationMs)) {
            saveDisk(episode.id, episode.durationMs, official)
            return@withContext official
        }
        val candidates = coroutineScope {
            val pub = async { runCatching { fetchPublisherOrCdn(episode) }.getOrNull() }
            val whip = async { runCatching { fetchWhipscribe(episode) }.getOrNull() }
            val pods = async { runCatching { fetchPodScripts(episode) }.getOrNull() }
            listOfNotNull(official, pub.await(), whip.await(), pods.await())
        }
        var best = TranscriptBundle()
        var fallbackAudio: String? = null
        for (c in candidates) {
            if (fallbackAudio == null) fallbackAudio = c.audioUrl
            if (chooseBetter(best.cues, c.cues, episode.durationMs)) {
                best = c
            } else if (best.paragraphs.isEmpty() && c.paragraphs.isNotEmpty()) {
                best = best.copy(paragraphs = c.paragraphs, source = best.source.ifEmpty { c.source })
            }
        }
        if (best.cues.isEmpty() && audio != null) {
            val cues = transcribeDownload(http, audio, null)?.get("cues")?.arrOrNull.orEmpty().mapNotNull {
                runCatching { json.decodeFromString<PodcastPreviewCue>(it.toString()) }.getOrNull()
            }.filter { it.start >= 0 && it.end > it.start && it.text.isNotBlank() }
            if (cues.isNotEmpty()) best = best.copy(source = "Cloud ASR", cues = cues)
        }
        if (best.audioUrl == null) best = best.copy(audioUrl = fallbackAudio)
        if (best.cues.isNotEmpty() || best.paragraphs.isNotEmpty()) saveDisk(episode.id, episode.durationMs, best)
        best
    }

    suspend fun measureOffset(file: File, cues: List<PodcastPreviewCue>, atMs: Long): Double? =
        withContext(Dispatchers.IO) {
            val job = kotlin.coroutines.coroutineContext[kotlinx.coroutines.Job]
            val tmp = File.createTempFile("speech-", ".m4a", file.parentFile)
            try {
                if (!PodcastAac.compress(file, tmp, atMs) { job?.isActive == false }) return@withContext null
                if (job?.isActive == false) return@withContext null
                val sample = transcribeDownload(http, tmp, null)?.get("cues")?.arrOrNull.orEmpty().mapNotNull {
                    runCatching { json.decodeFromString<PodcastPreviewCue>(it.toString()) }.getOrNull()
                }
                TranscriptAlignment.matchSample(cues, sample, atMs / 1000.0)
            } finally {
                tmp.delete()
            }
        }

    private suspend fun fetchSpotifyOfficial(episode: SpotifyPodcastEpisode): TranscriptBundle? {
        val sp = spotify ?: return null
        val id = spotifyEntityId(episode.id, "episode") ?: return null
        for (url in listOf(
            "https://spclient.wg.spotify.com/transcript-read-along/v2/episode/$id?format=json",
            "https://spclient.wg.spotify.com/transcript-read-along/v2/episode/$id"
        )) {
            val raw = sp.rawSpclientGet(url) ?: continue
            val cues = parseSpotifyTranscript(raw, episode.durationMs, false)
            if (cues.isNotEmpty()) return TranscriptBundle(source = "Spotify", cues = cues)
            val urls = mutableListOf<String>()
            runCatching { collectUrls(json.parseToJsonElement(raw), urls) }
            for (nu in urls.take(4)) {
                val nb = httpGet(nu) ?: continue
                val nc = parseSpotifyTranscript(nb, episode.durationMs, false)
                if (nc.isNotEmpty()) return TranscriptBundle(source = "Spotify CDN", cues = nc)
            }
        }
        return null
    }

    private fun fetchPublisherOrCdn(episode: SpotifyPodcastEpisode): TranscriptBundle? {
        val show = episode.show ?: return null
        val sid = spotifyEntityId(show.id, "show")
        val eid = spotifyEntityId(episode.id, "episode")
        if (sid != null && eid != null) {
            val cdn = httpGet("https://transcript-files.spotifycdn.com/$sid/$eid/transcript.srt")
            if (cdn != null) {
                val cues = parseSpotifyTranscript(cdn, episode.durationMs, false)
                if (cues.isNotEmpty()) return TranscriptBundle(source = "Spotify CDN", cues = cues)
            }
        }
        val feedUrl = findRssFeedUrl(show) ?: return null
        val xml = httpGet(feedUrl) ?: return null
        val (audio, links) = parseRssItem(xml, episode.title)
        for (link in links.take(3)) {
            val data = httpGet(link) ?: continue
            val cues = parseSpotifyTranscript(data, episode.durationMs, false)
            if (cues.isNotEmpty()) return TranscriptBundle(source = "Publisher RSS", cues = cues, audioUrl = audio)
        }
        return audio?.let { TranscriptBundle(source = "RSS Audio", audioUrl = it, hasUnverifiedSources = true) }
    }

    private fun fetchWhipscribe(episode: SpotifyPodcastEpisode): TranscriptBundle? {
        val show = episode.show ?: return null
        if (episode.releaseDate.length < 10) return null
        val s = slug(show.title, 80)
        val t = slug(episode.title, 80)
        if (s.isEmpty() || t.isEmpty()) return null
        val html = httpGet("https://podcasts.whipscribe.com/$s/$t") ?: return null
        if (!html.contains(episode.releaseDate.take(10))) return null
        val regex = Regex("""<p\b[^>]*\bdata-sec=["']([0-9]+(?:\.[0-9]+)?)["'][^>]*>\s*<a\b[^>]*>[^<]*</a>(.*?)</p>""", setOf(RegexOption.DOT_MATCHES_ALL))
        val rows = regex.findAll(html).mapNotNull { m ->
            val sec = m.groupValues[1].toDoubleOrNull() ?: return@mapNotNull null
            val txt = m.groupValues[2].replace(Regex("<[^>]*>"), "").replace("&#39;", "'").trim()
            if (txt.isEmpty()) null else sec to txt
        }.toList()
        if (rows.isEmpty()) return null
        val durS = if (episode.durationMs > 0) episode.durationMs / 1000.0 else rows.last().first + 5.0
        val cues = rows.mapIndexed { i, (start, txt) ->
            val end = rows.getOrNull(i + 1)?.first?.takeIf { it > start } ?: maxOf(durS, start + 1.0)
            PodcastPreviewCue(start, end, txt, startIsEstimated = false, endIsEstimated = true)
        }
        return TranscriptBundle(source = "Whipscribe", cues = cues)
    }

    private fun fetchPodScripts(episode: SpotifyPodcastEpisode): TranscriptBundle? {
        val show = episode.show ?: return null
        if (episode.releaseDate.length < 10) return null
        val s = slug(show.title, 200)
        val t = slug(episode.title, 300)
        if (s.isEmpty() || t.isEmpty()) return null
        val html = httpGet("https://podscripts.co/podcasts/$s/$t") ?: return null
        val start = html.indexOf("window.__EPISODE__ = ").takeIf { it >= 0 } ?: return null
        val end = html.indexOf("</script>", start).takeIf { it > start } ?: return null
        val raw = html.substring(start + "window.__EPISODE__ = ".length, end).trim().trimEnd(';')
        val root = runCatching { json.parseToJsonElement(raw).objOrNull }.getOrNull() ?: return null
        val rel = root["episode"]?.objOrNull?.get("release_date")?.primOrNull?.contentOrNull.orEmpty()
        if (!rel.startsWith(episode.releaseDate.take(10))) return null
        val cues = root["segments"]?.arrOrNull.orEmpty().mapNotNull { el ->
            val o = el.objOrNull ?: return@mapNotNull null
            val st = o["currTime"]?.primOrNull?.doubleOrNull ?: return@mapNotNull null
            val en = o["endTime"]?.primOrNull?.doubleOrNull ?: return@mapNotNull null
            val txt = o["text"]?.primOrNull?.contentOrNull?.trim().orEmpty()
            if (en > st && txt.isNotEmpty()) PodcastPreviewCue(st, en, txt, startIsEstimated = false, endIsEstimated = false) else null
        }
        if (cues.isEmpty()) return null
        val durS = episode.durationMs / 1000.0
        val exact = durS > 0 && abs(cues.last().end - durS) <= maxOf(2.0, durS * 0.015)
        return if (exact) TranscriptBundle(source = "PodScripts", cues = cues)
        else TranscriptBundle(source = "PodScripts", paragraphs = cues.map { it.text })
    }

    private fun findRssFeedUrl(show: SpotifyPodcastShow): String? {
        val enc = URLEncoder.encode(show.title, "UTF-8")
        val body = httpGet("https://itunes.apple.com/search?term=$enc&entity=podcast&limit=8") ?: return null
        val root = runCatching { json.parseToJsonElement(body).objOrNull }.getOrNull() ?: return null
        fun norm(s: String) = s.lowercase().filter { it.isLetterOrDigit() }
        val want = norm(show.title)
        return root["results"]?.arrOrNull.orEmpty().firstNotNullOfOrNull { el ->
            val o = el.objOrNull ?: return@firstNotNullOfOrNull null
            if (norm(o["collectionName"]?.primOrNull?.contentOrNull.orEmpty()) == want) {
                o["feedUrl"]?.primOrNull?.contentOrNull?.takeIf { it.startsWith("https://") }
            } else null
        }
    }

    private fun parseRssItem(xml: String, episodeTitle: String): Pair<String?, List<String>> {
        fun norm(s: String) = s.lowercase().filter { it.isLetterOrDigit() }
        val want = norm(episodeTitle)
        var inItem = false
        var matched = false
        var audio: String? = null
        val links = mutableListOf<String>()
        runCatching {
            val parser = XmlPullParserFactory.newInstance().apply { isNamespaceAware = true }.newPullParser()
            parser.setInput(StringReader(xml))
            var event = parser.eventType
            var tag = ""
            while (event != XmlPullParser.END_DOCUMENT) {
                when (event) {
                    XmlPullParser.START_TAG -> {
                        tag = parser.name
                        if (tag == "item") { inItem = true; matched = false; audio = null; links.clear() }
                        if (inItem && matched && tag == "enclosure") {
                            val type = parser.getAttributeValue(null, "type").orEmpty()
                            val url = parser.getAttributeValue(null, "url").orEmpty()
                            if (type.startsWith("audio/") && url.startsWith("https://")) audio = url
                        }
                        if (inItem && matched && tag == "transcript") {
                            val url = parser.getAttributeValue(null, "url").orEmpty()
                            if (url.startsWith("https://")) links.add(url)
                        }
                    }
                    XmlPullParser.TEXT -> if (inItem && tag == "title" && norm(parser.text.orEmpty()) == want) matched = true
                    XmlPullParser.END_TAG -> {
                        if (parser.name == "item") {
                            if (matched && (audio != null || links.isNotEmpty())) return audio to links
                            inItem = false
                        }
                        tag = ""
                    }
                }
                event = parser.next()
            }
        }
        return null to emptyList()
    }

    suspend fun fetchCloudPodcastOffset(episodeId: String): Pair<Double, Double>? = withContext(Dispatchers.IO) {
        if (episodeId.isBlank()) return@withContext null
        val encoded = java.net.URLEncoder.encode(episodeId, "UTF-8").replace("+", "%20")
        val req = Request.Builder()
            .url("${LyricsEngine.WORKER_BASE_URL}/podcast/offset/$encoded")
            .header("User-Agent", "Spotube/Android")
            .build()
        runCatching {
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@use null
                val raw = resp.body?.string() ?: return@use null
                val root = json.parseToJsonElement(raw).objOrNull ?: return@use null
                val off = root["offsetSec"]?.primOrNull?.contentOrNull?.toDoubleOrNull() ?: return@use null
                if (!off.isFinite()) return@use null
                val pos = root["positionSec"]?.primOrNull?.contentOrNull?.toDoubleOrNull() ?: 0.0
                off to pos
            }
        }.getOrNull()
    }

    suspend fun saveCloudPodcastOffset(episodeId: String, offsetSec: Double, positionSec: Double): Boolean = withContext(Dispatchers.IO) {
        if (episodeId.isBlank() || !offsetSec.isFinite() || kotlin.math.abs(offsetSec) > 1800.0) return@withContext false
        val encoded = java.net.URLEncoder.encode(episodeId, "UTF-8").replace("+", "%20")
        val body = """{"offsetSec":$offsetSec,"positionSec":$positionSec}"""
        val req = Request.Builder()
            .url("${LyricsEngine.WORKER_BASE_URL}/podcast/offset/$encoded")
            .post(okhttp3.RequestBody.create(null, body.toByteArray(Charsets.UTF_8)))
            .header("Content-Type", "application/json; charset=utf-8")
            .header("User-Agent", "Spotube/Android")
            .build()
        runCatching {
            http.newCall(req).execute().use { it.isSuccessful }
        }.getOrDefault(false)
    }

    private fun httpGet(url: String): String? = runCatching {
        val req = Request.Builder().url(url).header("User-Agent", "Mozilla/5.0").build()
        http.newCall(req).execute().use { r -> if (r.isSuccessful) r.body?.string() else null }
    }.getOrNull()

    private fun collectUrls(el: JsonElement, out: MutableList<String>) {
        when (el) {
            is JsonArray -> el.forEach { collectUrls(it, out) }
            is JsonObject -> el.values.forEach { collectUrls(it, out) }
            else -> el.primOrNull?.contentOrNull?.takeIf {
                it.startsWith("https://") && (it.contains("transcript") || it.endsWith(".vtt") || it.endsWith(".srt") || it.contains("spotifycdn.com"))
            }?.let { if (it !in out) out.add(it) }
        }
    }

    companion object {
        fun slug(name: String, limit: Int): String {
            val folded = Normalizer.normalize(name.lowercase().replace('đ', 'd'), Normalizer.Form.NFD)
                .replace(Regex("\\p{Mn}+"), "")
            val out = StringBuilder()
            for (word in folded.split(Regex("[^a-z0-9]+")).filter { it.isNotEmpty() }) {
                val next = if (out.isEmpty()) word else "$out-$word"
                if (next.length > limit) break
                out.clear().append(next)
            }
            return out.toString()
        }

        private fun parseTimeSec(raw: String): Double? {
            val parts = raw.trim().replace(',', '.').split(':')
            val sec = when (parts.size) {
                1 -> parts[0].toDoubleOrNull()
                2 -> parts[0].toDoubleOrNull()?.times(60)?.plus(parts[1].toDoubleOrNull() ?: return null)
                3 -> parts[0].toDoubleOrNull()?.times(3600)
                    ?.plus((parts[1].toDoubleOrNull() ?: return null) * 60)
                    ?.plus(parts[2].toDoubleOrNull() ?: return null)
                else -> null
            }
            return sec?.takeIf { it.isFinite() && it >= 0.0 }
        }

        fun parseVttOrSrt(raw: String, durationMs: Long = 0L, markEstimated: Boolean = false): List<PodcastPreviewCue> {
            val out = mutableListOf<PodcastPreviewCue>()
            val norm = raw.replace("\r\n", "\n").replace('\r', '\n')
            for (block in norm.split("\n\n")) {
                val lines = block.lines().map { it.trim() }.filter { it.isNotEmpty() }
                val idx = lines.indexOfFirst { "-->" in it }
                if (idx < 0) continue
                val parts = lines[idx].split("-->")
                if (parts.size != 2) continue
                val start = parseTimeSec(parts[0]) ?: continue
                val end = parseTimeSec(parts[1].split(Regex("\\s+")).firstOrNull().orEmpty()) ?: continue
                if (end <= start) continue
                val text = lines.drop(idx + 1).joinToString(" ").replace(Regex("<[^>]*>"), "").trim()
                if (text.isNotEmpty()) {
                    out.add(PodcastPreviewCue(start, end, text, startIsEstimated = if (markEstimated) false else null, endIsEstimated = if (markEstimated) false else null))
                }
            }
            if (durationMs > 0 && out.isNotEmpty()) {
                val durS = durationMs / 1000.0
                val last = out.last()
                if (last.end > durS + 30.0) out[out.lastIndex] = last.copy(end = durS)
            }
            return out
        }

        fun parseSpotifyTranscript(raw: String, durationMs: Long = 0L, markEstimated: Boolean = false): List<PodcastPreviewCue> {
            val j = Json { ignoreUnknownKeys = true; isLenient = true }
            val root = runCatching { j.parseToJsonElement(raw).objOrNull }.getOrNull()
            if (root != null) {
                val payload = root["data"]?.objOrNull ?: root
                val obj = payload["transcript"]?.objOrNull ?: payload
                val cues = obj["segments"]?.arrOrNull.orEmpty().mapNotNull { el ->
                    val s = el.objOrNull ?: return@mapNotNull null
                    val start = (s["startMs"] ?: s["startTimeMs"] ?: s["start_ms"])?.primOrNull?.doubleOrNull?.div(1000.0)
                        ?: (s["startTime"] ?: s["start"])?.primOrNull?.doubleOrNull ?: return@mapNotNull null
                    val end = (s["endMs"] ?: s["endTimeMs"] ?: s["end_ms"])?.primOrNull?.doubleOrNull?.div(1000.0)
                        ?: (s["endTime"] ?: s["end"])?.primOrNull?.doubleOrNull
                    val body = (s["body"] ?: s["text"])?.primOrNull?.contentOrNull?.trim().orEmpty()
                    if (body.isEmpty() || !start.isFinite() || start < 0) null
                    else PodcastPreviewCue(start, end?.takeIf { it > start } ?: (start + 3.0), body,
                        startIsEstimated = if (markEstimated) false else null,
                        endIsEstimated = if (markEstimated) (end == null) else null)
                }
                if (cues.isNotEmpty()) return cues
                val sections = obj["section"]?.arrOrNull.orEmpty() + obj["sections"]?.arrOrNull.orEmpty()
                val rows = sections.mapNotNull { element ->
                    val section = element.objOrNull ?: return@mapNotNull null
                    val text = section["text"]?.objOrNull
                    val sentence = (text?.get("sentence") ?: section["sentence"])?.objOrNull
                    fun millis(o: JsonObject?, key: String) =
                        (o?.get(key + "Ms") ?: o?.get(key + "TimeMs") ?: o?.get(key + "_ms"))
                            ?.primOrNull?.doubleOrNull?.takeIf { it.isFinite() && it >= 0 }?.div(1000)
                    val start = millis(sentence, "start")?.takeIf { it > 0 } ?: millis(section, "start")
                        ?: millis(sentence, "start") ?: return@mapNotNull null
                    val end = millis(sentence, "end") ?: millis(section, "end")
                    val line = (sentence?.get("text") ?: text?.get("text") ?: section["text"]?.primOrNull
                        ?: section["title"]?.objOrNull?.get("text") ?: section["fallback"]?.objOrNull?.get("text"))
                        ?.primOrNull?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
                    Triple(start, end, line)
                }.sortedBy { it.first }
                return rows.mapIndexed { index, (start, end, line) ->
                    val stop = end?.takeIf { it > start } ?: rows.getOrNull(index + 1)?.first?.takeIf { it > start }
                        ?: (durationMs / 1000.0).takeIf { it > start } ?: (start + 3.5)
                    PodcastPreviewCue(start, stop, line, startIsEstimated = if (markEstimated) false else null,
                        endIsEstimated = if (markEstimated) end == null else null)
                }
            }
            if ("-->" in raw) return parseVttOrSrt(raw, durationMs, markEstimated)
            return emptyList()
        }

        fun coverage(cues: List<PodcastPreviewCue>, durationMs: Long): Double {
            if (cues.isEmpty() || durationMs <= 0) return 0.0
            val dur = durationMs / 1000.0
            val sum = cues.sumOf {
                val cap = maxOf(5.0, it.text.split(Regex("\\s+")).size * 1.3)
                (it.end - it.start).coerceIn(0.0, cap)
            }
            return (sum / dur).coerceIn(0.0, 1.0)
        }

        fun needsRecovery(cues: List<PodcastPreviewCue>, durationMs: Long): Boolean {
            if (cues.isEmpty()) return true
            if (durationMs <= 0) return false
            val dur = durationMs / 1000.0
            if (cues.first().start >= 15.0 || dur - cues.last().end >= 15.0) return true
            if (cues.zipWithNext().any { (a, b) -> b.start - a.end >= 8.0 }) return true
            return coverage(cues, durationMs) < 0.80
        }

        fun chooseBetter(orig: List<PodcastPreviewCue>, alt: List<PodcastPreviewCue>, durationMs: Long): Boolean {
            if (alt.isEmpty()) return false
            if (orig.isEmpty()) return true
            val co = coverage(orig, durationMs)
            val ca = coverage(alt, durationMs)
            return ca > co + 0.15 || (alt.size > orig.size && ca >= co)
        }

        private fun sanitizeCsvCell(raw: String): String {
            val cleaned = raw.replace('\r', ' ').replace('\n', ' ')
            val safe = if (cleaned.firstOrNull() in listOf('=', '+', '-', '@', '\t')) "'$cleaned" else cleaned
            return "\"${safe.replace("\"", "\"\"")}\""
        }

        fun exportAuditCsv(rows: List<AuditRow>): String {
            val sb = StringBuilder("episode_id,title,status,full_kind,full_source,full_first_ms,full_last_ms,duration_ms,gap_count,detail\n")
            for (r in rows) {
                sb.append(listOf(
                    r.episodeId, r.title, r.status, r.full.kind, r.full.source,
                    r.full.firstMs?.toString().orEmpty(), r.full.lastMs?.toString().orEmpty(),
                    r.full.durationMs?.toString().orEmpty(), r.full.gapCount.toString(), r.full.detail
                ).joinToString(",") { sanitizeCsvCell(it) }).append('\n')
            }
            return sb.toString()
        }

        fun auditObservation(bundle: TranscriptBundle, durationMs: Long): AuditObservation {
            if (bundle.cues.isEmpty()) {
                return if (bundle.paragraphs.isNotEmpty()) {
                    AuditObservation("present", bundle.source, durationMs = durationMs.takeIf { it > 0 }, detail = "Nguồn có văn bản, không có mốc thời gian")
                } else {
                    AuditObservation(if (bundle.hasUnverifiedSources) "unavailable" else "absent", durationMs = durationMs.takeIf { it > 0 }, detail = "Không có lời ở nguồn đã kiểm")
                }
            }
            var gaps = 0
            var end = 0.0
            for (c in bundle.cues) {
                if (c.start > end + 8.0) gaps++
                end = maxOf(end, c.end)
            }
            val durS = durationMs / 1000.0
            if (durationMs > 0 && durS - end > 15.0) gaps++
            val suspect = durationMs > 0 && coverage(bundle.cues, durationMs) < 0.70
            return AuditObservation(
                kind = if (suspect) "suspect" else "present",
                source = bundle.source,
                firstMs = (bundle.cues.first().start * 1000.0).toLong(),
                lastMs = (bundle.cues.last().end * 1000.0).toLong(),
                durationMs = durationMs.takeIf { it > 0 },
                gapCount = gaps,
                detail = if (suspect) "Nghi thiếu đoạn" else "Có lời đầy đủ"
            )
        }
    }
}

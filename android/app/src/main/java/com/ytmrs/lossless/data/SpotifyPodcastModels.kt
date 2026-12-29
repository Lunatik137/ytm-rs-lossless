package com.ytmrs.lossless.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.longOrNull
import java.util.UUID

@Serializable
data class SpotifyPodcastShow(
    val id: String,
    val title: String,
    val publisher: String,
    val artwork: String? = null,
    val description: String = "",
    val totalEpisodes: Int? = null,
    val rating: Double? = null,
    val ratingCount: Int? = null,
    val category: String? = null,
    val followerCount: Int? = null
) {
    val url: String get() = "https://open.spotify.com/show/$id"
    val librarySubtitle: String
        get() = publisher.trim().let { if (it.isEmpty()) "Podcast" else "Podcast · $it" }
}

@Serializable
data class SpotifyPodcastEpisode(
    val id: String,
    val title: String,
    val description: String = "",
    val artwork: String? = null,
    val durationMs: Long = 0L,
    val releaseDate: String = "",
    val explicit: Boolean = false,
    val show: SpotifyPodcastShow? = null,
    val previewURL: String? = null,
    val videoArtwork: String? = null,
    val videoPreview: Boolean = false,
    val videoAvailable: Boolean? = null,
    val audioPreviewURL: String? = null
) {
    val hasVideo: Boolean get() = videoPreview || videoAvailable == true
    val shortVideoURL: String? get() = if (videoPreview) previewURL else null
    val url: String get() = "https://open.spotify.com/episode/$id"
    val embedURL: String get() = "https://open.spotify.com/embed/episode/$id"
    val videoEmbedURL: String get() = "https://open.spotify.com/embed/episode/$id/video"

    fun portableCopy(): SpotifyPodcastEpisode? {
        if (spotifyEntityId(id, "episode") != id) return null
        if (show != null && spotifyEntityId(show.id, "show") != show.id) return null
        return copy(previewURL = null, audioPreviewURL = null, videoPreview = false)
    }

    fun toTrackItem(): TrackItem = TrackItem(
        id = "sp_ep:$id",
        title = title,
        artist = show?.title ?: "Podcast",
        album = show?.title,
        thumb = artwork ?: show?.artwork,
        durationSec = (durationMs / 1000L).toInt().takeIf { it > 0 },
        explicit = explicit,
        spotify = true,
        youtubeVideoOnly = hasVideo
    )
}

@Serializable
data class SpotifyPodcastSection(
    val id: String,
    val title: String,
    val episodeIds: List<String> = emptyList()
)

@Serializable
data class SpotifyPodcastFeed(
    val shows: List<SpotifyPodcastShow> = emptyList(),
    val episodes: List<SpotifyPodcastEpisode> = emptyList(),
    val fromHome: Boolean = false,
    val recentEpisodes: List<SpotifyPodcastEpisode> = emptyList(),
    val sections: List<SpotifyPodcastSection> = emptyList()
) {
    val accountHistory: List<SpotifyPodcastEpisode>
        get() {
            val byId = episodes.associateBy { it.id }
            return sections.filter { it.title.trim().lowercase() in setOf("recently played", "nghe gần đây", "đã nghe gần đây", "đã phát gần đây") }
                .flatMap { it.episodeIds }.distinct().mapNotNull { byId[it] }.take(8)
        }

    val videos: List<SpotifyPodcastEpisode> get() = episodes.filter { it.hasVideo }

    val recommendedShorts: List<SpotifyPodcastEpisode>
        get() {
            val vids = videos
            val seen = HashSet<String>()
            if (fromHome) {
                val byId = vids.associateBy { it.id }
                val ordered = sections.flatMap { it.episodeIds }.mapNotNull { byId[it] }.filter { seen.add(it.id) }
                if (ordered.isNotEmpty()) return ordered
            }
            return vids.filter { seen.add(it.id) }
        }

    companion object {
        fun interleave(episodes: List<SpotifyPodcastEpisode>): List<SpotifyPodcastEpisode> {
            val seen = HashSet<String>()
            val unique = episodes.filter { seen.add(it.id) }
            val video = unique.filter { it.hasVideo }
            val audio = unique.filter { !it.hasVideo }
            val out = ArrayList<SpotifyPodcastEpisode>(unique.size)
            for (i in 0 until maxOf(video.size, audio.size)) {
                if (i < video.size) out.add(video[i])
                if (i < audio.size) out.add(audio[i])
            }
            return out
        }
    }
}

@Serializable
data class TranscriptWord(
    val startMs: Long = 0L,
    val durMs: Long = 0L,
    val text: String = ""
)

@Serializable
data class PodcastPreviewCue(
    val start: Double,
    val end: Double,
    val text: String,
    val timedWords: List<TranscriptWord> = emptyList(),
    val startIsEstimated: Boolean? = null,
    val endIsEstimated: Boolean? = null
) {
    fun spokenCount(time: Double, wordCount: Int): Int {
        if (wordCount <= 0 || !time.isFinite() || time < start || end <= start) return 0
        if (timedWords.size == wordCount) {
            return timedWords.takeWhile { it.startMs <= time * 1000.0 }.size
        }
        val progress = ((time - start) / (end - start)).coerceIn(0.0, 1.0)
        return (1 + (progress * wordCount).toInt()).coerceAtMost(wordCount)
    }

    fun slidingWindow(time: Double): Pair<String, String> {
        val words = text.split(Regex("\\s+")).filter { it.isNotEmpty() }
        if (words.isEmpty()) return "" to ""
        val spoken = spokenCount(time, words.size)
        val startIdx = (spoken - 3).coerceAtLeast(0).coerceAtMost((words.size - 6).coerceAtLeast(0))
        val endIdx = (startIdx + 6).coerceAtMost(words.size)
        val doneEnd = spoken.coerceIn(startIdx, endIdx)
        return words.subList(startIdx, doneEnd).joinToString(" ") to
            words.subList(doneEnd, endIdx).joinToString(" ")
    }

    companion object {
        fun previewAt(time: Double, cues: List<PodcastPreviewCue>): PodcastPreviewCue? {
            val first = cues.firstOrNull()
            if (first != null && time >= 0.0 && time < first.start && first.start <= 0.5) return first
            return activeAt(time, cues)
        }

        fun activeAt(time: Double, cues: List<PodcastPreviewCue>): PodcastPreviewCue? =
            cues.lastOrNull { it.start <= time && time < it.end }
    }
}

@Serializable
data class PodcastClipRange(
    val start: Int,
    val end: Int
) {
    fun trimmedStart(time: Int): PodcastClipRange =
        copy(start = time.coerceIn(0, (end - 1).coerceAtLeast(0)))

    fun trimmedEnd(time: Int, duration: Int): PodcastClipRange =
        copy(end = time.coerceIn(start + 1, duration.coerceAtLeast(start + 1)))

    companion object {
        fun initial(position: Int, duration: Int): PodcastClipRange {
            val dur = duration.coerceAtLeast(1)
            val s = position.coerceIn(0, (dur - 15).coerceAtLeast(0))
            return PodcastClipRange(start = s, end = (s + 15).coerceAtMost(dur))
        }
    }
}

@Serializable
data class SavedPodcastClip(
    val id: String = UUID.randomUUID().toString().uppercase(),
    val episodeId: String,
    val isPreview: Boolean = false,
    val range: PodcastClipRange
)

@Serializable
data class SpotifyPodcastListeningEntry(
    val playedAtMs: Long,
    val episode: SpotifyPodcastEpisode,
    val positionMs: Long,
    val durationMs: Long
) {
    val resumePositionMs: Long
        get() = if (durationMs > 0L && durationMs - positionMs > 1_500L) positionMs.coerceAtLeast(0L) else 0L
}

@Serializable
data class PodcastPlaybackBookmark(
    val episodeId: String,
    val audioOnly: Boolean
)

class PodcastPlaybackQueue(
    current: SpotifyPodcastEpisode? = null,
    playlist: List<SpotifyPodcastEpisode>? = null
) {
    val startsInAudioMode: Boolean = playlist != null
    val upcoming: MutableList<SpotifyPodcastEpisode> = mutableListOf()
    var current: SpotifyPodcastEpisode? = current
        private set
    private val previous: MutableList<SpotifyPodcastEpisode> = mutableListOf()
    private val excluded: MutableSet<String> = mutableSetOf()

    init {
        if (current != null) {
            excluded.add(current.id)
            if (playlist != null) {
                val start = playlist.indexOfFirst { it.id == current.id }.let { if (it >= 0) it + 1 else 0 }
                append(playlist.drop(start) + playlist.take(start), videoSession = false)
            }
        }
    }

    fun append(episodes: List<SpotifyPodcastEpisode>, videoSession: Boolean) {
        for (ep in episodes) {
            if (videoSession && !ep.hasVideo && ep.videoAvailable != null) continue
            if (excluded.add(ep.id)) upcoming.add(ep)
        }
    }

    fun enqueue(episode: SpotifyPodcastEpisode) {
        if (current?.id == episode.id || upcoming.any { it.id == episode.id }) return
        excluded.add(episode.id)
        upcoming.add(episode)
    }

    fun move(from: Int, to: Int) {
        if (from == to || from !in upcoming.indices || to !in upcoming.indices) return
        upcoming.add(to, upcoming.removeAt(from))
    }

    fun take(id: String): SpotifyPodcastEpisode? {
        val idx = upcoming.indexOfFirst { it.id == id }
        if (idx < 0) return null
        current?.let { previous.add(it) }
        val next = upcoming.removeAt(idx)
        current = next
        return next
    }

    fun goBack(): SpotifyPodcastEpisode? {
        val prior = previous.removeLastOrNull() ?: return null
        current?.let { upcoming.add(0, it) }
        current = prior
        return prior
    }
}

sealed interface MixedPlaylistItem {
    val key: String
    val title: String
    val subtitle: String
    val artwork: String?

    data class Music(val track: TrackItem) : MixedPlaylistItem {
        override val key: String get() = "tr:${track.id}"
        override val title: String get() = track.title
        override val subtitle: String get() = track.artist
        override val artwork: String? get() = track.thumb
    }

    data class Podcast(val episode: SpotifyPodcastEpisode) : MixedPlaylistItem {
        override val key: String get() = "ep:${episode.id}"
        override val title: String get() = episode.title
        override val subtitle: String get() = episode.show?.title ?: "Podcast"
        override val artwork: String? get() = episode.artwork ?: episode.show?.artwork
    }
}

class MixedPlaylistQueue(
    val playlistId: String,
    val playlistTitle: String,
    items: List<MixedPlaylistItem>,
    startIndex: Int = 0
) {
    val original: List<MixedPlaylistItem> = items.toList()
    val rows: MutableList<MixedPlaylistItem> = items.toMutableList()
    var index: Int = startIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0))
    var shuffled: Boolean = false
        private set

    val current: MixedPlaylistItem? get() = rows.getOrNull(index)

    fun setShuffle(enable: Boolean) {
        if (shuffled == enable || rows.size <= 1) {
            shuffled = enable
            return
        }
        val curKey = current?.key
        if (enable) {
            val tail = rows.subList(index + 1, rows.size)
            tail.shuffle()
        } else {
            rows.clear()
            rows.addAll(original)
            if (curKey != null) {
                val idx = rows.indexOfFirst { it.key == curKey }
                if (idx >= 0) index = idx
            }
        }
        shuffled = enable
    }

    fun move(from: Int, to: Int) {
        if (from == to || from !in rows.indices || to !in rows.indices) return
        rows.add(to, rows.removeAt(from))
        index = when {
            index == from -> to
            from < index && to >= index -> index - 1
            from > index && to <= index -> index + 1
            else -> index
        }
    }
}

data class PodcastVideoManifest(
    val heights: List<Int> = emptyList(),
    val subtitles: Map<String, String> = emptyMap()
) {
    companion object {
        fun qualityLabel(height: Int): String = when (height) {
            0 -> "Tự động"
            1440 -> "1440p · 2K"
            2160 -> "2160p · 4K"
            else -> "${height}p"
        }

        fun validated(heights: List<Int>, subtitles: Map<String, String>): PodcastVideoManifest {
            val hs = heights.filter { it in 96..8640 }.distinct().sortedDescending()
            val subs = subtitles.filter { (code, url) ->
                code.matches(Regex("[a-zA-Z]{2,3}(-[a-zA-Z0-9]{1,8})*")) &&
                    url.startsWith("https://subtitles.spotifycdn.com/subtitles/") &&
                    (url.endsWith(".vtt") || url.endsWith(".webvtt"))
            }
            return PodcastVideoManifest(hs, subs)
        }
    }
}

class PodcastHls private constructor(
    val audio: Rendition,
    val video: List<Rendition>,
    val durationMs: Long,
    private val segmentSeconds: Int,
    private val initialization: String,
    private val segment: String
) {
    data class Rendition(
        val id: Int,
        val codec: String,
        val bandwidth: Long,
        val width: Int,
        val height: Int
    )

    fun playlist(name: String): String? {
        val sb = StringBuilder("#EXTM3U\n#EXT-X-VERSION:7\n")
        if (name == "master.m3u8") {
            sb.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n")
            for (v in video) {
                sb.append("#EXT-X-STREAM-INF:BANDWIDTH=${v.bandwidth + audio.bandwidth},RESOLUTION=${v.width}x${v.height},CODECS=\"${v.codec},${audio.codec}\",AUDIO=\"main\"\nvideo-${v.id}.m3u8\n")
            }
            return sb.toString()
        }
        val track = if (name == "audio.m3u8") audio else video.firstOrNull { name == "video-${it.id}.m3u8" } ?: return null
        val initUrl = initialization.replace("{{profile_id}}", track.id.toString())
        val tmpl = segment.replace("{{profile_id}}", track.id.toString())
        sb.append("#EXT-X-TARGETDURATION:$segmentSeconds\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"$initUrl\"\n")
        val step = segmentSeconds * 1000L
        var ms = 0L
        while (ms < durationMs) {
            val url = tmpl.replace("{{segment_timestamp}}", (ms / 1000L).toString())
            val dur = minOf(step, durationMs - ms) / 1000.0
            sb.append("#EXTINF:${"%.3f".format(java.util.Locale.US, dur)},\n$url\n")
            ms += step
        }
        sb.append("#EXT-X-ENDLIST\n")
        return sb.toString()
    }

    companion object {
        fun fromManifest(manifest: JsonObject, height: Int, expectedMs: Long): PodcastHls? {
            val periods = manifest["contents"]?.arrOrNull ?: return null
            if (periods.size != 1) return null
            val period = periods[0].objOrNull ?: return null
            if ((period["encryption_infos"]?.arrOrNull ?: return null).isNotEmpty()) return null
            if (period["start_time_millis"]?.primOrNull?.longOrNull != 0L) return null
            val end = period["end_time_millis"]?.primOrNull?.longOrNull ?: return null
            if (end !in 1000L..86_400_000L || (expectedMs > 0 && kotlin.math.abs(expectedMs - end) > 5000)) return null
            val segLen = period["segment_length"]?.primOrNull?.longOrNull?.toInt() ?: return null
            if (segLen !in 1..30 || end / (segLen * 1000L) > 24_000L) return null
            val base = manifest["base_urls"]?.arrOrNull
                ?.mapNotNull { it.primOrNull?.contentOrNull }
                ?.firstOrNull { it.startsWith("https://video-") && it.endsWith(".scdn.co/segments/") } ?: return null
            val initPath = manifest["initialization_template"]?.primOrNull?.contentOrNull ?: return null
            val segPath = manifest["segment_template"]?.primOrNull?.contentOrNull ?: return null
            if (!segPath.contains("{{segment_timestamp}}")) return null
            for (p in listOf(initPath, segPath)) {
                if (p.length >= 4096 || !p.startsWith("v1/") || !p.contains("{{profile_id}}") || p.contains("..") || p.contains('"')) return null
            }
            var audio: Rendition? = null
            val videos = mutableListOf<Rendition>()
            for (el in period["profiles"]?.arrOrNull.orEmpty()) {
                val p = el.objOrNull ?: continue
                if (p["file_type"]?.primOrNull?.contentOrNull != "mp4") continue
                val id = p["id"]?.primOrNull?.longOrNull?.toInt() ?: continue
                val rate = p["max_bitrate"]?.primOrNull?.longOrNull ?: continue
                if (id < 0 || rate !in 1L..500_000_000L) continue
                if (p["audio_codec"]?.primOrNull?.contentOrNull == "mp4a.40.2") {
                    audio = Rendition(id, "mp4a.40.2", rate, 0, 0)
                } else {
                    val codec = p["video_codec"]?.primOrNull?.contentOrNull ?: continue
                    val w = p["video_width"]?.primOrNull?.longOrNull?.toInt() ?: continue
                    val h = p["video_height"]?.primOrNull?.longOrNull?.toInt() ?: continue
                    if (codec.matches(Regex("^avc1\\.[0-9a-fA-F]{6}$")) && w in 96..16384 && h in 96..8640 && (height == 0 || height == h)) {
                        videos.add(Rendition(id, codec, rate, w, h))
                    }
                }
            }
            if (audio == null || videos.isEmpty()) return null
            return PodcastHls(
                audio = audio,
                video = videos.sortedBy { it.bandwidth },
                durationMs = end,
                segmentSeconds = segLen,
                initialization = base + initPath.replace("{{file_type}}", "mp4"),
                segment = base + segPath.replace("{{file_type}}", "mp4")
            )
        }
    }
}

object SpotifyPodcastPayload {
    private fun pickLargestImage(obj: JsonObject): String? {
        val sources = mutableListOf<Pair<Long, String>>()
        fun collect(arr: JsonArray?) {
            arr?.forEach { el ->
                val o = el.objOrNull ?: return@forEach
                val u = o["url"]?.primOrNull?.contentOrNull?.takeIf { it.isNotBlank() } ?: return@forEach
                val w = o["width"]?.primOrNull?.longOrNull ?: 0L
                sources.add(w to u)
            }
        }
        collect(obj["images"]?.arrOrNull)
        collect(obj["coverArt"]?.objOrNull?.get("sources")?.arrOrNull)
        return sources.maxByOrNull { it.first }?.second
    }

    fun show(raw: JsonObject, uriOverride: String? = null): SpotifyPodcastShow? {
        val data = raw["data"]?.objOrNull ?: raw
        val tn = (data["type"] ?: data["__typename"])?.primOrNull?.contentOrNull?.lowercase()
        if (tn != null && !tn.contains("show") && !tn.contains("podcast")) return null
        val idSrc = uriOverride
            ?: raw["_uri"]?.primOrNull?.contentOrNull
            ?: raw["uri"]?.primOrNull?.contentOrNull
            ?: data["uri"]?.primOrNull?.contentOrNull
            ?: data["id"]?.primOrNull?.contentOrNull ?: return null
        val id = spotifyEntityId(idSrc, "show") ?: return null
        val title = data["name"]?.primOrNull?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val publisher = data["publisher"]?.objOrNull?.get("name")?.primOrNull?.contentOrNull
            ?: data["publisher"]?.primOrNull?.contentOrNull ?: ""
        val desc = (data["description"] ?: data["htmlDescriptionPlain"])?.primOrNull?.contentOrNull.orEmpty().trim()
        val total = data["total_episodes"]?.primOrNull?.longOrNull?.toInt()
            ?: data["episodesV2"]?.objOrNull?.get("totalCount")?.primOrNull?.longOrNull?.toInt()
            ?: data["pages"]?.objOrNull?.get("totalCount")?.primOrNull?.longOrNull?.toInt()
        val avgRating = data["rating"]?.objOrNull?.get("averageRating")?.objOrNull
        val rating = avgRating?.get("average")?.primOrNull?.doubleOrNull
        val ratingCount = avgRating?.get("totalRatings")?.primOrNull?.longOrNull?.toInt()
        val category = data["topics"]?.objOrNull?.get("items")?.arrOrNull?.firstOrNull()?.objOrNull?.get("title")?.primOrNull?.contentOrNull
        val followers = (data["followerCount"]?.primOrNull?.longOrNull
            ?: data["followers"]?.objOrNull?.get("total")?.primOrNull?.longOrNull)?.toInt()?.takeIf { it >= 0 }
        return SpotifyPodcastShow(
            id = id,
            title = title,
            publisher = publisher.trim(),
            artwork = pickLargestImage(data),
            description = desc,
            totalEpisodes = total,
            rating = rating,
            ratingCount = ratingCount,
            category = category,
            followerCount = followers
        )
    }

    private fun previewUrl(node: kotlinx.serialization.json.JsonElement?): String? {
        if (node == null) return null
        val s = node.primOrNull?.contentOrNull ?: node.objOrNull?.get("url")?.primOrNull?.contentOrNull ?: return null
        return s.trim().takeIf { it.startsWith("https://") }
    }

    fun episode(raw: JsonObject, uriOverride: String? = null, fallbackShow: SpotifyPodcastShow? = null): SpotifyPodcastEpisode? {
        val data = raw["data"]?.objOrNull ?: raw
        val tn = (data["type"] ?: data["__typename"])?.primOrNull?.contentOrNull?.lowercase()
        if (tn != null && !tn.contains("episode")) return null
        val idSrc = uriOverride
            ?: raw["_uri"]?.primOrNull?.contentOrNull
            ?: raw["uri"]?.primOrNull?.contentOrNull
            ?: data["uri"]?.primOrNull?.contentOrNull
            ?: data["id"]?.primOrNull?.contentOrNull ?: return null
        val id = spotifyEntityId(idSrc, "episode") ?: return null
        val title = data["name"]?.primOrNull?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val showObj = data["showOrAudiobook"]?.objOrNull ?: data["show"]?.objOrNull ?: data["podcastV2"]?.objOrNull
        val show = showObj?.let { show(it) } ?: fallbackShow
        val releaseDate = (data["release_date"]?.primOrNull?.contentOrNull
            ?: data["releaseDate"]?.objOrNull?.get("isoString")?.primOrNull?.contentOrNull)
            ?.take(10).orEmpty()
        val durationMs = data["duration_ms"]?.primOrNull?.longOrNull
            ?: data["duration"]?.objOrNull?.get("totalMilliseconds")?.primOrNull?.longOrNull ?: 0L
        val explicit = data["explicit"]?.primOrNull?.booleanOrNull ?: (
            data["contentRating"]?.objOrNull?.get("label")?.primOrNull?.contentOrNull == "EXPLICIT" ||
                data["contentRatingsV2"]?.objOrNull?.get("labels")?.arrOrNull?.any { it.primOrNull?.contentOrNull == "EXPLICIT" } == true
            )
        val videoPrev = previewUrl(data["preview"]?.objOrNull?.get("video"))
            ?: previewUrl(data["videoPreview"])
            ?: previewUrl(data["mediaPreview"]?.objOrNull?.get("video"))
            ?: previewUrl(data["video_preview_url"])
        val audioPrev = previewUrl(data["preview"]?.objOrNull?.get("audio"))
            ?: previewUrl(data["audio_preview_url"])
            ?: previewUrl(data["audioPreview"])
            ?: previewUrl(data["mediaPreview"]?.objOrNull?.get("audio"))
        val videoArt = data["videoPreviewThumbnail"]?.objOrNull?.get("imagePreview")?.objOrNull
            ?.get("data")?.objOrNull?.get("sources")?.arrOrNull?.lastOrNull()?.objOrNull
            ?.get("url")?.primOrNull?.contentOrNull
        val videoAvailable = data["mediaTypes"]?.arrOrNull?.any { it.primOrNull?.contentOrNull == "VIDEO" }
        val hasVideoPrev = videoPrev != null
        return SpotifyPodcastEpisode(
            id = id,
            title = title,
            description = (data["description"] ?: data["htmlDescriptionPlain"])?.primOrNull?.contentOrNull.orEmpty().trim(),
            artwork = pickLargestImage(data) ?: show?.artwork,
            durationMs = durationMs,
            releaseDate = releaseDate,
            explicit = explicit,
            show = show,
            previewURL = videoPrev ?: audioPrev,
            videoArtwork = videoArt,
            videoPreview = hasVideoPrev,
            videoAvailable = videoAvailable,
            audioPreviewURL = if (hasVideoPrev) audioPrev else null
        )
    }

    fun home(response: JsonObject): SpotifyPodcastFeed {
        val shows = mutableListOf<SpotifyPodcastShow>()
        val episodes = mutableListOf<SpotifyPodcastEpisode>()
        val sections = mutableListOf<SpotifyPodcastSection>()
        val showIds = HashSet<String>()
        val epIds = HashSet<String>()
        val secs = response["data"]?.objOrNull?.get("home")?.objOrNull
            ?.get("sectionContainer")?.objOrNull?.get("sections")?.objOrNull?.get("items")?.arrOrNull.orEmpty()
        secs.forEachIndexed { idx, el ->
            val sec = el.objOrNull ?: return@forEachIndexed
            val title = (sec["data"]?.objOrNull?.get("title")?.objOrNull?.get("transformedLabel")
                ?: sec["data"]?.objOrNull?.get("title")?.objOrNull?.get("text"))?.primOrNull?.contentOrNull?.trim() ?: "Podcast"
            val secEps = mutableListOf<String>()
            sec["sectionItems"]?.objOrNull?.get("items")?.arrOrNull.orEmpty().forEach { itemEl ->
                val item = itemEl.objOrNull ?: return@forEach
                val content = item["content"]?.objOrNull ?: item
                val uri = item["uri"]?.primOrNull?.contentOrNull ?: content["uri"]?.primOrNull?.contentOrNull
                val ep = episode(content, uri)
                if (ep != null) {
                    secEps.add(ep.id)
                    ep.show?.let { if (showIds.add(it.id)) shows.add(it) }
                    if (epIds.add(ep.id)) episodes.add(ep)
                } else {
                    show(content, uri)?.let { if (showIds.add(it.id)) shows.add(it) }
                }
            }
            if (secEps.isNotEmpty()) {
                val sid = sec["uri"]?.primOrNull?.contentOrNull ?: "sec-$idx"
                sections.add(SpotifyPodcastSection(sid, title, secEps))
            }
        }
        return SpotifyPodcastFeed(shows = shows, episodes = episodes, fromHome = sections.isNotEmpty(), sections = sections)
    }
}

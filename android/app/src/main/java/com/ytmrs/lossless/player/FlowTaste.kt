package com.ytmrs.lossless.player

import android.content.Context
import com.ytmrs.lossless.data.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlin.math.exp
import kotlin.random.Random
import java.time.LocalTime

internal fun String.artistKey() = substringBefore(",").trim().lowercase()

private val accents = Regex("\\p{M}+")
internal fun String.searchKey() = java.text.Normalizer.normalize(trim().lowercase(), java.text.Normalizer.Form.NFD)
    .replace(accents,"").replace('đ','d')

private fun period() = LocalTime.now().hour / 6

internal fun TrackItem.musicCandidate(): Boolean {
    if (id.isBlank() || title.isBlank() || youtubeVideoOnly || effectiveDurationSec > 900) return false
    if (title.trim().lowercase().startsWith("playlist ") || title.contains("nonstop 1h", true)) return false
    if (id.startsWith("pod:") || id.startsWith("spotify:episode:")) return false
    return when (artist.trim().lowercase()) {
        "episode", "podcast", "episodes", "tập", "playlist", "video" -> false
        else -> true
    }
}

@Serializable
internal data class FlowTaste(
    val genres: Set<String> = emptySet(),
    val artists: Set<String> = emptySet(),
    val mood: String = "",
    val variety: String = "",
    val weights: Map<String, Double> = emptyMap(),
    val recent: List<String> = emptyList(),
    val skipped: List<String> = emptyList(),
    val blocked: List<String> = emptyList(),
    val restEnabled: Boolean = true,
    val skipsInARow: Map<String,Int> = emptyMap(),
    val restUntil: Map<String,Long> = emptyMap(),
    val affinities: Map<String, Double> = emptyMap()
) {
    // Online logistic regression with a local six-hour listening context.
    fun learn(t: TrackItem, positive: Boolean, slot: Int = period()): FlowTaste {
        val a = "artist/" + t.artist.artistKey()
        val b = "track/" + t.id
        val context = "slot/$slot/" + t.artist.artistKey()
        val p = 1.0 / (1.0 + exp(-((weights[a] ?: 0.0) + (weights[b] ?: 0.0) + (weights[context] ?: 0.0))))
        val error = (if (positive) 1.0 else 0.0) - p
        val updated = LinkedHashMap(weights)
        fun adjust(key: String, rate: Double) {
            updated[key] = ((updated.remove(key) ?: 0.0) + rate * error).coerceIn(-4.0, 4.0)
        }
        if (t.artist.isNotBlank()) {
            adjust(a, 0.65)
            adjust(context, 0.45)
        }
        adjust(b, if (positive) 1.0 else 4.0)
        while (updated.size > 600) updated.remove(updated.keys.first())
        // Slow decay retains preferences beyond the recent-track window.
        val artist = t.artist.artistKey()
        val memory = affinities.mapValues { it.value * .997 }.toMutableMap()
        if (artist.isNotBlank()) {
            memory[artist] = ((memory[artist] ?: 0.0) + if (positive) .18 else -.24).coerceIn(-2.0, 2.0)
        }
        if (memory.size > 160) memory.remove(memory.minBy { kotlin.math.abs(it.value) }.key)
        return copy(weights = updated, affinities = memory, recent = (listOf(t.id) + (recent - t.id)).take(40),
            skipped = if (positive) skipped - t.id else (listOf(t.id) + (skipped - t.id)).take(40))
    }

    fun listen(t: TrackItem, positive: Boolean, day: Long = java.time.LocalDate.now().toEpochDay()): FlowTaste {
        val learned = learn(t,positive)
        val counts = LinkedHashMap(skipsInARow)
        val rests = restUntil.filterValues { it > day }.toMutableMap()
        val n = (counts.remove(t.id) ?: 0) + 1
        if (positive || !restEnabled) rests.remove(t.id)
        else if (n >= 3) rests[t.id] = day + 30
        else counts[t.id] = n
        while (counts.size > 300) counts.remove(counts.keys.first())
        while (rests.size > 300) rests.remove(rests.keys.first())
        return learned.copy(skipsInARow=counts,restUntil=rests,
            skipped=if(n>=3 && restEnabled) learned.skipped-t.id else learned.skipped)
    }

    fun feedback(t: TrackItem, positive: Boolean) = learn(t, positive).copy(
        recent = recent, restUntil = restUntil - t.id, skipsInARow = skipsInARow - t.id, blocked = if (positive) blocked - t.id else (listOf(t.id) + (blocked - t.id)).take(200)
    )

    fun seeds(slot: Int = period()) = affinities.entries
        .filter { it.value > .25 }
        .sortedByDescending { it.value + (weights["slot/$slot/${it.key}"] ?: 0.0) }
        .map { it.key }.take(2)

    fun contextQueries(slot: Int = period()): List<String> {
        val context = when (slot) {
            0 -> listOf("Late night R&B", "Lofi Việt", "Piano acoustic")
            1 -> listOf("Morning acoustic", "Indie pop", "V-Pop buổi sáng")
            2 -> listOf("Pop dance", "Nhạc trẻ Việt", "Chill hits")
            else -> listOf("Ballad Việt", "Acoustic chill", "Soul pop")
        }
        return (seeds(slot) + genres.map { "$it ${mood.ifBlank { "hits" }}" } + context).distinct()
    }

    fun queries(day: Int, poolSize: Int): List<String> {
        val rng = Random(day)
        val chosen = genres.shuffled(rng).take(2) + artists.shuffled(rng).take(2) + mood + seeds() + artists.shuffled(rng)
        val starter = listOf("V-Pop", "US UK Pop", "Acoustic Việt", "Indie Việt", "R&B", "K-Pop")
        return (chosen.filter { it.isNotBlank() } + if (poolSize < 60) starter.shuffled(rng) else emptyList())
            .distinctBy { it.lowercase() }.take(6)
    }

    // Radio draws from the same catalog without replaying today's list under another name.
    fun continueRadio(pool: List<TrackItem>, excluded: List<TrackItem>, liked: Set<String>, seed: Int): List<TrackItem> {
        val candidates = radio(pool, excluded, liked, emptySet(), seed)
        val last = excluded.lastOrNull()?.artist?.artistKey()
        val first = candidates.firstOrNull { it.artist.artistKey() != last } ?: return candidates
        return listOf(first) + (candidates - first)
    }

    fun radio(pool: List<TrackItem>, daily: List<TrackItem>, liked: Set<String>,
              matches: Set<String>, seed: Int): List<TrackItem> {
        val excluded = daily.map { it.id }.toSet() + recent
        val versions = daily.map { it.songKey() }.toSet()
        val fresh = pool.filterNot { it.id in excluded || it.songKey() in versions }
        return rank(fresh, liked, matches, seed)
    }

    private fun TrackItem.songKey() = artist.artistKey() to title.lowercase()
        .replace(presentationTag, " ").replace(whitespace, " ").trim()

    companion object {
        private val presentationTag = Regex("""(?:\(|\[|[-–|]\s*)(?:official\s+)?(?:music video|video|audio|lyrics?|lyric video|visualizer|mv)(?:\)|]|$)""")
        private val whitespace = Regex("""\s+""")
    }

    fun reason(t: TrackItem, liked: Set<String>, matches: Set<String>): String {
        val key = t.artist.artistKey()
        return when {
            artists.any { it.artistKey() == key } -> "Nghệ sĩ bạn chọn"
            t.id in liked -> "Bạn đã thích"
            (weights["slot/${period()}/$key"] ?: 0.0) > 0.3 -> "Bạn hay nghe vào giờ này"
            (affinities[key] ?: 0.0) > .5 -> "Nghệ sĩ thường nghe"
            (weights["artist/" + key] ?: 0.0) > 0 -> "Từ lịch sử nghe"
            t.id in matches -> "Từ tìm kiếm của Flow"
            else -> ""
        }
    }

    fun rank(pool: List<TrackItem>, liked: Set<String>, matches: Set<String>, day: Int,
             slot: Int = period(), preferenceHits: Map<String,Int> = emptyMap()): List<TrackItem> {
        val favorites = artists.map { it.artistKey() }.toSet()
        val familiar = pool.filter { it.id in liked }.map { it.artist.artistKey() }.toSet()
        val explore = variety == "Khám phá"
        val today = java.time.LocalDate.now().toEpochDay()
        val scores = pool.filter { (!restEnabled || (restUntil[it.id] ?: 0L) <= today) && it.musicCandidate() && it.id !in skipped && it.id !in blocked }
            .distinctBy { it.id }.distinctBy { it.songKey() }
            .associateWith { t ->
                val key = t.artist.artistKey()
                var score = Random(day xor t.id.hashCode()).nextDouble() * 1.5
                score += weights["artist/" + key] ?: 0.0
                score += affinities[key] ?: 0.0
                if (explore && key !in familiar && key !in favorites && key !in affinities) score += 1.2
                score += weights["slot/$slot/$key"] ?: 0.0
                score += weights["track/" + t.id] ?: 0.0
                if (t.id in matches) score += 1.4
                score += .85 * (preferenceHits[t.id] ?: 0).coerceIn(0,3)
                if (key in favorites) score += 2.2
                if (key in familiar) score += 0.55
                if (t.id in liked) score += if (explore) -2.0 else if (variety == "Quen thuộc") 2.0 else 0.7
                if (t.id in recent) score -= 2.5
                score
            }.toMutableMap()
        val counts = mutableMapOf<String, Int>()
        return buildList {
            while (size < 30 && scores.isNotEmpty()) {
                val previous = lastOrNull()?.artist?.artistKey()
                val recentArtists = takeLast(if (explore) 5 else 3).map { it.artist.artistKey() }
                val best = scores.maxBy { (track, score) ->
                    val key = track.artist.artistKey()
                    score - 1.35 * (counts[key] ?: 0) - when (key) {
                        previous -> 12.0
                        in recentArtists -> if (explore) 2.5 else 1.0
                        else -> 0.0
                    }
                }.key
                add(best)
                scores.remove(best)
                val key = best.artist.artistKey()
                counts[key] = (counts[key] ?: 0) + 1
            }
        }
    }
}

internal class FlowStore(context: Context) {
    private val file = context.getSharedPreferences("flow_v1", Context.MODE_PRIVATE)
    // One stable ordering per source per day, without persisting URLs or account data.
    private val editions = mutableMapOf<PlatformMode, Pair<Int, List<TrackItem>>>()
    fun edition(mode: PlatformMode, day: Int) = editions[mode]?.takeIf { it.first == day }?.second.orEmpty()
    fun rememberEdition(mode: PlatformMode, day: Int, tracks: List<TrackItem>) {
        if (tracks.isNotEmpty()) editions[mode] = day to tracks
    }

    private val profiles = mutableMapOf<PlatformMode, FlowTaste>()
    fun read(mode: PlatformMode) = profiles.getOrPut(mode) {
        runCatching { Json.decodeFromString<FlowTaste>(file.getString(mode.name, null) ?: "{}") }
            .getOrDefault(FlowTaste())
    }

    fun save(mode: PlatformMode, taste: FlowTaste) {
        val old = profiles[mode]
        if (old?.genres != taste.genres || old.artists != taste.artists || old.mood != taste.mood ||
            old.variety != taste.variety || old.blocked != taste.blocked || old.restEnabled != taste.restEnabled || old.restUntil != taste.restUntil) editions.remove(mode)
        profiles[mode] = taste
        file.edit().putString(mode.name, Json.encodeToString(taste)).apply()
    }

    private var current: String? = null
    private var last = 0L
    private var heard = 0L
    private var recorded = false

    fun observe(state: AppUiState, skip: Boolean = false) {
        val t = state.currentTrack ?: return
        if (state.podcastActiveEpisode != null || state.isResolving) return
        if (current != t.id || state.positionMs < 1500 && last > 5000) {
            current = t.id
            heard = 0
            recorded = false
            last = state.positionMs
        }
        val delta = state.positionMs - last
        last = state.positionMs
        if (state.isPlaying && delta in 1L..1500L) heard += delta
        if (recorded) return
        val positive = heard >= minOf(60_000L, state.durationMs.takeIf { it > 0 }?.times(7)?.div(10) ?: 60_000L)
        if (!positive && !(skip && heard in 1000L..25_000L)) return
        recorded = true
        val mode = if (t.isSpotify) PlatformMode.SPOTIFY else PlatformMode.YOUTUBE
        save(mode, read(mode).listen(t, positive))
    }
}

package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.TransitionMode
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

data class TrackEdges @JvmOverloads constructor(
    val head: BeatAnalysis,
    val tail: BeatAnalysis,
    val durationMs: Long = 16_000L,
    val artist: String = "",
    val genre: String = "",
    val album: String = ""
)

enum class EnergyJourney(val label: String) {
    BALANCED("Cân bằng"),
    RISE("Tăng dần"),
    PEAK("Cao trào"),
    CHILL("Thư giãn"),
    WAVE("Gợn sóng")
}

/** Optimize multi-criteria musical flow (transition quality, harmonic/phrase/vocal compat,
 * energy journey, artist diversity, genre continuity) while preserving locked & album sequences.
 */
internal object SmartQueue {
    fun score(a: TrackEdges?, b: TrackEdges?): Double {
        if (a == null || b == null) return 0.0
        val out = a.tail
        val incoming = b.head
        val tempo = if (out.bpm != null && incoming.bpm != null) {
            val match = AutoMixPlanner.matchBpmRatio(out.bpm, incoming.bpm)
            if (match == null) 0.0 else
                (1.0 - abs(match.first - 1.0) / 0.04).coerceIn(0.0, 1.0) * minOf(out.confidence, incoming.confidence)
        } else 0.0
        val keyA = out.key
        val keyB = incoming.key
        val harmony = if (keyA != null && keyB != null && keyA.isCompatible(keyB))
            minOf(keyA.confidence, keyB.confidence) else 0.0
        val energy = if (out.endRmsDb != null && incoming.startRmsDb != null)
            (1.0 - abs(out.endRmsDb - incoming.startRmsDb) / 24.0).coerceIn(0.0, 1.0) else 0.0
        val plan = AutoMixPlanner.planAutoMix(TransitionMode.AUTOMIX, 5, false, false,
            out, incoming, a.durationMs)
        val transition = when (plan.kind) {
            MixPlanKind.PHRASE_MIX -> 0.25
            MixPlanKind.BEAT_MATCH -> 0.16
            MixPlanKind.ADAPTIVE_FADE -> 0.03
            else -> 0.0
        }
        val vocalPenalty = (minOf(out.vocalActivityMean, incoming.vocalActivityMean) - 0.45).coerceAtLeast(0.0) * 0.18
        val artistDiversity = if (a.artist.isNotBlank() && a.artist.equals(b.artist, ignoreCase = true) &&
            !(a.album.isNotBlank() && a.album == b.album)) -0.10 else 0.03
        val genreContinuity = if (a.genre.isNotBlank() && a.genre.equals(b.genre, ignoreCase = true)) 0.05 else 0.0
        return (0.25 * tempo + 0.20 * harmony + 0.15 * energy + transition + artistDiversity + genreContinuity - vocalPenalty).coerceAtLeast(0.0)
    }

    fun order(edges: List<TrackEdges?>, locked: Set<Int>): List<Int> = order(edges, locked, EnergyJourney.BALANCED)

    fun order(edges: List<TrackEdges?>, locked: Set<Int>, journey: EnergyJourney): List<Int> {
        val order = edges.indices.toMutableList()
        val transitions = Array(edges.size) { i -> DoubleArray(edges.size) { j ->
            if (i == j) 0.0 else score(edges[i], edges[j])
        } }
        fun preference(index: Int, position: Int): Double {
            if (journey == EnergyJourney.BALANCED) return 0.0
            val track = edges[index] ?: return 0.0
            val head = track.head.startRmsDb ?: return 0.0
            val tail = track.tail.endRmsDb ?: return 0.0
            val measured = (((head + tail) / 2 + 38) / 28.0).coerceIn(0.0, 1.0)
            val at = position.toDouble() / edges.lastIndex.coerceAtLeast(1)
            val desired = when (journey) {
                EnergyJourney.BALANCED -> measured
                EnergyJourney.RISE -> at
                EnergyJourney.PEAK -> 1.0 - abs(2 * at - 1)
                EnergyJourney.CHILL -> 1.0 - at * 0.75
                EnergyJourney.WAVE -> 0.5 + 0.4 * sin(at * 2.0 * PI)
            }
            return -0.08 * abs(desired - measured)
        }
        fun total() = order.zipWithNext().sumOf { (a, b) -> transitions[a][b] } +
            order.withIndex().sumOf { (position, index) -> preference(index, position) }
        fun swap(a: Int, b: Int) { val item = order[a]; order[a] = order[b]; order[b] = item }
        val free = order.filter { it !in locked && it > 0 && edges[it] != null }
        val original = total()
        for (i in free.indices) {
            val target = free[i]
            val best = free.drop(i).maxBy { transitions[order[target - 1]][order[it]] + preference(order[it], target) }
            swap(target, best)
        }
        // Bounded local search, including edges adjacent to locked tracks.
        var bestScore = total()
        repeat(3) {
            for (i in free.indices) for (j in i + 1 until free.size) {
                swap(free[i], free[j])
                val current = total()
                if (current > bestScore + 1e-8) bestScore = current else swap(free[i], free[j])
            }
        }
        return if (bestScore > original + 1e-8) order else edges.indices.toList()
    }
}

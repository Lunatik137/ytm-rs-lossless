package com.ytmrs.lossless.player

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.roundToInt
import kotlin.math.sqrt

enum class SectionRole { INTRO, VERSE, CHORUS, BREAKDOWN, OUTRO }

data class SectionBoundary(
    val timeMs: Int,
    val novelty: Float,
    val role: SectionRole,
    val deltaDb: Float
)

data class RhythmEvidence(
    val observedBeatsMs: List<Int>,
    val localTempoBpm: List<Float>,
    val driftPercent: Float?,
    val meter: Int?,
    val meterConfidence: Float,
    val downbeatsMs: List<Int>,
    val sectionChangesMs: List<Int>,
    val sectionRisesMs: List<Int>,
    val downbeatConfidence: Float? = null,
    val phraseConfidence: Float? = null,
    val sectionBoundaries: List<SectionBoundary> = emptyList()
)

internal data class DecodedBars(
    val downbeatsMs: List<Int>,
    val meter: Int?,
    val downbeatConfidence: Float,
    val meterConfidence: Float
)

/**
 * Beat-synchronous Viterbi bar-phase and meter decoder over M in {2, 3, 4, 5, 6, 7}.
 * Handles half-bar secondary accents (4/4 beat 3, 6/8 beat 4), spurious double-beat filtering,
 * and calibrated downbeat/meter confidence estimation.
 */
internal fun decodeViterbiBars(
    beatsMs: List<Float>,
    beatProbs: List<Float>,
    downbeatProbs: List<Float>
): DecodedBars {
    if (beatsMs.size < 4 || downbeatProbs.size != beatsMs.size) {
        return DecodedBars(emptyList(), null, 0f, 0f)
    }
    val strongDownbeats = downbeatProbs.count { it >= 0.35f }
    if (strongDownbeats < 2) {
        return DecodedBars(emptyList(), null, 0f, 0f)
    }

    // Collapse rare <0.45*median-IBI double detections keeping stronger beat prob.
    val ibis = beatsMs.zipWithNext { a, b -> b - a }.sorted()
    val medIbi = if (ibis.isNotEmpty()) ibis[ibis.size / 2] else 500f
    val kept = ArrayList<Int>(beatsMs.size)
    kept.add(0)
    for (i in 1 until beatsMs.size) {
        val lastIdx = kept[kept.lastIndex]
        if (beatsMs[i] - beatsMs[lastIdx] < 0.45f * medIbi) {
            val curP = beatProbs.getOrElse(i) { 0.5f }
            val prevP = beatProbs.getOrElse(lastIdx) { 0.5f }
            if (curP > prevP) kept[kept.lastIndex] = i
        } else {
            kept.add(i)
        }
    }
    val n = kept.size
    if (n < 4) return DecodedBars(emptyList(), null, 0f, 0f)

    val bMs = FloatArray(n) { beatsMs[kept[it]] }
    val pB = DoubleArray(n) { beatProbs.getOrElse(kept[it]) { 0.85f }.toDouble().coerceIn(0.01, 0.99) }
    val pDb = DoubleArray(n) { downbeatProbs[kept[it]].toDouble().coerceIn(0.08, 0.97) }

    val meterPriors = mapOf(
        4 to 0.02,
        3 to -0.02,
        2 to -0.08,
        6 to -0.06,
        5 to -0.22,
        7 to -0.25
    )
    val stayAdvance = ln(0.985)

    data class Candidate(
        val score: Double,
        val meter: Int,
        val dbIndices: List<Int>,
        val nonDbIndices: List<Int>
    )

    val candidates = ArrayList<Candidate>(6)
    for (m in intArrayOf(2, 3, 4, 5, 6, 7)) {
        if (n < maxOf(4, m)) continue
        val resetPen = ln(0.015 / (m - 1))
        val dp = Array(n) { DoubleArray(m) { -1e9 } }
        val back = Array(n) { IntArray(m) }

        for (s in 0 until m) {
            val emit = when {
                s == 0 -> ln(pDb[0])
                (m == 4 && s == 2) || (m == 6 && s == 3) -> ln(0.82 * (1.0 - pDb[0]) + 0.18 * pDb[0])
                else -> ln(1.0 - pDb[0])
            }
            dp[0][s] = emit
        }

        for (i in 1 until n) {
            val e0 = ln(pDb[i])
            val e1 = ln(1.0 - pDb[i])
            val eHalf = ln(0.82 * (1.0 - pDb[i]) + 0.18 * pDb[i])
            for (s in 0 until m) {
                val emit = when {
                    s == 0 -> e0
                    (m == 4 && s == 2) || (m == 6 && s == 3) -> eHalf
                    else -> e1
                }
                val expectedPrev = (s - 1 + m) % m
                var bestVal = -1e18
                var bestPrev = 0
                for (prev in 0 until m) {
                    val trans = if (prev == expectedPrev) stayAdvance else resetPen
                    val cand = dp[i - 1][prev] + trans
                    if (cand > bestVal) {
                        bestVal = cand
                        bestPrev = prev
                    }
                }
                dp[i][s] = bestVal + emit
                back[i][s] = bestPrev
            }
        }

        var lastS = 0
        for (s in 1 until m) if (dp[n - 1][s] > dp[n - 1][lastS]) lastS = s
        val states = IntArray(n)
        states[n - 1] = lastS
        for (i in n - 1 downTo 1) states[i - 1] = back[i][states[i]]

        val llPerBeat = dp[n - 1][lastS] / n
        val dbIdx = ArrayList<Int>(n / m + 2)
        val nonDbIdx = ArrayList<Int>(n)
        for (i in 0 until n) {
            if (states[i] == 0) dbIdx.add(i) else nonDbIdx.add(i)
        }

        var altPen = 0.0
        if ((m == 2 || m == 3) && dbIdx.size >= 4) {
            var evenSum = 0.0
            var evenCnt = 0
            var oddSum = 0.0
            var oddCnt = 0
            for (k in dbIdx.indices) {
                if (k % 2 == 0) {
                    evenSum += pDb[dbIdx[k]]
                    evenCnt++
                } else {
                    oddSum += pDb[dbIdx[k]]
                    oddCnt++
                }
            }
            val diff = abs(evenSum / evenCnt - oddSum / oddCnt)
            if (diff > 0.10) altPen = 1.25 * diff
        }
        val score = llPerBeat + (meterPriors[m] ?: 0.0) - altPen
        candidates.add(Candidate(score, m, dbIdx, nonDbIdx))
    }

    if (candidates.isEmpty()) return DecodedBars(emptyList(), null, 0f, 0f)
    candidates.sortByDescending { it.score }
    val best = candidates[0]
    val runner = candidates.getOrNull(1)
    val margin = if (runner != null) (best.score - runner.score).coerceAtLeast(0.0) else 0.5
    val meterConf = (1.0 - exp(-margin * 5.0)).toFloat().coerceIn(0f, 1f)

    val hitRate = if (best.dbIndices.isEmpty()) 0.0 else
        best.dbIndices.count { pDb[it] >= 0.45 }.toDouble() / best.dbIndices.size
    val nonFp = if (best.nonDbIndices.isEmpty()) 0.0 else
        best.nonDbIndices.count { pDb[it] >= 0.45 }.toDouble() / best.nonDbIndices.size
    val meanBeatP = pB.average()
    val dbConf = ((0.45 * hitRate + 0.35 * (1.0 - nonFp * 1.5).coerceAtLeast(0.0) + 0.20 * meterConf) *
        meanBeatP * 0.85).toFloat().coerceIn(0f, 1f)

    val decodedMs = best.dbIndices.map { bMs[it].roundToInt() }
    val acceptedMeter = if (best.dbIndices.size >= 2 && meterConf >= 0.20f) best.meter else null
    return DecodedBars(decodedMs, acceptedMeter, dbConf, if (acceptedMeter != null) meterConf else 0f)
}

@JvmOverloads
internal fun BeatAnalysis.withLearnedGrid(
    grid: BeatThisRuntime.Grid,
    isTail: Boolean,
    levelsDb: FloatArray? = null,
    windowMs: Int = AutoMixPlanner.WINDOW_MS
): BeatAnalysis {
    val beats = grid.beats
    if (beats.size < 8 || beats.zipWithNext().any { (a, b) -> b <= a }) return this
    val intervals = beats.zipWithNext { a, b -> b - a }
    val edge = if (isTail) intervals.takeLast(8) else intervals.take(8)
    val rawPeriod = edge.sorted()[edge.size / 2]
    val tempo = 60_000f / rawPeriod
    val factor = when {
        tempo in 60f..190f -> 1f
        tempo / 2f in 60f..190f -> 2f
        tempo * 2f in 60f..190f -> 0.5f
        else -> return this
    }
    val period = rawPeriod * factor
    val tolerance = maxOf(30f, rawPeriod * .07f)
    val stability = edge.count { abs(it - rawPeriod) <= tolerance }.toFloat() / edge.size
    val ibiConfidence = stability * (1f - (edge.map { abs(it - rawPeriod) }.average().toFloat() / tolerance)
        .coerceIn(0f, 1f))
    val beatProbMean = if (grid.beatProbs.isNotEmpty()) grid.beatProbs.average().toFloat().coerceIn(0f, 1f) else ibiConfidence
    // Beat confidence remains completely independent of downbeat/meter confidence.
    val confidence = if (grid.beatProbs.isNotEmpty()) (0.85f * ibiConfidence + 0.15f * beatProbMean).coerceIn(0f, 1f)
    else ibiConfidence

    val local = intervals.windowed(4, 2).map { 60_000f / (it.average().toFloat() * factor) }
    val drift = if (local.size >= 2) {
        val relevant = if (isTail) local.takeLast(4) else local.take(4)
        val avg = relevant.average().toFloat()
        if (avg > 0f) 100f * (relevant.max() - relevant.min()) / avg else null
    } else null

    val beatProbs = if (grid.beatProbs.size == beats.size) grid.beatProbs else List(beats.size) { 0.85f }
    val dbProbs = if (grid.downbeatProbs.size == beats.size) {
        grid.downbeatProbs
    } else {
        val downSet = grid.downbeats.toSet()
        beats.map { b -> if (downSet.any { abs(it - b) <= 1f }) 0.92f else 0.08f }
    }

    val decoded = if (factor == 1f) {
        decodeViterbiBars(beats, beatProbs, dbProbs)
    } else {
        DecodedBars(grid.downbeats.map(Float::roundToInt), null, 0f, 0f)
    }

    // Derive bar-aligned section / phrase boundaries via Beat-Synchronous Multi-Feature Foote SSM.
    val seg = PhraseSegmenter.segment(
        downbeatsMs = decoded.downbeatsMs,
        meter = decoded.meter,
        downbeatConfidence = decoded.downbeatConfidence,
        levelsDb = levelsDb,
        windowMs = windowMs,
        structuralFeatures = structuralFeatures,
        structuralStepMs = structuralStepMs
    )

    val anchor = if (isTail) beats.last() else beats.first()
    return copy(
        bpm = 60_000f / period,
        confidence = confidence,
        beatPeriodMs = period.roundToInt(),
        beatPhaseMs = (anchor % period).roundToInt(),
        rhythm = RhythmEvidence(
            observedBeatsMs = beats.map(Float::roundToInt),
            localTempoBpm = local,
            driftPercent = drift,
            meter = decoded.meter,
            meterConfidence = decoded.meterConfidence,
            downbeatsMs = if (decoded.downbeatsMs.isNotEmpty()) decoded.downbeatsMs else grid.downbeats.map(Float::roundToInt),
            sectionChangesMs = seg.changesMs,
            sectionRisesMs = seg.risesMs,
            downbeatConfidence = decoded.downbeatConfidence,
            phraseConfidence = seg.phraseConfidence,
            sectionBoundaries = seg.boundaries
        )
    )
}

internal object PhraseSegmenter {
    const val FEATURE_STRIDE = 16 // 12 chroma + 3 timbre + 1 rmsDb

    data class Result(
        val changesMs: List<Int>,
        val risesMs: List<Int>,
        val boundaries: List<SectionBoundary>,
        val phraseConfidence: Float
    )

    fun segment(
        downbeatsMs: List<Int>,
        meter: Int?,
        downbeatConfidence: Float,
        levelsDb: FloatArray?,
        windowMs: Int,
        structuralFeatures: FloatArray,
        structuralStepMs: Int
    ): Result {
        if (meter == null || downbeatsMs.size < 3) {
            return Result(emptyList(), emptyList(), emptyList(), 0f)
        }
        val numSteps = if (structuralStepMs > 0) structuralFeatures.size / FEATURE_STRIDE else 0
        if (numSteps >= 4) {
            return segmentMultiFeatureFooteSsm(downbeatsMs, levelsDb, windowMs, structuralFeatures, numSteps, structuralStepMs)
        }
        return segmentRmsFallback(downbeatsMs, downbeatConfidence, levelsDb, windowMs)
    }

    private fun segmentMultiFeatureFooteSsm(
        downbeatsMs: List<Int>,
        levelsDb: FloatArray?,
        windowMs: Int,
        structuralFeatures: FloatArray,
        numSteps: Int,
        stepMs: Int
    ): Result {
        val totalMs = numSteps * stepMs
        val spans = ArrayList<Pair<Int, Int>>(downbeatsMs.size)
        for (k in 0 until downbeatsMs.size - 1) {
            if (downbeatsMs[k + 1] > downbeatsMs[k]) {
                spans.add(downbeatsMs[k] to downbeatsMs[k + 1])
            }
        }
        // Include trailing partial bar if it spans >= 800 ms so short 3-downbeat tails still yield >=3 bars.
        val lastDb = downbeatsMs.last()
        if (totalMs - lastDb >= 800 && spans.size >= 2) {
            spans.add(lastDb to totalMs)
        }
        val m = spans.size
        if (m < 3) return Result(emptyList(), emptyList(), emptyList(), 0f)

        val vecs = Array(m) { DoubleArray(FEATURE_STRIDE) }
        val barRms = FloatArray(m)
        val barLow = FloatArray(m)
        val wChroma = sqrt(0.50)
        val wTimbre = sqrt(0.35)
        val wRms = sqrt(0.15)

        for (b in 0 until m) {
            val (sMs, eMs) = spans[b]
            val f0 = (sMs / stepMs).coerceIn(0, numSteps - 1)
            val f1 = ((eMs + stepMs - 1) / stepMs).coerceIn(f0 + 1, numSteps)
            val acc = DoubleArray(FEATURE_STRIDE)
            for (step in f0 until f1) {
                val base = step * FEATURE_STRIDE
                for (d in 0 until FEATURE_STRIDE) {
                    acc[d] += structuralFeatures[base + d].toDouble()
                }
            }
            val count = (f1 - f0).coerceAtLeast(1).toDouble()
            for (d in 0 until FEATURE_STRIDE) acc[d] /= count

            // Normalize 12 chroma bins
            var chromaNormSq = 0.0
            for (d in 0 until 12) chromaNormSq += acc[d] * acc[d]
            val chromaNorm = sqrt(chromaNormSq).coerceAtLeast(1e-9)
            for (d in 0 until 12) vecs[b][d] = (acc[d] / chromaNorm) * wChroma

            // Normalize 3 timbre bands (indices 12..14)
            var timbreNormSq = 0.0
            for (d in 12 until 15) timbreNormSq += acc[d] * acc[d]
            val timbreNorm = sqrt(timbreNormSq).coerceAtLeast(1e-9)
            for (d in 12 until 15) vecs[b][d] = (acc[d] / timbreNorm) * wTimbre

            val rmsDb = acc[15].toFloat()
            barRms[b] = rmsDb
            barLow[b] = acc[12].toFloat()
            val rmsScaled = ((rmsDb + 45.0) / 35.0).coerceIn(0.0, 1.0)
            vecs[b][15] = rmsScaled * wRms

            var vNormSq = 0.0
            for (d in 0 until FEATURE_STRIDE) vNormSq += vecs[b][d] * vecs[b][d]
            val vNorm = sqrt(vNormSq).coerceAtLeast(1e-9)
            for (d in 0 until FEATURE_STRIDE) vecs[b][d] /= vNorm
        }

        // Cosine Self-Similarity Matrix
        val ssm = Array(m) { DoubleArray(m) }
        for (i in 0 until m) {
            ssm[i][i] = 1.0
            for (j in i + 1 until m) {
                var dot = 0.0
                for (d in 0 until FEATURE_STRIDE) dot += vecs[i][d] * vecs[j][d]
                val sim = dot.coerceIn(0.0, 1.0)
                ssm[i][j] = sim
                ssm[j][i] = sim
            }
        }

        val kSize = minOf(2, maxOf(1, m / 2))
        val novelty = FloatArray(m - 1)
        for (b in 0 until m - 1) {
            val lo = maxOf(0, b - kSize + 1)
            val hi = minOf(m, b + 1 + kSize)
            var wBefore = 0.0; var nBefore = 0
            for (i in lo..b) for (j in lo..b) { wBefore += ssm[i][j]; nBefore++ }
            var wAfter = 0.0; var nAfter = 0
            for (i in (b + 1) until hi) for (j in (b + 1) until hi) { wAfter += ssm[i][j]; nAfter++ }
            var crossSum = 0.0; var nCross = 0
            for (i in lo..b) for (j in (b + 1) until hi) { crossSum += ssm[i][j]; nCross++ }
            if (nBefore > 0 && nAfter > 0 && nCross > 0) {
                val within = 0.5 * (wBefore / nBefore + wAfter / nAfter)
                val cross = crossSum / nCross
                val rmsJump = minOf(1.0, abs(barRms[b + 1] - barRms[b]) / 8.0)
                novelty[b] = maxOf(0.0, (within - cross) * 1.8 + 0.15 * rmsJump).toFloat()
            }
        }

        val boundaries = ArrayList<SectionBoundary>()
        val novThresh = 0.25f
        for (b in novelty.indices) {
            val leftOk = b == 0 || novelty[b] >= novelty[b - 1]
            val rightOk = b == novelty.lastIndex || novelty[b] >= novelty[b + 1]
            if (leftOk && rightOk && novelty[b] >= novThresh) {
                val boundaryMs = spans[b].second
                val deltaDb = barRms[b + 1] - barRms[b]
                val role = classifyRole(barRms[b + 1], barLow[b + 1], deltaDb, b + 1, m)
                boundaries.add(SectionBoundary(boundaryMs, novelty[b], role, deltaDb))
            }
        }
        // Fallback peak pickup if RMS has a strong 5dB transition that smoother 0.5s block averaged down
        if (boundaries.isEmpty() && levelsDb != null && levelsDb.isNotEmpty()) {
            val rmsOnly = segmentRmsFallback(downbeatsMs, 0.85f, levelsDb, windowMs)
            if (rmsOnly.boundaries.isNotEmpty()) return rmsOnly
        }

        val maxNov = novelty.maxOrNull() ?: 0f
        val sortedNov = novelty.sorted()
        val medNov = if (sortedNov.isNotEmpty()) sortedNov[sortedNov.size / 2] else 0f
        val prominence = (maxNov - medNov).coerceAtLeast(0f)
        val phraseConf = if (boundaries.isNotEmpty()) {
            (maxNov * 1.45f + prominence * 0.65f).coerceIn(0f, 1f)
        } else {
            minOf(0.38f, maxNov)
        }

        val changes = boundaries.map { it.timeMs }
        val rises = boundaries.filter {
            it.role == SectionRole.CHORUS || it.role == SectionRole.VERSE || it.deltaDb >= -1.5f
        }.map { it.timeMs }
        return Result(changes, rises, boundaries, phraseConf)
    }

    private fun segmentRmsFallback(
        downbeatsMs: List<Int>,
        downbeatConfidence: Float,
        levelsDb: FloatArray?,
        windowMs: Int
    ): Result {
        if (levelsDb == null || levelsDb.isEmpty() || downbeatsMs.size < 3) {
            return Result(emptyList(), emptyList(), emptyList(), 0f)
        }
        val halfWindow = (1200 / windowMs.coerceAtLeast(1)).coerceAtLeast(1)
        val boundaries = ArrayList<SectionBoundary>()
        for (idx in downbeatsMs.indices) {
            val ms = downbeatsMs[idx]
            val at = ms / windowMs.coerceAtLeast(1)
            if (at < halfWindow || at + halfWindow > levelsDb.size) continue
            var post = 0.0
            var pre = 0.0
            for (k in 0 until halfWindow) {
                post += levelsDb[at + k]
                pre += levelsDb[at - halfWindow + k]
            }
            val delta = ((post - pre) / halfWindow).toFloat()
            if (abs(delta) >= 5.0f) {
                val role = if (delta >= 0f) SectionRole.CHORUS else SectionRole.BREAKDOWN
                val nov = (abs(delta) / 12.0f).coerceIn(0.35f, 1.0f)
                boundaries.add(SectionBoundary(ms, nov, role, delta))
            }
        }
        val changes = boundaries.map { it.timeMs }
        val rises = boundaries.filter { it.deltaDb >= 5.0f }.map { it.timeMs }
        val maxAbs = boundaries.maxOfOrNull { abs(it.deltaDb) } ?: 0f
        val pConf = if (boundaries.isNotEmpty()) {
            ((maxAbs / 12.0f).coerceIn(0.35f, 1.0f) * downbeatConfidence).coerceIn(0f, 1f)
        } else 0f
        return Result(changes, rises, boundaries, pConf)
    }

    private fun classifyRole(rmsDb: Float, lowRatio: Float, deltaDb: Float, barIdx: Int, totalBars: Int): SectionRole {
        if (barIdx <= 2 && rmsDb < -18f) return SectionRole.INTRO
        if (deltaDb >= 2.5f || (lowRatio >= 0.34f && deltaDb >= 0.5f)) return SectionRole.CHORUS
        if (deltaDb <= -3.0f || lowRatio < 0.16f) return SectionRole.BREAKDOWN
        if (barIdx >= totalBars - 2 && deltaDb < -1.0f) return SectionRole.OUTRO
        return SectionRole.VERSE
    }
}

/** Tracks observed attacks near the fitted grid. Meter is left unknown if accent
 * evidence is ambiguous. Energy changes are section candidates, not phrase labels.
 */
internal fun measureRhythm(
    levels: FloatArray,
    flux: FloatArray,
    windowMs: Int,
    periodMs: Float,
    phaseMs: Int
): RhythmEvidence {
    val radius = (45 / windowMs).coerceAtLeast(1)
    val floor = flux.average().toFloat()
    val beats = mutableListOf<Int>()
    val accents = mutableListOf<Float>()
    val real = mutableListOf<Int>()
    var position = phaseMs % periodMs
    while (position < flux.size * windowMs) {
        val center = (position / windowMs).roundToInt().coerceIn(0, flux.lastIndex)
        val start = maxOf(0, center - radius)
        val end = minOf(center + radius, flux.lastIndex)
        val attack = (start..end).maxBy { flux[it] }
        val present = flux[attack] > floor && flux[attack] > 0
        beats.add(if (present) attack * windowMs else position.roundToInt())
        accents.add(if (present) flux[attack] else 0f)
        if (present) real.add(beats.last())
        position += periodMs
    }
    val local = beats.windowed(9, 4).mapNotNull { group ->
        val first = beats.indexOf(group.first())
        if (accents[first] > 0 && accents[first + 8] > 0 && group.last() > group.first())
            480000f / (group.last() - group.first()) else null
    }
    val drift = if (local.size >= 2) 100 * (local.max() - local.min()) / local.average().toFloat() else null
    val mean = accents.average().toFloat()
    val hypotheses = mutableListOf<Triple<Int, Int, Float>>()
    for (meter in listOf(2, 3, 4, 5, 6, 7)) {
        if (accents.size < 4 * meter || mean <= 0f) continue
        for (offset in 0 until meter) {
            val selected = accents.filterIndexed { index, _ -> index % meter == offset }
            val prominence = selected.count { it >= mean * 1.15f }.toFloat() / selected.size
            val contrast = ((selected.average().toFloat() / mean - 1f) / (meter - 1)).coerceIn(0f, 1f)
            hypotheses.add(Triple(meter, offset, contrast * prominence))
        }
    }
    val ranked = hypotheses.sortedByDescending { it.third }
    val candidate = ranked.firstOrNull()
    val margin = (candidate?.third ?: 0f) - (ranked.getOrNull(1)?.third ?: 0f)
    val meter = candidate?.takeIf {
        it.third >= 0.30f && margin >= 0.12f &&
            real.size >= ceil(beats.size * 0.7).toInt() && drift != null && drift < 5.5f
    }
    val downbeats = if (meter == null) emptyList() else beats.filterIndexed { i, _ -> i % meter.first == meter.second }
    val halfWindow = (1200 / windowMs).coerceAtLeast(1)
    val changes = downbeats.mapNotNull { ms ->
        val at = ms / windowMs
        if (at < halfWindow || at + halfWindow > levels.size) return@mapNotNull null
        val delta = levels.sliceArray(at until at + halfWindow).average() -
            levels.sliceArray(at - halfWindow until at).average()
        if (abs(delta) >= 6.0) ms to delta else null
    }
    val meterConf = meter?.third ?: 0f
    val dbConf = if (meter != null) (meterConf * 0.85f).coerceIn(0f, 1f) else 0f
    val phraseConf = if (meter != null && changes.isNotEmpty()) (dbConf * 0.75f).coerceIn(0f, 1f) else 0f
    return RhythmEvidence(
        real, local, drift, meter?.first, meterConf, downbeats,
        changes.map { it.first }, changes.filter { it.second >= 6 }.map { it.first },
        downbeatConfidence = dbConf, phraseConfidence = phraseConf
    )
}

internal fun BeatAnalysis.refineRhythmWithStructural(levelsDb: FloatArray, windowMs: Int): BeatAnalysis {
    val cur = rhythm ?: return this
    if (structuralStepMs <= 0 || structuralFeatures.size < 4 * PhraseSegmenter.FEATURE_STRIDE) return this
    if (cur.meter == null && confidence >= 0.65f && beatPeriodMs > 0 &&
        cur.observedBeatsMs.size >= 12 && (cur.driftPercent ?: 0f) < 5.5f
    ) {
        val period = beatPeriodMs.toFloat()
        val totalMs = levelsDb.size * windowMs
        val gridBeats = ArrayList<Int>(levelsDb.size * windowMs / beatPeriodMs.coerceAtLeast(1) + 2)
        var t = (beatPhaseMs % beatPeriodMs).toFloat()
        while (t < totalMs) {
            gridBeats.add(t.roundToInt())
            t += period
        }
        if (gridBeats.size >= 12) {
            var bestPconf = -1f
            var bestSeg: PhraseSegmenter.Result? = null
            var bestDbs: List<Int> = emptyList()
            for (off in 0 until 4) {
                val dbs = gridBeats.filterIndexed { i, _ -> i % 4 == off }
                val seg = PhraseSegmenter.segment(dbs, 4, 0.65f, levelsDb, windowMs, structuralFeatures, structuralStepMs)
                if (seg.phraseConfidence > bestPconf) {
                    bestPconf = seg.phraseConfidence
                    bestSeg = seg
                    bestDbs = dbs
                }
            }
            if (bestPconf >= 0.40f && bestSeg != null && bestSeg.changesMs.isNotEmpty() && bestDbs.size >= 3) {
                return copy(
                    rhythm = cur.copy(
                        meter = 4,
                        meterConfidence = (0.55f * confidence).coerceIn(0.38f, 0.85f),
                        downbeatConfidence = (0.60f * confidence).coerceIn(0.45f, 0.85f),
                        downbeatsMs = bestDbs,
                        sectionChangesMs = bestSeg.changesMs,
                        sectionRisesMs = bestSeg.risesMs,
                        sectionBoundaries = bestSeg.boundaries,
                        phraseConfidence = bestSeg.phraseConfidence
                    )
                )
            }
        }
    }
    if (cur.meter != null && cur.downbeatsMs.size >= 3) {
        val seg = PhraseSegmenter.segment(
            cur.downbeatsMs, cur.meter, cur.downbeatConfidence ?: 0.5f,
            levelsDb, windowMs, structuralFeatures, structuralStepMs
        )
        if (seg.changesMs.isNotEmpty() || seg.phraseConfidence > (cur.phraseConfidence ?: 0f)) {
            return copy(
                rhythm = cur.copy(
                    sectionChangesMs = seg.changesMs,
                    sectionRisesMs = seg.risesMs,
                    sectionBoundaries = seg.boundaries,
                    phraseConfidence = seg.phraseConfidence
                )
            )
        }
    }
    return this
}

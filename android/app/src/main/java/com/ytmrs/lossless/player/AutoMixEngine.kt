package com.ytmrs.lossless.player

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import com.ytmrs.lossless.data.TrackItem
import com.ytmrs.lossless.data.TransitionMode
import com.ytmrs.lossless.data.YtmEngine
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.*

data class BeatAnalysis(
    val bpm: Float? = null,
    val confidence: Float = 0f,
    val beatPhaseMs: Int = 0,
    val beatPeriodMs: Int = 0,
    val leadingSilenceMs: Int = 0,
    val trailingSilenceMs: Int = 0,
    val sliceStartMs: Long = 0L,
    val startRmsDb: Float? = null,
    val endRmsDb: Float? = null,
    val naturalFadeMs: Int = 0,
    val rhythm: RhythmEvidence? = null,
    val waveform: List<Float> = emptyList(),
    val key: LocalKey? = null,
    val vocalActivityMean: Float = 0f,
    val vocalActivityProfile: List<Float> = emptyList(),
    val spectralCentroidHz: Float = 0f,
    val lowEnergyRatio: Float = 0f,
    val midEnergyRatio: Float = 0f,
    val highEnergyRatio: Float = 0f,
    val structuralFeatures: FloatArray = FloatArray(0),
    val structuralStepMs: Int = 500,
    val svdVocalMean: Float? = null,
    val svdVocalProfile: List<Float> = emptyList()
) {
    fun withLocalKey(localKey: LocalKey?) = copy(key = localKey)

    @JvmOverloads
    fun withSpectral(
        vocalMean: Float,
        vocalProfile: List<Float>,
        centroidHz: Float,
        lowRatio: Float,
        midRatio: Float,
        highRatio: Float,
        structuralFeatures: FloatArray = this.structuralFeatures,
        structuralStepMs: Int = this.structuralStepMs
    ) = copy(
        vocalActivityMean = vocalMean,
        vocalActivityProfile = vocalProfile,
        spectralCentroidHz = centroidHz,
        lowEnergyRatio = lowRatio,
        midEnergyRatio = midRatio,
        highEnergyRatio = highRatio,
        structuralFeatures = structuralFeatures,
        structuralStepMs = structuralStepMs
    )

    internal fun withVocalSvd(svd: VocalSvdModel.Analysis?): BeatAnalysis =
        if (svd == null) this else copy(
            svdVocalMean = svd.vocalMean,
            svdVocalProfile = svd.vocalProfile,
            vocalActivityMean = svd.vocalMean,
            vocalActivityProfile = svd.vocalProfile
        )
}

data class MixTechniqueProfile(
    val techniques: List<String>,
    val eligibility: Boolean,
    val confidence: Float,
    val riskScore: Float,
    val bassSwap: Boolean,
    val filterSweep: Boolean,
    val echoOut: Boolean,
    val vocalDuckDb: Float,
    val harmonicCompatible: Boolean,
    val qualityScore: Float,
    val fallbackStrategy: MixPlanKind
)

enum class MixPlanKind {
    GAPLESS_SEQUENTIAL_ALBUM,
    GAPLESS_REPEAT_ONE,
    BEAT_MATCH,
    PHRASE_MIX,
    ADAPTIVE_FADE,
    SHORT_EQUAL_POWER_FALLBACK,
    CROSSFADE,
    STANDARD_CUT
}

data class AutoMixPlan(
    val kind: MixPlanKind,
    val blendMs: Int,
    val entrySkipMs: Int,
    val initialTempoRatio: Float,
    val effectiveBBpm: Float?,
    val matched: Boolean
)

enum class MixLifecycleState {
    IDLE,
    PREPARING,
    READY,
    MIXING,
    COMPLETED,
    CANCELLED
}

data class MixPrepareToken(
    val fromId: String,
    val toId: String,
    val queueVersion: Long
)

data class FluxBeatResult(
    val bpm: Float?,
    val confidence: Float,
    val beatPhaseMs: Int
)

data class BeatEligibility(
    val missingAnalysis: Boolean,
    val missingTempo: Boolean,
    val weakOutgoingGrid: Boolean,
    val weakIncomingGrid: Boolean,
    val stretchOutsideLimit: Boolean,
    val tonalConflict: Boolean,
    val unstableTempo: Boolean
) {
    val eligible get() = !(missingAnalysis || missingTempo || weakOutgoingGrid || weakIncomingGrid ||
        stretchOutsideLimit || tonalConflict || unstableTempo)
}

data class MixPlannerOpts(
    val octaveSafeConf: Boolean = false,
    val extractRhythm: Boolean = false,
    val footeStructuralRefine: Boolean = false,
    val fullTailContext: Boolean = false,
    val localOverlapProfile: Boolean = false,
    val driftBoundedBeatmatch: Boolean = false,
    val contextualCueB: Boolean = false,
    val balancedLocalBassSwap: Boolean = false,
    val fadeAndLocalConfGuard: Boolean = false,
    val safeAmbientCueFallback: Boolean = false,
    val activeZoneRhythm: Boolean = false,
    val strictFallbackCueGate: Boolean = false,
    val conservativeZoneRescue: Boolean = false
) {
    companion object {
        @JvmStatic
        fun baseline(): MixPlannerOpts = MixPlannerOpts()

        @JvmStatic
        fun default(): MixPlannerOpts = baseline()

        @JvmStatic
        fun ablationA(): MixPlannerOpts = MixPlannerOpts(
            octaveSafeConf = true,
            extractRhythm = true,
            footeStructuralRefine = true
        )

        @JvmStatic
        fun ablationAB(): MixPlannerOpts = ablationA().copy(fullTailContext = true)

        @JvmStatic
        fun ablationABC(): MixPlannerOpts = ablationAB().copy(
            localOverlapProfile = true,
            safeAmbientCueFallback = true
        )

        @JvmStatic
        fun ablationD1(): MixPlannerOpts = ablationABC().copy(driftBoundedBeatmatch = true)

        @JvmStatic
        fun ablationD13(): MixPlannerOpts = ablationD1().copy(balancedLocalBassSwap = true)

        @JvmStatic
        fun ablationGGuard(): MixPlannerOpts = ablationD13().copy(
            fadeAndLocalConfGuard = true,
            safeAmbientCueFallback = false
        )

        @JvmStatic
        fun ablationFAmb(): MixPlannerOpts = baseline().copy(safeAmbientCueFallback = true)

        @JvmStatic
        fun ablationGFComb(): MixPlannerOpts = ablationD13().copy(
            fadeAndLocalConfGuard = true,
            safeAmbientCueFallback = true
        )

        @JvmStatic
        fun ablationR1Zone(): MixPlannerOpts = ablationGFComb().copy(activeZoneRhythm = true)

        @JvmStatic
        fun ablationR3Cue(): MixPlannerOpts = ablationGFComb().copy(strictFallbackCueGate = true)

        @JvmStatic
        fun ablationR13(): MixPlannerOpts = ablationR1Zone().copy(strictFallbackCueGate = true)

        @JvmStatic
        fun ablationV5Zone(): MixPlannerOpts = ablationGFComb().copy(conservativeZoneRescue = true)

        @JvmStatic
        fun fromTag(tag: String): MixPlannerOpts = when (tag) {
            "baseline" -> baseline()
            "A" -> ablationA()
            "AB" -> ablationAB()
            "ABC" -> ablationABC()
            "D1" -> ablationD1()
            "D13" -> ablationD13()
            "G_guard" -> ablationGGuard()
            "F_amb" -> ablationFAmb()
            "GF_comb" -> ablationGFComb()
            "R1_zone" -> ablationR1Zone()
            "R3_cue" -> ablationR3Cue()
            "R13" -> ablationR13()
            "V5_zone" -> ablationV5Zone()
            else -> baseline()
        }
    }
}

object AutoMixPlanner {
    // A seek can land past the planned downbeat. Never stretch the outgoing
    // deck beyond its audible tail to finish a stale beat-matched timeline.
    internal fun fitAfterSeek(plan: AutoMixPlan, remainingMs: Long): AutoMixPlan {
        if (plan.blendMs <= 0 || remainingMs >= plan.blendMs) return plan
        val available = remainingMs.coerceAtLeast(0).toInt()
        return plan.copy(
            kind = MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
            blendMs = available,
            initialTempoRatio = 1f,
            matched = false
        )
    }

    fun beatEligibility(tail: BeatAnalysis?, head: BeatAnalysis?): BeatEligibility {
        val bpmA = tail?.bpm
        val bpmB = head?.bpm
        val keyA = tail?.key
        val keyB = head?.key
        return BeatEligibility(
            missingAnalysis = tail == null || head == null,
            missingTempo = bpmA == null || bpmB == null,
            weakOutgoingGrid = tail != null && tail.confidence < 0.65f,
            weakIncomingGrid = head != null && head.confidence < 0.65f,
            stretchOutsideLimit = bpmA != null && bpmB != null && matchBpmRatio(bpmA, bpmB) == null,
            unstableTempo = listOfNotNull(tail?.rhythm?.driftPercent, head?.rhythm?.driftPercent).any { it >= 6f },
            tonalConflict = keyA != null && keyB != null && keyA.confidence >= 0.12 &&
                keyB.confidence >= 0.12 && !keyA.isCompatible(keyB)
        )
    }

    const val PREPARE_LEAD_MS = 45_000L
    const val SILENCE_DB = -60.0f
    const val WINDOW_MS = 10

    @JvmOverloads
    fun estimateBpmWithConfidence(flux: FloatArray, windowMs: Int = WINDOW_MS): FluxBeatResult =
        estimateBpmWithConfidenceOpts(flux, windowMs, MixPlannerOpts.default().octaveSafeConf)

    fun estimateBpmWithConfidenceOpts(
        flux: FloatArray,
        windowMs: Int = WINDOW_MS,
        octaveSafeConf: Boolean = MixPlannerOpts.default().octaveSafeConf
    ): FluxBeatResult {
        if (flux.size < 32 || windowMs <= 0) return FluxBeatResult(null, 0f, 0)
        val minLag = (60_000f / (180f * windowMs)).roundToInt().coerceAtLeast(2)
        val maxLag = (60_000f / (65f * windowMs)).roundToInt().coerceAtMost(flux.size / 2)
        if (maxLag <= minLag) return FluxBeatResult(null, 0f, 0)

        var sum = 0f
        for (v in flux) sum += v
        val mean = sum / flux.size
        val centered = FloatArray(flux.size)
        for (i in flux.indices) {
            centered[i] = (flux[i] - mean).coerceAtLeast(0f)
        }
        val smoothed = if (windowMs <= 10) {
            FloatArray(flux.size) { i ->
                val l = if (i > 0) centered[i - 1] else 0f
                val r = if (i + 1 < centered.size) centered[i + 1] else 0f
                0.25f * l + 0.5f * centered[i] + 0.25f * r
            }
        } else centered
        var totalEnergy = 0f
        for (v in smoothed) totalEnergy += v * v
        if (totalEnergy <= 1e-9f) return FluxBeatResult(null, 0f, 0)

        var bestLag = 0
        var bestScore = 0f
        val correlations = FloatArray(maxLag + 1)
        for (lag in minLag..maxLag) {
            var dot = 0f
            val count = smoothed.size - lag
            for (i in 0 until count) {
                dot += smoothed[i] * smoothed[i + lag]
            }
            val scale = smoothed.size.toFloat() / count.coerceAtLeast(1)
            val norm = (dot / totalEnergy) * sqrt(scale)
            correlations[lag] = norm
            if (norm > bestScore) {
                bestScore = norm
                bestLag = lag
            }
        }
        if (bestLag == 0 || bestScore < 0.14f) {
            return FluxBeatResult(null, bestScore.coerceIn(0f, 1f), 0)
        }
        val shoulder = if (octaveSafeConf) maxOf(4, bestLag / 8) else 2
        var secondScore = 0f
        for (lag in minLag..maxLag) {
            if (abs(lag - bestLag) <= shoulder) continue
            if (octaveSafeConf) {
                val r = lag.toFloat() / bestLag.toFloat()
                if (r in 0.44f..0.56f || r in 0.63f..0.78f || r in 1.28f..1.58f || r in 1.85f..2.15f) continue
            }
            if (correlations[lag] > secondScore) secondScore = correlations[lag]
        }
        val octaveBonus = if (octaveSafeConf) {
            val dCorr = if (bestLag * 2 <= maxLag) correlations[bestLag * 2] else 0f
            val hCorr = if (bestLag / 2 >= minLag) correlations[bestLag / 2] else 0f
            val sesquiLag = (bestLag * 1.5f).roundToInt()
            val sCorr = if (sesquiLag in minLag..maxLag) correlations[sesquiLag] else 0f
            val hPeak = maxOf(dCorr, hCorr, sCorr)
            if (hPeak >= 0.25f) 0.16f * hPeak else 0f
        } else 0f

        // Refine autocorrelation peak using 3-point parabolic interpolation matching Rust src/mix.rs.
        val offset = if (bestLag > minLag && bestLag < maxLag) {
            val left = correlations[bestLag - 1]
            val right = correlations[bestLag + 1]
            val curvature = left - 2f * bestScore + right
            if (curvature < -1e-6f) (0.5f * (left - right) / curvature).coerceIn(-0.5f, 0.5f) else 0f
        } else 0f
        var bpm = 60_000f / ((bestLag + offset) * windowMs)
        while (bpm < 75f) bpm *= 2f
        while (bpm > 175f) bpm *= 0.5f

        val phasePeriod = 60_000f / (bpm * windowMs)
        val bins = phasePeriod.roundToInt().coerceAtLeast(2)
        val phaseBins = FloatArray(bins)
        for (i in smoothed.indices) {
            val rawPh = (i / phasePeriod) % 1f
            val frac = rawPh * bins
            val b0 = floor(frac).toInt()
            val rem = frac - b0
            phaseBins[((b0 % bins) + bins) % bins] += smoothed[i] * (1f - rem)
            phaseBins[(((b0 + 1) % bins) + bins) % bins] += smoothed[i] * rem
        }
        var bestPhaseBin = 0
        var phaseMax = -1f
        var phaseSum = 0f
        for (b in 0 until bins) {
            val v = phaseBins[b]
            phaseSum += v
            if (v > phaseMax) {
                phaseMax = v
                bestPhaseBin = b
            }
        }
        val beatPhaseMs = (bestPhaseBin.toFloat() * phasePeriod * windowMs / bins.toFloat()).roundToInt()
        val phaseBonus = if (octaveSafeConf) {
            val phaseMean = phaseSum / bins
            val phasePeakRatio = if (phaseMean > 1e-9f) phaseMax / phaseMean else 1f
            ((phasePeakRatio - 1.5f) * 0.08f).coerceIn(0f, 0.18f)
        } else 0f

        val margin = (bestScore - secondScore).coerceAtLeast(0f)
        val confidence = if (octaveSafeConf) {
            (bestScore * 0.75f + margin * 0.55f + octaveBonus + phaseBonus).coerceIn(0f, 1f)
        } else {
            (bestScore * 0.80f + margin * 0.55f).coerceIn(0f, 1f)
        }
        return FluxBeatResult(bpm, confidence, beatPhaseMs)
    }

    @JvmOverloads
    fun analyzePcmLevels(levelsDb: FloatArray, windowMs: Int = WINDOW_MS, silenceDb: Float = SILENCE_DB): BeatAnalysis =
        analyzePcmLevelsWithOpts(levelsDb, windowMs, silenceDb, MixPlannerOpts.default())

    fun analyzePcmLevelsWithOpts(
        levelsDb: FloatArray,
        windowMs: Int = WINDOW_MS,
        silenceDb: Float = SILENCE_DB,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): BeatAnalysis = analyzePcmLevelsForEdgeWithOpts(levelsDb, windowMs, silenceDb, false, opts)

    fun analyzePcmLevelsForEdgeWithOpts(
        levelsDb: FloatArray,
        windowMs: Int = WINDOW_MS,
        silenceDb: Float = SILENCE_DB,
        isTail: Boolean = false,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): BeatAnalysis {
        if (levelsDb.isEmpty() || windowMs <= 0) return BeatAnalysis()
        var lead = 0
        while (lead < levelsDb.size && levelsDb[lead] <= silenceDb) lead++
        var trail = 0
        while (trail < levelsDb.size && levelsDb[levelsDb.size - 1 - trail] <= silenceDb) trail++

        val activeEnd = (levelsDb.size - trail).coerceAtLeast(0)
        val flux = FloatArray(levelsDb.size)
        var prev = 0f
        for (i in levelsDb.indices) {
            val db = levelsDb[i]
            val amp = if (db <= -90f) 0f else 10f.pow(db / 20f)
            flux[i] = (amp - prev).coerceAtLeast(0f)
            prev = amp
        }

        val activeLen = (activeEnd - lead.coerceAtMost(activeEnd)).coerceAtLeast(0)
        val naturalFadeMs = if (activeLen >= 16) {
            val midCount = (activeLen / 2).coerceAtLeast(1)
            var bodySum = 0f
            for (i in lead until (lead + midCount)) bodySum += levelsDb[i]
            val bodyAvg = bodySum / midCount
            val fadeThresh = bodyAvg - 8.0f
            var fadedTail = 0
            for (i in (activeEnd - 1) downTo lead.coerceAtMost(activeEnd)) {
                if (levelsDb[i] <= fadeThresh) fadedTail++ else break
            }
            fadedTail * windowMs
        } else 0

        var (bpm, confidence, rawPhase) = estimateBpmWithConfidenceOpts(flux, windowMs, opts.octaveSafeConf)
        val zoneEligible = if (opts.conservativeZoneRescue) confidence < 0.65f else opts.activeZoneRhythm
        if (zoneEligible && (!isTail || naturalFadeMs < 3500) && activeEnd > lead) {
            var zEnd = activeEnd
            if (isTail && activeLen >= 16) {
                val midCount = (activeLen / 2).coerceAtLeast(1)
                var bodySum = 0f
                for (i in lead until (lead + midCount)) bodySum += levelsDb[i]
                val deepThresh = bodySum / midCount - 14.0f
                var deepDrop = 0
                for (i in (activeEnd - 1) downTo lead.coerceAtMost(activeEnd)) {
                    if (levelsDb[i] <= deepThresh) deepDrop++ else break
                }
                val minKeep = (12_000 / windowMs).coerceAtLeast(1)
                if (activeEnd - deepDrop - lead >= minKeep) {
                    zEnd = activeEnd - deepDrop
                }
            }
            val zoneMax = (16_000 / windowMs).coerceAtLeast(1)
            val zoneMin = (10_000 / windowMs).coerceAtLeast(1)
            val zStart = if (isTail) maxOf(lead, zEnd - zoneMax) else lead
            val zStop = if (isTail) zEnd else minOf(activeEnd, lead + zoneMax)
            if (zStop - zStart >= zoneMin) {
                val subFlux = flux.copyOfRange(zStart, zStop)
                val (bz, cz, phz) = estimateBpmWithConfidenceOpts(subFlux, windowMs, opts.octaveSafeConf)
                if (bz != null) {
                    val bg = bpm
                    val tol = if (opts.conservativeZoneRescue) 0.025f else 0.045f
                    val tempoAgrees = bg != null && (
                        abs(bg / maxOf(1f, bz) - 1f) <= tol ||
                        abs((bg * 0.5f) / maxOf(1f, bz) - 1f) <= tol ||
                        abs((bg * 2.0f) / maxOf(1f, bz) - 1f) <= tol
                    )
                    val promote = if (opts.conservativeZoneRescue) {
                        cz >= 0.72f && cz > confidence + 0.08f && (tempoAgrees || cz >= 0.85f)
                    } else {
                        cz > confidence + 0.03f && (tempoAgrees || cz >= 0.78f)
                    }
                    if (promote) {
                        bpm = bz
                        confidence = cz
                        rawPhase = zStart * windowMs + phz
                    }
                }
            }
        }
        val beatPeriodMs = if (bpm != null && bpm > 0f) (60_000f / bpm).roundToInt() else 0
        val phaseNorm = if (beatPeriodMs > 0) rawPhase % beatPeriodMs else 0

        // Linear power average over the first/last second of audible programme.
        fun edgePowerDb(start: Int, stop: Int): Float? {
            if (stop <= start) return null
            var power = 0.0
            for (i in start until stop) power += 10.0.pow(levelsDb[i] / 10.0)
            return (10.0 * log10((power / (stop - start)).coerceAtLeast(1e-12))).toFloat()
        }
        val edgeWindows = (1000 / windowMs).coerceAtLeast(1)
        val rhythm = if (opts.extractRhythm && beatPeriodMs > 0) measureRhythm(levelsDb, flux, windowMs,
            60_000f / requireNotNull(bpm), phaseNorm) else null
        return BeatAnalysis(
            rhythm = rhythm,
            waveform = (0 until minOf(128, levelsDb.size)).map { i ->
                val bins = minOf(128, levelsDb.size)
                val start = i * levelsDb.size / bins
                val end = (i + 1) * levelsDb.size / bins
                var peak = -120f
                for (at in start until end) peak = maxOf(peak, levelsDb[at])
                10f.pow(peak / 20f).coerceIn(0f, 1f)
            },
            startRmsDb = edgePowerDb(lead, minOf(activeEnd, lead + edgeWindows)),
            endRmsDb = edgePowerDb(maxOf(lead, activeEnd - edgeWindows), activeEnd),
            bpm = bpm,
            confidence = confidence,
            beatPhaseMs = phaseNorm,
            beatPeriodMs = beatPeriodMs,
            leadingSilenceMs = lead * windowMs,
            trailingSilenceMs = trail * windowMs,
            naturalFadeMs = naturalFadeMs
        )
    }

    fun isSequentialAlbumPair(curr: TrackItem?, next: TrackItem?, shuffled: Boolean): Boolean {
        if (shuffled || curr == null || next == null || curr.id == next.id) return false
        val albA = curr.album?.trim()?.lowercase().orEmpty()
        val albB = next.album?.trim()?.lowercase().orEmpty()
        if (albA.isEmpty() || albA != albB) return false
        return curr.artist.trim().equals(next.artist.trim(), ignoreCase = true)
    }

    fun matchBpmRatio(bpmA: Float, bpmB: Float): Pair<Float, Float>? {
        if (bpmA !in 60f..190f || bpmB !in 60f..190f) return null
        val candidates = floatArrayOf(bpmA, bpmA * 0.5f, bpmA * 2.0f)
        var bestRatio = 0f
        var bestEff = 0f
        var bestDelta = Float.MAX_VALUE
        for (target in candidates) {
            val ratio = target / bpmB
            if (ratio in 0.96f..1.04f) {
                val delta = abs(ratio - 1f)
                if (delta < bestDelta) {
                    bestDelta = delta
                    bestRatio = ratio
                    bestEff = target
                }
            }
        }
        return if (bestDelta < Float.MAX_VALUE) bestRatio to bestEff else null
    }

    fun automixTransitionMs(baseMs: Int, naturalFadeMs: Int, bpm: Float?): Int {
        val target = baseMs.coerceIn(3500, 9500).toFloat()
        if (naturalFadeMs >= 4200) {
            return naturalFadeMs.coerceIn(3500, 4800)
        }
        if (bpm != null && bpm in 65f..180f) {
            val beatMs = 60_000f / bpm
            var bestMs = target
            var bestDist = Float.MAX_VALUE
            for (beats in floatArrayOf(4f, 8f, 12f, 16f)) {
                val cand = beats * beatMs
                if (cand in 3800f..9500f) {
                    val d = abs(cand - target)
                    if (d < bestDist) {
                        bestDist = d
                        bestMs = cand
                    }
                }
            }
            return bestMs.roundToInt().coerceIn(3500, 9500)
        }
        return target.roundToInt().coerceIn(4000, 8000)
    }

    internal data class PhraseDecision(val rejection: String?, val plan: AutoMixPlan? = null)

    internal data class OverlapMetrics(
        val totalCost: Float,
        val vocalOverlapTerm: Float,
        val chromaConflictTerm: Float,
        val bassConflictTerm: Float,
        val rmsDeltaTerm: Float,
        val vocalActivityOverlap: Float,
        val harmonicCompatibility: Float,
        val energyCompatibility: Float,
        val bassClash: Float
    )

    private data class PhraseEvaluation(
        val decision: PhraseDecision,
        val diagnostics: PhraseSearchDiagnostics?
    )

    @JvmOverloads
    fun phraseRejection(
        a: BeatAnalysis,
        b: BeatAnalysis,
        remainingMs: Long,
        maxCueMs: Int,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): String {
        if (!beatEligibility(a, b).eligible) return "beat_prerequisite_rejected"
        val bpm = requireNotNull(a.bpm)
        val (ratio, effBpm) = matchBpmRatio(bpm, requireNotNull(b.bpm)) ?: return "stretch_limit"
        return evaluatePhraseSearch(a, b, ratio, bpm, effBpm, remainingMs, maxCueMs, collectDiagnostics = false, opts = opts)
            .decision.rejection ?: "selected"
    }

    @JvmOverloads
    fun diagnosePhraseSearch(
        a: BeatAnalysis?,
        b: BeatAnalysis?,
        remainingMs: Long,
        maxCueMs: Int = 8000,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): PhraseSearchDiagnostics {
        if (a == null || b == null) {
            return PhraseSearchDiagnostics(pairEligible = false, gateRejectionReason = "missing_analysis")
        }
        val bpmA = a.bpm
        val bpmB = b.bpm
        val matched = if (bpmA != null && bpmB != null) matchBpmRatio(bpmA, bpmB) else null
        val ratio = matched?.first ?: 1f
        val effBpm = matched?.second ?: bpmA ?: 0f
        return requireNotNull(
            evaluatePhraseSearch(a, b, ratio, bpmA ?: 0f, effBpm, remainingMs, maxCueMs, collectDiagnostics = true, opts = opts).diagnostics
        )
    }

    private fun assessPhrase(
        a: BeatAnalysis, b: BeatAnalysis, ratio: Float, bpm: Float,
        remainingMs: Long, maxCueMs: Int, effBpm: Float = bpm,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): PhraseDecision =
        evaluatePhraseSearch(a, b, ratio, bpm, effBpm, remainingMs, maxCueMs, collectDiagnostics = false, opts = opts).decision

    private fun evaluatePhraseSearch(
        a: BeatAnalysis,
        b: BeatAnalysis,
        ratio: Float,
        bpmA: Float,
        effBpm: Float,
        remainingMs: Long,
        maxCueMs: Int,
        collectDiagnostics: Boolean,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): PhraseEvaluation {
        val elig = beatEligibility(a, b)
        val rawBpmA = a.bpm
        val rawBpmB = b.bpm
        val octaveFactor = if (rawBpmA != null && rawBpmA > 0f && effBpm > 0f) effBpm / rawBpmA else 1f
        val tail = a.rhythm
        val head = b.rhythm
        val meterA = tail?.meter
        val meterB = head?.meter
        val dbConfA = tail?.downbeatConfidence ?: 0f
        val dbConfB = head?.downbeatConfidence ?: 0f
        val meterConfA = tail?.meterConfidence ?: 0f
        val meterConfB = head?.meterConfidence ?: 0f
        val phraseConfA = tail?.phraseConfidence ?: 0f
        val phraseConfB = head?.phraseConfidence ?: 0f
        val rawTailLen = remainingMs - a.sliceStartMs
        val tailLength = if (!opts.fullTailContext && a.sliceStartMs == 0L && rawTailLen >= 0L) minOf(rawTailLen, 16_000L) else rawTailLen
        val tailEnd = tailLength
        val activeTailEnd = (tailEnd - a.trailingSilenceMs).coerceAtLeast(0L)

        // Half-time / double-time bar-tempo check validates b.bpm * ratio against the matched
        // effective BPM target (bpmA * octaveFactor, where octaveFactor in {0.5, 1.0, 2.0}).
        val barTempoTarget = if (bpmA > 0f) bpmA * octaveFactor else effBpm
        val gateReason = when {
            collectDiagnostics && !elig.eligible -> "beat_prerequisite_rejected"
            rawBpmA == null || rawBpmB == null || bpmA <= 0f -> "missing_tempo"
            collectDiagnostics && matchBpmRatio(rawBpmA, rawBpmB) == null -> "stretch_limit"
            barTempoTarget <= 0f || abs(rawBpmB * ratio / barTempoTarget - 1f) > 0.05f -> "different_bar_tempo"
            tail == null -> "missing_outgoing_rhythm"
            head == null -> "missing_incoming_rhythm"
            meterA == null -> "missing_outgoing_meter"
            meterB == null -> "missing_incoming_meter"
            meterA != meterB -> "meter_mismatch"
            minOf(dbConfA, dbConfB) < 0.45f -> "low_downbeat_confidence"
            minOf(meterConfA, meterConfB) < 0.35f -> "low_meter_confidence"
            minOf(phraseConfA, phraseConfB) < 0.40f -> "low_phrase_confidence"
            tailLength < 0L -> "outgoing_end_before_analysis_slice"
            else -> null
        }

        if ((gateReason != null && !collectDiagnostics) || tail == null || head == null || rawBpmA == null || rawBpmB == null || bpmA <= 0f) {
            val diag = if (!collectDiagnostics) null else PhraseSearchDiagnostics(
                pairEligible = false,
                gateRejectionReason = gateReason,
                bpmA = rawBpmA,
                bpmB = rawBpmB,
                tempoRatio = ratio,
                effectiveBpmB = effBpm.takeIf { it > 0f },
                octaveFactor = octaveFactor,
                beatConfidenceA = a.confidence,
                beatConfidenceB = b.confidence,
                downbeatConfidenceA = dbConfA,
                downbeatConfidenceB = dbConfB,
                meterA = meterA,
                meterB = meterB,
                meterConfidenceA = meterConfA,
                meterConfidenceB = meterConfB,
                phraseConfidenceA = phraseConfA,
                phraseConfidenceB = phraseConfB,
                tailEndMs = tailEnd,
                effectiveTailEndMs = activeTailEnd,
                trailingSilenceMs = a.trailingSilenceMs,
                leadingSilenceMs = b.leadingSilenceMs,
                naturalFadeMs = a.naturalFadeMs,
                outgoingDownbeatsMs = tail?.downbeatsMs ?: emptyList(),
                incomingDownbeatsMs = head?.downbeatsMs ?: emptyList(),
                outgoingSectionChangesMs = tail?.sectionChangesMs ?: emptyList(),
                incomingSectionRisesMs = head?.sectionRisesMs ?: emptyList()
            )
            return PhraseEvaluation(PhraseDecision(gateReason), diag)
        }

        val meter = meterA ?: 4
        val tolerance = (a.beatPeriodMs / 4).coerceIn(80, 180)
        val maxCue = if (opts.fullTailContext) minOf(maxCueMs, 16000) else minOf(maxCueMs, 7500)
        val barDurationA = meter * 60000f / bpmA
        val barDurationB = (meterB ?: meter) * 60000f / rawBpmB

        // Observed bar duration near tail absorbs integer-IBI quantization drift across multi-bar spans.
        val tailBarIntervals = tail.downbeatsMs.zipWithNext { x, y -> (y - x).toFloat() }
            .filter { it in (barDurationA * 0.92f)..(barDurationA * 1.08f) }
        val observedBarDurationA = if (tailBarIntervals.size >= 2) {
            val recent = tailBarIntervals.takeLast(4).sorted()
            recent[recent.size / 2]
        } else barDurationA

        // Anchor outgoing phrase end to the actual musical outro boundary (activeTailEnd snapped to
        // the last audible downbeat/bar) instead of raw silence-padded tailEnd.
        val lastAudibleDb = tail.downbeatsMs.lastOrNull { it <= activeTailEnd }
        var nextBarAfterSnapped = activeTailEnd
        val snappedEnd = if (lastAudibleDb != null) {
            var pos = lastAudibleDb.toFloat()
            while ((pos + observedBarDurationA).roundToInt() <= activeTailEnd) {
                pos += observedBarDurationA
            }
            nextBarAfterSnapped = (pos + observedBarDurationA).roundToInt().toLong()
            pos.roundToInt().toLong()
        } else activeTailEnd
        val outAnchors = LinkedHashSet<Long>(2)
        if (activeTailEnd > 0L && abs(nextBarAfterSnapped - activeTailEnd) <= tolerance) {
            outAnchors.add(activeTailEnd)
        }
        if (snappedEnd > 0L) outAnchors.add(snappedEnd)
        if (activeTailEnd > 0L && (abs(activeTailEnd - snappedEnd) <= tolerance * 2L ||
                abs(nextBarAfterSnapped - activeTailEnd) <= tolerance * 2L)) {
            outAnchors.add(activeTailEnd)
        }
        val primaryOutEnd = outAnchors.firstOrNull() ?: activeTailEnd

        // Equivalent phrase spans: 1..32 bars within [2400..24000] ms (1-bar breakdown/outro allowed at
        // slow tempos / double-time >= 2400ms; 4/8-bar phrases get slight ranking priority).
        val barMultiples = intArrayOf(1, 2, 4, 8, 16, 32)
        val nominalSpanDurations = barMultiples.map { it to (it * barDurationA).roundToInt() }
        val observedSpanDurations = barMultiples.map { it to (it * observedBarDurationA).roundToInt() }

        fun localTempoNear(ev: RhythmEvidence, ms: Int, fallback: Float): Float {
            if (ev.localTempoBpm.isEmpty()) return fallback
            if (ev.observedBeatsMs.size < 5) return ev.localTempoBpm.average().toFloat()
            var bestIdx = 0
            var bestDist = Int.MAX_VALUE
            for (k in ev.localTempoBpm.indices) {
                val beatIdx = (k * 2 + 2).coerceIn(0, ev.observedBeatsMs.lastIndex)
                val d = abs(ev.observedBeatsMs[beatIdx] - ms)
                if (d < bestDist) {
                    bestDist = d
                    bestIdx = k
                }
            }
            return ev.localTempoBpm[bestIdx]
        }

        fun roleNear(ev: RhythmEvidence, ms: Int): String? =
            ev.sectionBoundaries.minByOrNull { abs(it.timeMs - ms) }
                ?.takeIf { abs(it.timeMs - ms) <= tolerance }?.role?.name

        val beatConf = minOf(a.confidence, b.confidence)
        val dbConf = minOf(dbConfA, dbConfB)
        val ka = a.key
        val kb = b.key
        val keyCompatible = ka == null || kb == null || ka.confidence < 0.12 || kb.confidence < 0.12 || ka.isCompatible(kb)
        val driftPenalty = (maxOf(tail.driftPercent ?: 0f, head.driftPercent ?: 0f) / 6f).coerceIn(0f, 1f)
        val stretchPenalty = (abs(ratio - 1f) / 0.04f).coerceIn(0f, 1f)

        data class RawCandidate(
            val diag: PhraseCandidateDiagnostic?,
            val passedFilters: Boolean,
            val cost: Float,
            val durationMs: Int,
            val cueMs: Int,
            val outEndMs: Long
        )

        val rawCandidates = if (collectDiagnostics) ArrayList<RawCandidate>() else null
        var bestIdx = -1
        var bestCost = Float.POSITIVE_INFINITY
        var bestDuration = 0
        var bestCue = 0
        var bestOutEnd = primaryOutEnd

        for (outCue in tail.downbeatsMs) {
            val ssmBoundaryA = tail.sectionChangesMs.any { abs(it - outCue) <= tolerance }
            val instrumentalOutroA = outCue >= activeTailEnd - maxOf(a.naturalFadeMs, (barDurationA * 4).roundToInt()) &&
                (a.naturalFadeMs >= 2000 || (
                    a.vocalActivityProfile.take(outCue / 500).any { it >= 0.45f } &&
                    a.vocalActivityProfile.drop(outCue / 500).let { rem -> rem.isNotEmpty() && rem.average() < 0.35 }
                ))
            val isBoundaryA = ssmBoundaryA || instrumentalOutroA
            val roleA = roleNear(tail, outCue) ?: if (instrumentalOutroA) "INSTRUMENTAL_TAIL" else null
            val localTempA = localTempoNear(tail, outCue, bpmA)

            // Pick the best snapped musical outro anchor for this outCue (preferring snapped bar end).
            var chosenOutEnd = primaryOutEnd
            var bestAnchorErr = Int.MAX_VALUE
            var bestBarsCount = 4
            var bestAnchorDuration = chosenOutEnd - outCue
            for (anchorEnd in outAnchors) {
                val dur = anchorEnd - outCue
                if (dur <= 0L) continue
                for (mIdx in barMultiples.indices) {
                    val bars = barMultiples[mIdx]
                    val nomErr = abs(nominalSpanDurations[mIdx].second - dur.toInt())
                    val obsErr = abs(observedSpanDurations[mIdx].second - dur.toInt())
                    val err = minOf(nomErr, obsErr)
                    if (err < bestAnchorErr || (err == bestAnchorErr && anchorEnd == snappedEnd)) {
                        bestAnchorErr = err
                        bestBarsCount = bars
                        chosenOutEnd = anchorEnd
                        bestAnchorDuration = dur
                    }
                }
            }
            val duration = bestAnchorDuration
            val barErr = bestAnchorErr
            val spanPrefTerm = when (bestBarsCount) {
                4, 8 -> 0.00f
                2, 16 -> 0.02f
                else -> 0.06f
            }

            for (cue in head.downbeatsMs) {
                val localTempB = localTempoNear(head, cue, rawBpmB)
                val firstBar = cue == head.downbeatsMs.firstOrNull() && cue <= b.leadingSilenceMs + 900
                val isRise = head.sectionRisesMs.any { abs(it - cue) <= tolerance }
                val isBreakdownEntry = head.sectionBoundaries.any {
                    abs(it.timeMs - cue) <= tolerance && it.role == SectionRole.BREAKDOWN
                }
                val isBoundaryB = firstBar || isRise || isBreakdownEntry
                val roleB = roleNear(head, cue) ?: if (firstBar) "FIRST_BAR" else null
                val audibleSkip = (cue - b.leadingSilenceMs).coerceAtLeast(0)

                // Check vocal blocks strictly BEFORE cue (0 until cue / 500) so vocals starting AT cue
                // are never flagged as skipped; allow <=1 beat pickup into bar 1 when only heuristic
                // spectral tracker is available, while preserving full ML SVD & >900ms vocal protection.
                val preCueBlocks = (cue / 500).coerceAtLeast(0)
                val hasSvd = b.svdVocalProfile.isNotEmpty()
                val crossedVocal = if (audibleSkip <= 0) {
                    false
                } else if (hasSvd) {
                    b.svdVocalProfile.take(preCueBlocks).any { it >= 0.58f }
                } else if (firstBar && audibleSkip <= minOf(900, b.beatPeriodMs.coerceAtLeast(300) + 100)) {
                    false
                } else {
                    b.vocalActivityProfile.take(preCueBlocks).any { it >= 0.58f }
                }

                val step = b.structuralStepMs
                val preCueSteps = if (step > 0) cue / step else 0
                val crossedMusicThresh = if (opts.fullTailContext) -26f else -35f
                val crossedMusic = step > 0 && (0 until minOf(preCueSteps, b.structuralFeatures.size / 16))
                    .any { b.structuralFeatures[it * 16 + 15] > crossedMusicThresh }
                val contentProtectedSkip = audibleSkip > 0 && (crossedVocal ||
                    (audibleSkip > 900 && (crossedMusic || b.structuralFeatures.isEmpty())))

                val errTerm = 0.25f * barErr / tolerance.toFloat()
                val skipTerm = 0.15f * audibleSkip / 7500f
                val localTempoDelta = abs(localTempB * ratio / (localTempA * octaveFactor) - 1f)
                val localTempoTerm = (localTempoDelta * 2f).coerceIn(0f, 0.2f)

                val candidateReject = when {
                    gateReason != null -> gateReason
                    duration < 2400L -> "duration_below_2400ms"
                    duration > 24000L -> "duration_above_24000ms"
                    !isBoundaryA -> "outgoing_cue_not_section_boundary"
                    barErr > tolerance -> "duration_not_bar_multiple"
                    cue < b.leadingSilenceMs -> "incoming_cue_in_leading_silence"
                    cue > maxCue -> "incoming_cue_exceeds_buffer"
                    !isBoundaryB -> "incoming_cue_not_section_rise_or_first_bar"
                    contentProtectedSkip && crossedVocal -> "incoming_skip_crosses_vocal"
                    contentProtectedSkip -> "incoming_skip_crosses_music"
                    else -> null
                }

                val passed = candidateReject == null
                if (!passed && !collectDiagnostics) continue

                val metrics = if (duration > 0L) {
                    phraseOverlapMetrics(a, b, outCue, cue, duration.toInt().coerceAtMost(24000), ratio, keyCompatible)
                } else {
                    OverlapMetrics(0f, 0f, 0f, 0f, 0f, 0f, if (keyCompatible) 1f else 0f, 0.5f, 0f)
                }
                val totalCost = metrics.totalCost + errTerm + skipTerm + spanPrefTerm + localTempoTerm

                if (collectDiagnostics && rawCandidates != null) {
                    val contentPres = if (contentProtectedSkip) 0f else (1f - audibleSkip / 7500f).coerceIn(0f, 1f)
                    val artifacts = (0.45f * stretchPenalty + 0.30f * driftPenalty + 0.25f * metrics.bassClash).coerceIn(0f, 1f)
                    val scoreMap = linkedMapOf(
                        "vocalOverlapTerm" to metrics.vocalOverlapTerm,
                        "chromaConflictTerm" to metrics.chromaConflictTerm,
                        "bassConflictTerm" to metrics.bassConflictTerm,
                        "rmsDeltaTerm" to metrics.rmsDeltaTerm,
                        "barDurationErrorTerm" to errTerm,
                        "audibleSkipTerm" to skipTerm,
                        "spanPreferenceTerm" to spanPrefTerm,
                        "localTempoTerm" to localTempoTerm,
                        "totalCost" to totalCost,
                        "barDurationErrorMs" to barErr.toFloat(),
                        "audibleSkipMs" to audibleSkip.toFloat(),
                        "matchedBarsA" to bestBarsCount.toFloat(),
                        "outAnchorEndMs" to chosenOutEnd.toFloat()
                    )
                    val diag = PhraseCandidateDiagnostic(
                        outgoingCueMs = outCue,
                        incomingCueMs = cue,
                        overlapDurationMs = duration.toInt(),
                        localTempoA = localTempA,
                        localTempoB = localTempB,
                        barDurationA = barDurationA,
                        barDurationB = barDurationB,
                        beatConfidence = beatConf,
                        downbeatConfidence = dbConf,
                        meterA = meterA,
                        meterB = meterB,
                        phraseBoundaryA = isBoundaryA,
                        phraseBoundaryB = isBoundaryB,
                        sectionRoleA = roleA,
                        sectionRoleB = roleB,
                        vocalActivityOverlap = metrics.vocalActivityOverlap,
                        harmonicCompatibility = metrics.harmonicCompatibility,
                        energyCompatibility = metrics.energyCompatibility,
                        contentPreservation = contentPres,
                        estimatedArtifacts = artifacts,
                        scoreComponents = scoreMap,
                        accepted = false,
                        rejectionReason = candidateReject
                    )
                    val idx = rawCandidates.size
                    rawCandidates.add(RawCandidate(diag, passed, totalCost, duration.toInt(), cue, chosenOutEnd))
                    if (passed && totalCost < bestCost) {
                        bestCost = totalCost
                        bestIdx = idx
                        bestDuration = duration.toInt()
                        bestCue = cue
                        bestOutEnd = chosenOutEnd
                    }
                } else if (passed && totalCost < bestCost) {
                    bestCost = totalCost
                    bestDuration = duration.toInt()
                    bestCue = cue
                    bestOutEnd = chosenOutEnd
                    bestIdx = 0
                }
            }
        }

        val plan = if (bestIdx >= 0 && gateReason == null) {
            AutoMixPlan(MixPlanKind.PHRASE_MIX, bestDuration, bestCue, ratio, effBpm.takeIf { it > 0f } ?: bpmA, true)
        } else null
        val effectiveReason = gateReason ?: if (plan == null) "no_aligned_section_within_buffer" else null

        val finalDiagnostics = if (!collectDiagnostics || rawCandidates == null) null else {
            val finalCandidates = rawCandidates.mapIndexed { idx, item ->
                when {
                    idx == bestIdx && gateReason == null -> item.diag!!.copy(accepted = true, rejectionReason = null)
                    item.passedFilters -> item.diag!!.copy(accepted = false, rejectionReason = "outscored_by_better_candidate")
                    else -> item.diag!!
                }
            }
            PhraseSearchDiagnostics(
                pairEligible = gateReason == null,
                gateRejectionReason = effectiveReason,
                candidates = finalCandidates,
                bpmA = rawBpmA,
                bpmB = rawBpmB,
                tempoRatio = ratio,
                effectiveBpmB = effBpm.takeIf { it > 0f },
                octaveFactor = octaveFactor,
                beatConfidenceA = a.confidence,
                beatConfidenceB = b.confidence,
                downbeatConfidenceA = dbConfA,
                downbeatConfidenceB = dbConfB,
                meterA = meterA,
                meterB = meterB,
                meterConfidenceA = meterConfA,
                meterConfidenceB = meterConfB,
                phraseConfidenceA = phraseConfA,
                phraseConfidenceB = phraseConfB,
                tailEndMs = tailEnd,
                effectiveTailEndMs = bestOutEnd,
                trailingSilenceMs = a.trailingSilenceMs,
                leadingSilenceMs = b.leadingSilenceMs,
                naturalFadeMs = a.naturalFadeMs,
                outgoingDownbeatsMs = tail.downbeatsMs,
                incomingDownbeatsMs = head.downbeatsMs,
                outgoingSectionChangesMs = tail.sectionChangesMs,
                incomingSectionRisesMs = head.sectionRisesMs,
                selectedPlanKind = plan?.kind?.name,
                selectedBlendMs = plan?.blendMs ?: 0,
                selectedEntrySkipMs = plan?.entrySkipMs ?: 0,
                selectedTempoRatio = plan?.initialTempoRatio ?: ratio
            )
        }
        return PhraseEvaluation(PhraseDecision(effectiveReason, plan), finalDiagnostics)
    }

    // These costs are heuristics over local PCM descriptors.
    private fun phraseOverlapCost(
        a: BeatAnalysis, b: BeatAnalysis, outCue: Int, cue: Int, duration: Int, ratio: Float
    ): Float = phraseOverlapMetrics(a, b, outCue, cue, duration, ratio, true).totalCost

    private fun phraseOverlapMetrics(
        a: BeatAnalysis, b: BeatAnalysis, outCue: Int, cue: Int, duration: Int, ratio: Float, keyCompatible: Boolean
    ): OverlapMetrics {
        fun index(analysis: BeatAnalysis, ms: Int): Int {
            val step = analysis.structuralStepMs
            return if (step > 0 && ms / step < analysis.structuralFeatures.size / 16) ms / step * 16 else -1
        }

        var vocalTerm = 0f
        var chromaTerm = 0f
        var bassTerm = 0f
        var rmsTerm = 0f
        var rawVocalOverlap = 0f
        var rawChromaSimSum = 0f
        var chromaSamples = 0
        var rawRmsDiffSum = 0f
        var rmsSamples = 0
        var rawBassSum = 0f

        repeat(12) { sample ->
            val t = (sample + 0.5f) / 12f
            val elapsed = duration * t
            val at = outCue + elapsed.toInt()
            val bt = cue + (elapsed * ratio).toInt()
            val vocalA = a.vocalActivityProfile.getOrElse(at / 500) { a.vocalActivityMean }
            val vocalB = b.vocalActivityProfile.getOrElse(bt / 500) { b.vocalActivityMean }
            val overlap = 4f * t * (1f - t)
            val vMin = minOf(vocalA, vocalB)
            rawVocalOverlap += vMin
            vocalTerm += 0.65f * overlap * vMin
            val ia = index(a, at)
            val ib = index(b, bt)
            if (ia >= 0 && ib >= 0) {
                val x = a.structuralFeatures
                val y = b.structuralFeatures
                var dot = 0f
                var normA = 0f
                var normB = 0f
                for (pitch in 0 until 12) {
                    val left = x[ia + pitch]
                    val right = y[ib + pitch]
                    dot += left * right
                    normA += left * left
                    normB += right * right
                }
                val magnitude = sqrt(normA * normB)
                if (magnitude > 1e-6f) {
                    val sim = (dot / magnitude).coerceIn(0f, 1f)
                    rawChromaSimSum += sim
                    chromaSamples++
                    chromaTerm += 0.22f * overlap * (1f - sim)
                }
                val bassMin = minOf(x[ia + 12], y[ib + 12])
                rawBassSum += bassMin
                bassTerm += 0.15f * overlap * bassMin
                val rmsDiff = abs(x[ia + 15] - y[ib + 15])
                rawRmsDiffSum += rmsDiff
                rmsSamples++
                rmsTerm += 0.12f * overlap * (rmsDiff / 18f).coerceAtMost(1f)
            }
        }
        val vMean = vocalTerm / 12f
        val cMean = chromaTerm / 12f
        val bMean = bassTerm / 12f
        val rMean = rmsTerm / 12f
        val total = vMean + cMean + bMean + rMean
        val chromaCompat = if (chromaSamples > 0) rawChromaSimSum / chromaSamples else 0.7f
        val harmonicCompat = if (keyCompatible) chromaCompat else (chromaCompat * 0.25f)
        val energyCompat = if (rmsSamples > 0) {
            (1f - (rawRmsDiffSum / rmsSamples) / 18f).coerceIn(0f, 1f)
        } else {
            val outDb = a.endRmsDb
            val inDb = b.startRmsDb
            if (outDb != null && inDb != null) (1f - abs(outDb - inDb) / 18f).coerceIn(0f, 1f) else 0.5f
        }
        return OverlapMetrics(
            totalCost = total,
            vocalOverlapTerm = vMean,
            chromaConflictTerm = cMean,
            bassConflictTerm = bMean,
            rmsDeltaTerm = rMean,
            vocalActivityOverlap = (rawVocalOverlap / 12f).coerceIn(0f, 1f),
            harmonicCompatibility = harmonicCompat.coerceIn(0f, 1f),
            energyCompatibility = energyCompat,
            bassClash = (rawBassSum / 12f).coerceIn(0f, 1f)
        )
    }

    fun fixedFadeRejection(tail: BeatAnalysis?, head: BeatAnalysis?): String? {
        val outDb = tail?.endRmsDb ?: return "missing_outgoing_energy"
        val inDb = head?.startRmsDb ?: return "missing_incoming_energy"
        return when {
            minOf(outDb, inDb) <= -30f -> "sparse_edge_prefers_adaptive"
            abs(outDb - inDb) > 6f -> "energy_mismatch"
            tail.naturalFadeMs >= 3500 -> "long_natural_fade"
            else -> null
        }
    }

    /**
     * Generalized multi-candidate fallback selector using local edge energy, vocal activity,
     * intro/outro structure, tempo/key/spectral compatibility, and content preservation.
     */
    internal fun selectBestFallbackPlan(
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        silenceSkip: Int,
        naturalFade: Int,
        capBlend: (Int) -> Int,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): AutoMixPlan {
        val outgoingDb = tailA?.endRmsDb
        val incomingDb = headB?.startRmsDb
        if (outgoingDb == null || incomingDb == null) {
            val fallbackMs = if (naturalFade >= 3500) 3500 else 4200
            return AutoMixPlan(
                kind = MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
                blendMs = capBlend(fallbackMs),
                entrySkipMs = silenceSkip,
                initialTempoRatio = 1f,
                effectiveBBpm = tailA?.bpm,
                matched = false
            )
        }

        val minEdgeDb = minOf(outgoingDb, incomingDb)
        val energyDeltaDb = abs(outgoingDb - incomingDb)
        val sparse = minEdgeDb <= -30f
        val fixedAllowed = fixedFadeRejection(tailA, headB) == null

        val keyA = tailA.key
        val keyB = headB.key
        val tonalConflict = keyA != null && keyB != null &&
            keyA.confidence >= 0.12 && keyB.confidence >= 0.12 && !keyA.isCompatible(keyB)
        val tonalMatch = keyA != null && keyB != null &&
            keyA.confidence >= 0.12 && keyB.confidence >= 0.12 && keyA.isCompatible(keyB)
        val tempoCompat = tailA.bpm != null && headB.bpm != null && matchBpmRatio(tailA.bpm, headB.bpm) != null

        val spectralSim = if (tailA.midEnergyRatio > 0f && headB.midEnergyRatio > 0f) {
            val dot = tailA.lowEnergyRatio * headB.lowEnergyRatio +
                tailA.midEnergyRatio * headB.midEnergyRatio +
                tailA.highEnergyRatio * headB.highEnergyRatio
            val na = sqrt(tailA.lowEnergyRatio * tailA.lowEnergyRatio + tailA.midEnergyRatio * tailA.midEnergyRatio + tailA.highEnergyRatio * tailA.highEnergyRatio)
            val nb = sqrt(headB.lowEnergyRatio * headB.lowEnergyRatio + headB.midEnergyRatio * headB.midEnergyRatio + headB.highEnergyRatio * headB.highEnergyRatio)
            if (na > 1e-5f && nb > 1e-5f) (dot / (na * nb)).coerceIn(0f, 1f) else 0.7f
        } else 0.7f

        val vocalClash = minOf(tailA.vocalActivityMean, headB.vocalActivityMean)
        val strongRhythm = maxOf(tailA.confidence, headB.confidence) >= 0.55f
        val denseRhythmic = minEdgeDb >= -18f && !tempoCompat &&
            ((strongRhythm && maxOf(tailA.lowEnergyRatio, headB.lowEnergyRatio) >= 0.34f) || tonalConflict)
        val density = ((minEdgeDb + 36f) / 24f).coerceIn(0f, 1f)
        val idealAdaptiveMs = (4800f - 3000f * density).roundToInt()
        val safeAmbientCue = if (((opts.safeAmbientCueFallback && sparse) || opts.contextualCueB) &&
            headB.structuralStepMs > 0 && headB.structuralFeatures.size >= 16
        ) {
            var adv = silenceSkip
            val maxAdv = if (opts.strictFallbackCueGate) (if (sparse) 2500 else 1000) else (if (sparse) 3500 else 2500)
            val floorThresh = if (opts.strictFallbackCueGate) (if (sparse) -34f else -36f) else (if (sparse) -28f else -31f)
            val vocLimit = if (opts.strictFallbackCueGate) 0.20f else (if (sparse) 0.35f else 0.30f)
            val steps = headB.structuralFeatures.size / 16
            for (st in (silenceSkip / headB.structuralStepMs) until steps) {
                val tMs = st * headB.structuralStepMs
                if (tMs > maxAdv) break
                val rmsDb = headB.structuralFeatures[st * 16 + 15]
                val voc = headB.vocalActivityProfile.getOrElse(st) { 0f }
                if (voc >= vocLimit || rmsDb > floorThresh) break
                adv = maxOf(adv, tMs)
            }
            adv
        } else silenceSkip

        data class Candidate(val kind: MixPlanKind, val ms: Int, val cue: Int, val score: Double)
        val candidates = ArrayList<Candidate>(10)

        if (fixedAllowed) {
            for (ms in intArrayOf(3000, 4000, 5000)) {
                // Base preference for balanced 4000ms full-entrance Fixed Crossfade when edges are comparable.
                var score = 1.0 - abs(ms - 4000) / 5000.0
                score += 0.25 * (1.0 - (energyDeltaDb / 6.0).coerceIn(0.0, 1.0))
                score += 0.15 * spectralSim
                if (tempoCompat) score += 0.12
                if (tonalMatch) score += 0.10
                if (tonalConflict) score -= 0.45 * (ms / 4000.0)
                if (denseRhythmic) score -= 0.42
                if (vocalClash > 0.45f) score -= 0.40 * (vocalClash - 0.45f) * (ms / 4000.0)
                // Content preservation bonus for keeping entrance intact at cue 0.
                score += 0.22
                candidates.add(Candidate(MixPlanKind.CROSSFADE, ms, 0, score))
            }
        }

        if (sparse) {
            for (ms in intArrayOf(2200, 3000, 4000, 4800)) {
                var score = 0.85 - abs(ms - idealAdaptiveMs) / 3600.0 +
                    0.20 * ((-minEdgeDb - 30f) / 15f).coerceIn(0f, 1f)
                if (opts.localOverlapProfile && naturalFade >= 3500 && ms >= 4000) {
                    score += 0.15
                }
                if (tonalConflict) score -= 0.30 * (ms / 4000.0)
                score += 0.12 * spectralSim
                if (vocalClash > 0.45f) score -= 0.25 * (vocalClash - 0.45f) * (ms / 4000.0)
                candidates.add(Candidate(MixPlanKind.ADAPTIVE_FADE, ms, safeAmbientCue, score))
            }
        } else {
            for (ms in intArrayOf(1800, 2200, 2800)) {
                var score = 0.72 - abs(ms - 2200) / 3000.0
                if (energyDeltaDb > 6f) score += 0.30 * ((energyDeltaDb - 6f) / 12f).coerceIn(0f, 1f)
                if (naturalFade >= 3500) score += 0.20
                if (tonalConflict) score += 0.22
                if (vocalClash > 0.45f) score += 0.20 * (vocalClash - 0.45f)
                if (denseRhythmic) score += 0.52
                else if (fixedAllowed) score -= 0.35 // Prefer smoother Fixed Crossfade when edges match cleanly.
                candidates.add(Candidate(MixPlanKind.SHORT_EQUAL_POWER_FALLBACK, ms, silenceSkip, score))
            }
        }

        val best = candidates.maxBy { it.score }
        return AutoMixPlan(
            kind = best.kind,
            blendMs = capBlend(best.ms),
            entrySkipMs = best.cue,
            initialTempoRatio = 1f,
            effectiveBBpm = tailA.bpm,
            matched = false
        )
    }

    @JvmOverloads
    fun planAutoMix(
        mode: TransitionMode,
        crossfadeSecs: Int,
        repeatOne: Boolean,
        sequentialAlbum: Boolean,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        remainingAMs: Long,
        headBMaxSeekMs: Int = 16000,
        allowBeatSync: Boolean = true
    ): AutoMixPlan = planAutoMixWithOpts(
        mode, crossfadeSecs, repeatOne, sequentialAlbum, tailA, headB,
        remainingAMs, headBMaxSeekMs, allowBeatSync, MixPlannerOpts.default()
    ).let { appleOverlap(it, tailA, headB) }

    // The grid planner owns eligibility, tempo, phase and maximum usable audio.
    internal fun appleOverlap(base: AutoMixPlan, a: BeatAnalysis?, b: BeatAnalysis?): AutoMixPlan {
        if (!base.matched || a == null || b == null) return base
        // Android launches from remaining time. Shortening a phrase moves the selected downbeat.
        if (base.kind == MixPlanKind.PHRASE_MIX) return base
        if ((a.rhythm?.meter ?: 4) != 4 || (b.rhythm?.meter ?: 4) != 4) return base
        val bpm = a.bpm?.takeIf { it.isFinite() && it > 0f } ?: return base
        val ka = a.key?.takeIf { it.confidence >= 0.12 }
        val kb = b.key?.takeIf { it.confidence >= 0.12 }
        val handoff = a.endRmsDb != null && b.startRmsDb != null && b.startRmsDb - a.endRmsDb >= 3f
        val bar = 240000f / bpm
        val limit = if (!handoff && ka != null && kb != null && ka.isCompatible(kb))
            (2 * bar).coerceIn(2000f, 8000f) else bar
        return base.copy(blendMs = minOf(base.blendMs, limit.toInt().coerceAtLeast(1500)))
    }

    fun planAutoMixWithOpts(
        mode: TransitionMode,
        crossfadeSecs: Int,
        repeatOne: Boolean,
        sequentialAlbum: Boolean,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        remainingAMs: Long,
        headBMaxSeekMs: Int = 16000,
        allowBeatSync: Boolean = true,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): AutoMixPlan {
        if (repeatOne) {
            return AutoMixPlan(MixPlanKind.GAPLESS_REPEAT_ONE, 0, 0, 1f, null, false)
        }
        return when (mode) {
            TransitionMode.OFF -> AutoMixPlan(MixPlanKind.STANDARD_CUT, 0, 0, 1f, null, false)
            TransitionMode.CROSSFADE -> {
                val req = crossfadeSecs.coerceIn(1, 12) * 1000
                val blendMs = if (remainingAMs <= 0L) req else req.coerceAtMost(remainingAMs.toInt().coerceAtLeast(500))
                val entrySkip = (headB?.leadingSilenceMs ?: 0).coerceAtMost(headBMaxSeekMs)
                AutoMixPlan(MixPlanKind.CROSSFADE, blendMs, entrySkip, 1f, null, false)
            }
            TransitionMode.AUTOMIX -> {
                if (sequentialAlbum) {
                    return AutoMixPlan(MixPlanKind.GAPLESS_SEQUENTIAL_ALBUM, 0, 0, 1f, null, false)
                }
                val remInt = remainingAMs.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
                fun capBlend(ms: Int): Int = when {
                    remInt == 0 -> ms
                    remInt < 1500 -> remInt
                    else -> ms.coerceAtMost(remInt).coerceAtLeast(1500)
                }
                val silenceSkip = (headB?.leadingSilenceMs ?: 0).coerceAtMost(headBMaxSeekMs)
                val naturalFade = tailA?.naturalFadeMs ?: 0

                val elig = beatEligibility(tailA, headB)
                val beatReady = !(elig.missingAnalysis || elig.missingTempo || elig.weakOutgoingGrid ||
                    elig.weakIncomingGrid || elig.stretchOutsideLimit || elig.unstableTempo)
                val keyCompat = !elig.tonalConflict
                if (allowBeatSync && beatReady && (keyCompat || opts.fullTailContext) && tailA?.bpm != null && headB?.bpm != null) {
                    val matched = matchBpmRatio(tailA.bpm, headB.bpm)
                    if (matched != null) {
                        val (ratio, effBpm) = matched
                        if (keyCompat) {
                            assessPhrase(tailA, headB, ratio, tailA.bpm, remainingAMs, headBMaxSeekMs, effBpm, opts).plan?.let { return it }
                        }
                        val period = headB.beatPeriodMs.coerceIn(1, 1000)
                        val phaseNudge = Math.floorMod(headB.beatPhaseMs - silenceSkip, period)
                        val nearStartCue = silenceSkip + phaseNudge
                        val hasRich = tailA.structuralFeatures.isNotEmpty() || tailA.vocalActivityProfile.isNotEmpty()
                        val guardRejectTonalFade = opts.fadeAndLocalConfGuard && naturalFade >= 3500 && !keyCompat
                        if (!guardRejectTonalFade && headB.beatPeriodMs > 0 && nearStartCue <= headBMaxSeekMs) {
                            if (opts.fullTailContext && hasRich) {
                                val barMsA = 4f * 60_000f / tailA.bpm.coerceAtLeast(60f)
                                val barMsB = 4f * period
                                val aTotMs = if (tailA.structuralStepMs > 0 && tailA.structuralFeatures.size >= 16) {
                                    minOf((tailA.structuralFeatures.size / 16) * tailA.structuralStepMs, remInt)
                                } else remInt
                                val aActEnd = (aTotMs - tailA.trailingSilenceMs).coerceAtLeast(0)
                                val effectiveNearCue = if (opts.contextualCueB && headB.structuralStepMs > 0 && headB.structuralFeatures.size >= 16) {
                                    val steps = headB.structuralFeatures.size / 16
                                    val startSt = silenceSkip / headB.structuralStepMs
                                    var floorEnd = startSt
                                    for (st in startSt until steps) {
                                        val tMs = st * headB.structuralStepMs
                                        if (tMs > 3000) break
                                        val rmsDb = headB.structuralFeatures[st * 16 + 15]
                                        val voc = headB.vocalActivityProfile.getOrElse(st) { 0f }
                                        if (rmsDb <= -34f && voc < 0.25f) floorEnd = st + 1 else break
                                    }
                                    val hasEntry = floorEnd > startSt && floorEnd < steps && headB.structuralFeatures[floorEnd * 16 + 15] > -26f
                                    if (hasEntry) {
                                        val floorMs = minOf(floorEnd * headB.structuralStepMs, headBMaxSeekMs)
                                        val pn = Math.floorMod(headB.beatPhaseMs - floorMs, period)
                                        minOf(floorMs + pn, headBMaxSeekMs)
                                    } else nearStartCue
                                } else nearStartCue

                                val cueCands = ArrayList<Int>(4).apply { add(effectiveNearCue) }
                                for (stepBars in intArrayOf(1, 2, 4)) {
                                    val c = effectiveNearCue + (stepBars * barMsB).roundToInt()
                                    if (c <= minOf(headBMaxSeekMs, 12000)) {
                                        val blocks = c / 500
                                        val vocThresh = if (opts.contextualCueB) 0.35f else 0.45f
                                        val vocSkip = headB.vocalActivityProfile.take(blocks).any { it >= vocThresh }
                                        val loudSkip = headB.structuralStepMs > 0 &&
                                            (0 until minOf(c / headB.structuralStepMs, headB.structuralFeatures.size / 16))
                                                .any { headB.structuralFeatures[it * 16 + 15] > -24f }
                                        val riseAtCue = if (opts.contextualCueB && c <= 10000 && headB.structuralStepMs > 0 && headB.structuralFeatures.size >= 32) {
                                            val idx = c / headB.structuralStepMs
                                            val stepJump = if (idx >= 1 && (idx + 1) * 16 <= headB.structuralFeatures.size) {
                                                headB.structuralFeatures[idx * 16 + 15] - headB.structuralFeatures[(idx - 1) * 16 + 15]
                                            } else 0f
                                            val riseNear = headB.rhythm?.sectionRisesMs?.any { abs(it - c) <= 650 } == true
                                            stepJump >= 2.5f || riseNear
                                        } else false
                                        if (!vocSkip && (!loudSkip || riseAtCue)) cueCands.add(c)
                                    }
                                }

                                fun ovRmsBelowFloor(cueMs: Int, endMs: Int): Boolean {
                                    if (tailA.structuralStepMs <= 0 || tailA.structuralFeatures.size < 16) {
                                        return (tailA.endRmsDb ?: -20f) <= -28f
                                    }
                                    val tot = tailA.structuralFeatures.size / 16
                                    val s0 = (cueMs / tailA.structuralStepMs).coerceIn(0, tot)
                                    val s1 = ((endMs + tailA.structuralStepMs - 1) / tailA.structuralStepMs).coerceIn(0, tot)
                                    var sumDb = 0f; var cnt = 0
                                    for (s in s0 until s1) { sumDb += tailA.structuralFeatures[s * 16 + 15]; cnt++ }
                                    val meanDb = if (cnt > 0) sumDb / cnt else (tailA.endRmsDb ?: -20f)
                                    return meanDb <= -26f
                                }

                                val maxDriftPct = maxOf(tailA.rhythm?.driftPercent ?: 1.5f, headB.rhythm?.driftPercent ?: 1.5f)
                                val tempoDelta = abs(1f - ratio)
                                val minConf = minOf(tailA.confidence, headB.confidence)
                                var bestCost = Float.POSITIVE_INFINITY
                                var bestBm: AutoMixPlan? = null
                                val barChoices = if (keyCompat) intArrayOf(2, 4, 6, 8) else intArrayOf(2, 4)
                                val maxDur = if (keyCompat) 14000 else 5200
                                for (bars in barChoices) {
                                    val rawDur = (bars * barMsA).roundToInt()
                                    if (rawDur !in 2000..maxDur) continue
                                    val predDriftMs = rawDur * (0.225f * tempoDelta + 0.0010f * maxDriftPct + 0.0020f * (1f - minConf))
                                    if (opts.driftBoundedBeatmatch && rawDur > 5200 && (tempoDelta > 0.022f || (bars > 4 && predDriftMs > 55f))) continue
                                    if (opts.fadeAndLocalConfGuard && ((!keyCompat && minConf < 0.72f && predDriftMs > 50f) || predDriftMs > 90f)) continue
                                    val driftPen = if (opts.driftBoundedBeatmatch && bars > 4) minOf(0.12f, predDriftMs / 400f) else 0f
                                    val dur = capBlend(rawDur)
                                    val outCue = (aActEnd - dur).coerceAtLeast(0)
                                    if (opts.fadeAndLocalConfGuard && naturalFade >= 3500 && ovRmsBelowFloor(outCue, aActEnd)) continue
                                    val spanPref = when (bars) { 4, 8 -> 0f; 6 -> 0.015f; else -> 0.03f }
                                    val skipWeight = if (opts.contextualCueB) 0.10f else 0.08f
                                    for (cueB in cueCands) {
                                        val m = phraseOverlapMetrics(tailA, headB, outCue, cueB, dur, ratio, keyCompat)
                                        val cost = m.totalCost + spanPref + skipWeight * ((cueB - silenceSkip).coerceAtLeast(0) / 8000f) + driftPen
                                        if (cost < bestCost) {
                                            bestCost = cost
                                            bestBm = AutoMixPlan(MixPlanKind.BEAT_MATCH, dur, cueB, ratio, effBpm, true)
                                        }
                                    }
                                }
                                if (bestBm != null) return bestBm
                            }
                            if (!opts.fadeAndLocalConfGuard || (keyCompat && naturalFade < 3500)) {
                                val targetBm = if (keyCompat) 8000 else 4200
                                val baseMs = automixTransitionMs(targetBm, naturalFade, effBpm)
                                return AutoMixPlan(
                                    kind = MixPlanKind.BEAT_MATCH,
                                    blendMs = capBlend(baseMs),
                                    entrySkipMs = nearStartCue,
                                    initialTempoRatio = ratio,
                                    effectiveBBpm = effBpm,
                                    matched = true
                                )
                            }
                        }
                    }
                }
                return selectBestFallbackPlan(tailA, headB, silenceSkip, naturalFade, ::capBlend, opts)
            }
        }
    }

    /** Equal-power curve with overlap headroom dip (1 - 0.14 * sin(p * PI)) to avoid clipping. */
    fun automixGains(p: Float): Pair<Float, Float> {
        val t = p.coerceIn(0f, 1f)
        val angle = t * (PI.toFloat() / 2f)
        val headroom = 1f - 0.14f * sin(t * PI.toFloat())
        return (cos(angle) * headroom) to (sin(angle) * headroom)
    }

    // Reserve 2.5 dB before Android's two AudioTrack streams reach the system mixer.
    // This is fixed attenuation, not a true-peak limiter.
    fun playbackLevel(protectHeadroom: Boolean): Float = if (protectHeadroom) 0.7498942f else 1f

    fun playbackGains(plan: AutoMixPlan, progress: Float, protectHeadroom: Boolean): Pair<Float, Float> {
        val level = playbackLevel(protectHeadroom)
        if (progress <= 0f) return level to 0f
        if (progress >= 1f) return 0f to level
        val t = progress
        val (left, right) = if (plan.kind == MixPlanKind.CROSSFADE) {
            val angle = t * (PI.toFloat() / 2f)
            cos(angle) to sin(angle)
        } else automixGains(t)
        if (!protectHeadroom) return left to right
        val trim = level / maxOf(1f, left + right)
        return left * trim to right * trim
    }

    /** Holds deck B at matched tempo through 55% progress, then smoothly glides back to 1.0x. */
    fun automixTempoAt(p: Float, initialRatio: Float): Float {
        val r = initialRatio.coerceIn(0.96f, 1.04f)
        if (abs(r - 1f) < 0.002f) return 1f
        val t = p.coerceIn(0f, 1f)
        if (t <= 0.55f) return r
        val u = ((t - 0.55f) / 0.45f).coerceIn(0f, 1f)
        val smooth = u * u * (3f - 2f * u)
        return r + (1f - r) * smooth
    }

    /** Bounded per-deck loudness matching trim (±3.5 dB) using measured edge RMS levels. */
    fun loudnessMatchTrims(outgoingRmsDb: Float?, incomingRmsDb: Float?): Pair<Float, Float> {
        if (outgoingRmsDb == null || incomingRmsDb == null) return 1f to 1f
        val deltaDb = (outgoingRmsDb - incomingRmsDb).coerceIn(-6f, 6f)
        // Attenuate louder deck slightly and gently lift quieter deck inside ±3.5 dB to preserve headroom.
        val halfDb = (deltaDb * 0.5f).coerceIn(-3.5f, 3.5f)
        val outTrim = 10f.pow((-halfDb).coerceAtMost(0f) / 20f)
        val inTrim = 10f.pow(halfDb.coerceIn(-3.5f, 3.5f) / 20f)
        return outTrim.coerceIn(0.668f, 1f) to inTrim.coerceIn(0.668f, 1.496f)
    }

    /** Computes vocal-aware complementary mid-band ducking (0 to -3.5 dB) without shortening overlap. */
    fun vocalDuckDb(tailA: BeatAnalysis?, headB: BeatAnalysis?): Float {
        val outVocal = tailA?.svdVocalMean ?: tailA?.vocalActivityMean ?: 0f
        val inVocal = headB?.svdVocalMean ?: headB?.vocalActivityMean ?: 0f
        val collision = minOf(outVocal, inVocal)
        if (collision < 0.35f) return 0f
        return -((collision - 0.35f) / 0.65f).coerceIn(0f, 1f) * 3.5f
    }

    private fun localWindowVocalAndLow(a: BeatAnalysis?, startMs: Int, spanMs: Int, fallbackLow: Float): Pair<Float, Float> {
        if (a == null) return 0f to fallbackLow
        val vDef = a.svdVocalMean ?: a.vocalActivityMean
        val endMs = startMs + spanMs.coerceAtLeast(500)
        val prof = if (a.svdVocalProfile.isNotEmpty()) a.svdVocalProfile else a.vocalActivityProfile
        var vSum = 0f; var vCnt = 0
        if (prof.isNotEmpty()) {
            for (idx in (startMs / 500).coerceIn(0, prof.size) until ((endMs + 499) / 500).coerceIn(0, prof.size)) {
                vSum += prof[idx]; vCnt++
            }
        }
        val locV = if (vCnt > 0) vSum / vCnt else vDef
        var lSum = 0f; var lCnt = 0
        if (a.structuralStepMs > 0 && a.structuralFeatures.size >= 16) {
            val tot = a.structuralFeatures.size / 16
            for (s in (startMs / a.structuralStepMs).coerceIn(0, tot) until ((endMs + a.structuralStepMs - 1) / a.structuralStepMs).coerceIn(0, tot)) {
                lSum += a.structuralFeatures[s * 16 + 12]; lCnt++
            }
        }
        return locV to (if (lCnt > 0) lSum / lCnt else a.lowEnergyRatio)
    }

    private fun localVocalDuckDb(outV: Float, inV: Float): Float {
        val collision = minOf(outV, inV)
        val active = collision >= 0.24f || (maxOf(outV, inV) >= 0.45f && collision >= 0.16f)
        if (!active) return 0f
        val sev = ((collision - 0.16f) / 0.50f).coerceIn(0.15f, 1.0f)
        return -minOf(3.8f, 1.2f + sev * 2.6f)
    }

    /** Multi-technique DSP coordination profile matching Rust `profile_for_with_opts`. */
    fun profileFor(plan: AutoMixPlan, tailA: BeatAnalysis?, headB: BeatAnalysis?): MixTechniqueProfile =
        profileForWithOpts(plan, tailA, headB, MixPlannerOpts.default())

    fun profileForWithOpts(
        plan: AutoMixPlan,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        opts: MixPlannerOpts = MixPlannerOpts.default()
    ): MixTechniqueProfile {
        val ka = tailA?.key
        val kb = headB?.key
        val harmonicCompat = ka == null || kb == null || ka.confidence < 0.12 || kb.confidence < 0.12 || ka.isCompatible(kb)
        val (baseBassSwap, vocalDuck) = if (opts.localOverlapProfile) {
            val aTotMs = if (tailA != null && tailA.structuralStepMs > 0 && tailA.structuralFeatures.size >= 16) {
                (tailA.structuralFeatures.size / 16) * tailA.structuralStepMs
            } else if (tailA != null && tailA.vocalActivityProfile.isNotEmpty()) {
                tailA.vocalActivityProfile.size * 500
            } else plan.blendMs
            val aActiveEnd = (aTotMs - (tailA?.trailingSilenceMs ?: 0)).coerceAtLeast(0)
            val outStartMs = (aActiveEnd - plan.blendMs).coerceAtLeast(0)
            val (locVa, locLa) = localWindowVocalAndLow(tailA, outStartMs, plan.blendMs, 0.33f)
            val (locVb, locLb) = localWindowVocalAndLow(headB, plan.entrySkipMs, (plan.blendMs * plan.initialTempoRatio.coerceIn(0.9f, 1.1f)).roundToInt(), 0.33f)
            val bSwap = if (opts.balancedLocalBassSwap) {
                (minOf(locLa, locLb) >= 0.16f ||
                    (maxOf(locLa, locLb) >= 0.32f && minOf(locLa, locLb) >= 0.10f) ||
                    (plan.matched && maxOf(locLa, locLb) >= 0.24f)) && plan.kind != MixPlanKind.CROSSFADE
            } else {
                (minOf(locLa, locLb) >= 0.20f || (plan.matched && maxOf(locLa, locLb) >= 0.26f)) &&
                    plan.kind != MixPlanKind.CROSSFADE
            }
            val vDuck = if (plan.kind == MixPlanKind.CROSSFADE) 0f else localVocalDuckDb(locVa, locVb)
            bSwap to vDuck
        } else {
            val outLow = tailA?.lowEnergyRatio ?: 0.33f
            val inLow = headB?.lowEnergyRatio ?: 0.33f
            val bSwap = (plan.matched || outLow >= 0.30f || inLow >= 0.30f) && plan.kind != MixPlanKind.CROSSFADE
            bSwap to vocalDuckDb(tailA, headB)
        }
        val tonalBmShield = !harmonicCompat && plan.kind == MixPlanKind.BEAT_MATCH && (opts.localOverlapProfile || opts.fullTailContext)
        val bassSwap = baseBassSwap || tonalBmShield
        val hasBreakdown = tailA?.rhythm?.sectionBoundaries?.any { it.role == SectionRole.BREAKDOWN } == true ||
            (tailA?.naturalFadeMs ?: 0) >= 3500
        val echoOut = !plan.matched && plan.kind == MixPlanKind.ADAPTIVE_FADE &&
            !hasBreakdown && (tailA?.endRmsDb ?: -60f) >= -26f
        val filterSweep = (!harmonicCompat && plan.kind != MixPlanKind.CROSSFADE) || tonalBmShield

        val techs = ArrayList<String>(6)
        if (plan.kind == MixPlanKind.PHRASE_MIX) techs.add("PHRASE_ALIGN")
        if (plan.matched) techs.add("BEAT_SYNC")
        if (harmonicCompat) techs.add("HARMONIC_MATCH")
        if (bassSwap) techs.add("BASS_SWAP")
        if (filterSweep) techs.add("FILTER_SWEEP")
        if (echoOut) techs.add("ECHO_OUT")
        if (hasBreakdown) techs.add("BREAKDOWN_BLEND")
        if (vocalDuck <= -0.5f) techs.add("VOCAL_SAFE_EQ")
        if (plan.kind == MixPlanKind.SHORT_EQUAL_POWER_FALLBACK) techs.add("DENSE_SHORT_BLEND")

        val beatConf = minOf(tailA?.confidence ?: 0f, headB?.confidence ?: 0f)
        val conf = if (plan.matched) beatConf else 0.72f
        val risk = (if (!harmonicCompat) 0.35f else 0.0f) + ((-vocalDuck) / 3.5f) * 0.25f
        val qScore = (conf * 0.6f + (if (harmonicCompat) 0.25f else 0.05f) + (1f - risk) * 0.15f).coerceIn(0f, 1f)
        return MixTechniqueProfile(
            techniques = techs,
            eligibility = plan.kind != MixPlanKind.STANDARD_CUT,
            confidence = conf,
            riskScore = risk.coerceIn(0f, 1f),
            bassSwap = bassSwap,
            filterSweep = filterSweep,
            echoOut = echoOut,
            vocalDuckDb = vocalDuck,
            harmonicCompatible = harmonicCompat,
            qualityScore = qScore,
            fallbackStrategy = if (bassSwap) MixPlanKind.SHORT_EQUAL_POWER_FALLBACK else MixPlanKind.ADAPTIVE_FADE
        )
    }
}

object AudioPcmAnalyzer {
    @Volatile private var learnedAnalyzer: BeatThisRuntime? = null
    @Volatile private var vocalSvdModel: VocalSvdModel? = null
    @Volatile private var advancedVocalEnabled: Boolean = true
    @Volatile private var isAudioCriticalCheck: () -> Boolean = { false }
    private val activeWorkers = java.util.concurrent.atomic.AtomicInteger(0)
    private val decodeMutex = Mutex()

    internal fun isAnalyzing(): Boolean = activeWorkers.get() > 0 || learnedAnalyzer != null && activeWorkers.get() > 0

    internal fun initialize(context: android.content.Context, isAudioCritical: () -> Boolean = { false }) {
        val app = context.applicationContext
        isAudioCriticalCheck = isAudioCritical
        if (learnedAnalyzer == null) learnedAnalyzer = BeatThisRuntime(app, isAudioCritical)
        if (vocalSvdModel == null) vocalSvdModel = VocalSvdModel.fromContext(app)
    }

    internal fun setAdvancedVocalEnabled(enabled: Boolean) {
        advancedVocalEnabled = enabled
    }

    internal fun installVocalSvdForTest(model: VocalSvdModel?) {
        vocalSvdModel = model
    }

    internal fun diagnostics(): BeatThisRuntime.Diagnostics? = learnedAnalyzer?.diagnostics

    internal fun hasLearnedModels(): Boolean = learnedAnalyzer?.isAvailable() == true

    private fun analysisKey(key: String, learned: Boolean) = if (learned) "beat-this-v1:$key" else key
    private val headCache = ConcurrentHashMap<String, BeatAnalysis>()
    private val tailCache = ConcurrentHashMap<String, BeatAnalysis>()

    fun cachedHead(key: String, learned: Boolean = false): BeatAnalysis? = headCache[analysisKey(key, learned)] ?: headCache[key]

    internal fun hasHeadAnalysis(key: String, learned: Boolean): Boolean = headCache[analysisKey(key, learned)] != null
    fun cachedTail(key: String): BeatAnalysis? = tailCache[key]

    suspend fun analyzeHead(key: String, url: String, isHls: Boolean, learned: Boolean = false): BeatAnalysis? {
        val cacheKey = analysisKey(key, learned)
        headCache[cacheKey]?.let { return it }
        if (isHls || url.isBlank()) return null
        val analyzed = analyzeSlice(url, startUs = 0L, maxDurationUs = 20_000_000L, learned,
            onLegacy = { headCache[key] = it }) ?: return null
        if (headCache.size > 128) headCache.clear()
        headCache[cacheKey] = analyzed
        return analyzed
    }

    suspend fun analyzeTail(key: String, url: String, durationMs: Long, isHls: Boolean, learned: Boolean = false,
                            onLegacy: (suspend (BeatAnalysis) -> Unit)? = null): BeatAnalysis? {
        val cacheKey = analysisKey(key, learned)
        tailCache[cacheKey]?.let { return it }
        if (isHls || url.isBlank() || durationMs <= 8000L) return null
        val tailLenUs = 30_000_000L
        val durUs = durationMs * 1000L
        val startUs = (durUs - tailLenUs).coerceAtLeast(0L)
        val analyzed = analyzeSlice(url, startUs = startUs, maxDurationUs = tailLenUs, learned, onLegacy = {
            tailCache[key] = it
            onLegacy?.invoke(it)
        }) ?: return null
        if (tailCache.size > 128) tailCache.clear()
        tailCache[cacheKey] = analyzed
        return analyzed
    }

    internal suspend fun prepareLocalPcmHead(url: String): LocalPcmHead? {
        if (!url.startsWith("file:", ignoreCase = true)) return null
        var output: LocalPcmHead? = null
        analyzeSlice(url, 0L, 16_000_000L, learned = false) { output = it }
        return output
    }

    internal suspend fun decodeStereoPcmRange(url: String, startUs: Long, maxDurationUs: Long): LocalPcmHead? {
        var output: LocalPcmHead? = null
        analyzeSlice(url, startUs, maxDurationUs, learned = false, capturePcm = { head ->
            if (head.channels == 1) {
                val stereo = FloatArray(head.sampleCount * 2)
                for (i in 0 until head.sampleCount) {
                    val s = head.samples[i]
                    stereo[i * 2] = s
                    stereo[i * 2 + 1] = s
                }
                output = head.copy(channels = 2, samples = stereo, sampleCount = stereo.size)
            } else {
                output = head
            }
        })
        return output
    }

    private suspend fun analyzeSlice(
        url: String, startUs: Long, maxDurationUs: Long, learned: Boolean,
        onLegacy: (suspend (BeatAnalysis) -> Unit)? = null,
        capturePcm: ((LocalPcmHead) -> Unit)? = null
    ): BeatAnalysis? =
        withContext(Dispatchers.IO) {
            data class DecodedSlice(
                val legacy: BeatAnalysis,
                val levelsArray: FloatArray,
                val monoPcm: FloatArray?,
                val monoFrames: Int,
                val outputRate: Int,
                val inference: BeatThisRuntime?
            )
            activeWorkers.incrementAndGet()
            val prevPriority = runCatching { android.os.Process.getThreadPriority(android.os.Process.myTid()) }.getOrNull()
            runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_BACKGROUND) }
            try {
                val decoded = decodeMutex.withLock {
                    val extractor = MediaExtractor()
                    var codec: MediaCodec? = null
                    try {
                        if (url.startsWith("http", ignoreCase = true)) {
                            extractor.setDataSource(url, mapOf("User-Agent" to YtmEngine.VISIONOS_UA))
                        } else if (url.startsWith("file:", ignoreCase = true)) {
                            extractor.setDataSource(android.net.Uri.parse(url).path ?: return@withLock null)
                        } else {
                            extractor.setDataSource(url)
                        }
                var audioTrack = -1
                var format: MediaFormat? = null
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("audio/")) {
                        audioTrack = i
                        format = fmt
                        break
                    }
                }
                val selectedFormat = format ?: return@withLock null
                val mime = selectedFormat.getString(MediaFormat.KEY_MIME) ?: return@withLock null
                extractor.selectTrack(audioTrack)
                if (startUs > 0L) {
                    extractor.seekTo(startUs, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                }
                if (isAudioCriticalCheck()) return@withLock null

                codec = MediaCodec.createDecoderByType(mime).apply {
                    configure(selectedFormat, null, null, 0)
                    start()
                }

                val sampleRate = selectedFormat.takeIf { it.containsKey(MediaFormat.KEY_SAMPLE_RATE) }
                    ?.getInteger(MediaFormat.KEY_SAMPLE_RATE)?.coerceAtLeast(8000) ?: 44100
                val channels = selectedFormat.takeIf { it.containsKey(MediaFormat.KEY_CHANNEL_COUNT) }
                    ?.getInteger(MediaFormat.KEY_CHANNEL_COUNT)?.coerceAtLeast(1) ?: 2
                val inference = learnedAnalyzer?.takeIf { learned && it.isAvailable() }
                var outputRate = sampleRate
                var monoPcm = inference?.let { FloatArray((outputRate * maxDurationUs / 1_000_000).toInt()) }
                var monoFrames = 0
                var outputChannels = channels
                var interleaved: FloatArray? = null
                var captured = 0
                var tonality = Tonality(sampleRate)
                var spectralTracker = SpectralVocalTracker(sampleRate)
                var monoSum = 0f
                var channelIndex = 0
                var encoding = android.media.AudioFormat.ENCODING_PCM_16BIT
                var windowSamples = ((AutoMixPlanner.WINDOW_MS / 1000.0) * sampleRate).roundToInt().coerceAtLeast(1) * channels
                val maxWindows = (maxDurationUs / (AutoMixPlanner.WINDOW_MS * 1000L)).toInt().coerceAtLeast(10)

                val levels = ArrayList<Float>(maxWindows)
                var firstTimestampUs: Long? = null
                var accSq = 0.0
                var accCount = 0
                val info = MediaCodec.BufferInfo()
                var sawInputEos = false
                var sawOutputEos = false
                val endUs = startUs + maxDurationUs
                var decodedOutCount = 0

                while (!sawOutputEos && levels.size < maxWindows) {
                    ensureActive()
                    if (isAudioCriticalCheck()) return@withLock null
                    if (!sawInputEos) {
                        val inIdx = codec.dequeueInputBuffer(10_000L)
                        if (inIdx >= 0) {
                            val inBuf = codec.getInputBuffer(inIdx)
                            val read = if (inBuf != null) extractor.readSampleData(inBuf, 0) else -1
                            if (read < 0 || extractor.sampleTime >= endUs) {
                                codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                sawInputEos = true
                            } else {
                                val pts = extractor.sampleTime
                                codec.queueInputBuffer(inIdx, 0, read, pts, 0)
                                extractor.advance()
                            }
                        }
                    }

                    val outIdx = codec.dequeueOutputBuffer(info, 10_000L)
                    if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val output = codec.outputFormat
                        encoding = if (output.containsKey(MediaFormat.KEY_PCM_ENCODING)) output.getInteger(MediaFormat.KEY_PCM_ENCODING)
                            else android.media.AudioFormat.ENCODING_PCM_16BIT
                        val rate = output.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        val count = output.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        if (rate != outputRate && monoPcm != null) {
                            monoPcm = if (monoFrames == 0) FloatArray((rate * maxDurationUs / 1_000_000).toInt()) else null
                        }
                        outputRate = rate
                        outputChannels = count
                        if (capturePcm != null && captured == 0 && count in 1..2 && rate in 8000..192000) {
                            interleaved = FloatArray((rate * maxDurationUs / 1_000_000).toInt() * count)
                        } else if (captured > 0) interleaved = null
                        tonality = Tonality(rate)
                        spectralTracker = SpectralVocalTracker(rate)
                        channelIndex = 0
                        monoSum = 0f
                        windowSamples = (rate * AutoMixPlanner.WINDOW_MS / 1000.0).roundToInt().coerceAtLeast(1) * count
                    }
                    if (outIdx >= 0) {
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            sawOutputEos = true
                        }
                        if (info.size > 0 && levels.size < maxWindows) {
                            val outBuf = codec.getOutputBuffer(outIdx)
                            if (outBuf != null) {
                                if (firstTimestampUs == null) firstTimestampUs = info.presentationTimeUs
                                outBuf.position(info.offset)
                                outBuf.limit(info.offset + info.size)
                                outBuf.order(ByteOrder.LITTLE_ENDIAN)
                                val width = when (encoding) {
                                    android.media.AudioFormat.ENCODING_PCM_8BIT -> 1
                                    android.media.AudioFormat.ENCODING_PCM_16BIT -> 2
                                    android.media.AudioFormat.ENCODING_PCM_24BIT_PACKED -> 3
                                    android.media.AudioFormat.ENCODING_PCM_FLOAT, android.media.AudioFormat.ENCODING_PCM_32BIT -> 4
                                    else -> return@withLock null
                                }
                                while (outBuf.remaining() >= width && levels.size < maxWindows) {
                                    val s = when (encoding) {
                                        android.media.AudioFormat.ENCODING_PCM_FLOAT -> outBuf.float
                                        android.media.AudioFormat.ENCODING_PCM_32BIT -> outBuf.int / 2147483648f
                                        android.media.AudioFormat.ENCODING_PCM_24BIT_PACKED -> {
                                            val lo = outBuf.get().toInt() and 255
                                            val mid = outBuf.get().toInt() and 255
                                            ((outBuf.get().toInt() shl 16) or (mid shl 8) or lo) / 8388608f
                                        }
                                        android.media.AudioFormat.ENCODING_PCM_8BIT -> ((outBuf.get().toInt() and 255) - 128) / 128f
                                        else -> outBuf.short / 32768f
                                    }
                                    interleaved?.let { if (captured < it.size) it[captured++] = s }
                                    monoSum += s
                                    if (++channelIndex == outputChannels) {
                                        val mono = monoSum / outputChannels
                                        tonality.sample(mono)
                                        spectralTracker.sample(mono)
                                        monoPcm?.let { if (monoFrames < it.size) it[monoFrames++] = mono }
                                        channelIndex = 0
                                        monoSum = 0f
                                    }
                                    accSq += s * s
                                    accCount++
                                    if (accCount >= windowSamples) {
                                        val rms = sqrt((accSq / accCount).toFloat()).coerceAtLeast(1e-6f)
                                        levels.add(20f * log10(rms))
                                        accSq = 0.0
                                        accCount = 0
                                    }
                                }
                            }
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                        decodedOutCount++
                        if ((decodedOutCount and 15) == 0) {
                            kotlinx.coroutines.delay(4L)
                        }
                    }
                }
                interleaved?.let { pcm ->
                    if (captured >= outputChannels * 2) capturePcm?.invoke(LocalPcmHead(
                        outputRate, outputChannels, firstTimestampUs ?: 0, pcm, captured - captured % outputChannels
                    ))
                }
                if (levels.size < 8) return@withLock null
                val levelsArray = levels.toFloatArray()
                val spectral = spectralTracker.finish()
                val plannerOpts = MixPlannerOpts.default()
                val legacyBase = AutoMixPlanner.analyzePcmLevelsForEdgeWithOpts(levelsArray, AutoMixPlanner.WINDOW_MS, AutoMixPlanner.SILENCE_DB, startUs > 0L, plannerOpts)
                    .withLocalKey(tonality.estimate())
                    .withSpectral(
                        vocalMean = spectral.vocalMean,
                        vocalProfile = spectral.vocalProfile,
                        centroidHz = spectral.centroidHz,
                        lowRatio = spectral.lowRatio,
                        midRatio = spectral.midRatio,
                        highRatio = spectral.highRatio,
                        structuralFeatures = spectral.structuralFeatures,
                        structuralStepMs = 500
                    )
                    .copy(sliceStartMs = (firstTimestampUs ?: startUs) / 1000L)
                val legacy = if (plannerOpts.footeStructuralRefine) {
                    legacyBase.refineRhythmWithStructural(levelsArray, AutoMixPlanner.WINDOW_MS)
                } else legacyBase
                DecodedSlice(legacy, levelsArray, monoPcm, monoFrames, outputRate, inference)
                    } finally {
                        runCatching { codec?.stop() }
                        runCatching { codec?.release() }
                        runCatching { extractor.release() }
                    }
                } ?: return@withContext null
                val withSvd = if (advancedVocalEnabled && decoded.monoPcm != null && decoded.monoFrames >= decoded.outputRate * 2) {
                    vocalSvdModel?.analyze(decoded.monoPcm, decoded.monoFrames, decoded.outputRate)?.let {
                        decoded.legacy.withVocalSvd(it)
                    } ?: decoded.legacy
                } else decoded.legacy
                onLegacy?.let { publish -> withContext(Dispatchers.Main.immediate) { publish(withSvd) } }
                val input = decoded.monoPcm
                val inf = decoded.inference
                if (input == null || inf == null || decoded.monoFrames < decoded.outputRate * 4) return@withContext withSvd
                inf.analyze(input, decoded.monoFrames, decoded.outputRate)?.let {
                    withSvd.withLearnedGrid(it, startUs > 0, decoded.levelsArray, AutoMixPlanner.WINDOW_MS)
                } ?: withSvd
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (e: Exception) {
                if (com.ytmrs.lossless.BuildConfig.DEBUG) {
                    android.util.Log.w("MixAudio", "analyzeSlice failed: ${e.message}")
                }
                null
            } finally {
                if (prevPriority != null) runCatching { android.os.Process.setThreadPriority(prevPriority) }
                activeWorkers.decrementAndGet()
            }
        }
}

/**
 * Lightweight 3-band spectral & vocal presence estimator run during decode with zero per-sample allocation.
 */
internal class SpectralVocalTracker(rate: Int) {
    data class Summary(
        val vocalMean: Float,
        val vocalProfile: List<Float>,
        val centroidHz: Float,
        val lowRatio: Float,
        val midRatio: Float,
        val highRatio: Float,
        val structuralFeatures: FloatArray = FloatArray(0)
    )

    private val sampleRate = rate.coerceAtLeast(8000)
    private val alphaLow = (1.0 - exp(-2.0 * PI * 250.0 / sampleRate)).toFloat()
    private val alphaHigh = (1.0 - exp(-2.0 * PI * 3400.0 / sampleRate)).toFloat()
    private val blockSize = (sampleRate / 2).coerceAtLeast(1024) // 0.5 s frames

    // Decimated 1:4 12-bin Goertzel IIR chroma per 0.5s block (zero per-sample allocation).
    private val chromaRate = (sampleRate / 4.0).coerceAtLeast(2000.0)
    private val goertzelCoeffs = FloatArray(12) { pc ->
        val freq = 130.81278265 * 2.0.pow(pc / 12.0) * 2.0 // C4..B4 harmonic center
        (2.0 * cos(2.0 * PI * freq / chromaRate)).toFloat()
    }
    private val gS1 = FloatArray(12)
    private val gS2 = FloatArray(12)
    private var decimCount = 0

    private var lpLow = 0f
    private var lpHigh = 0f
    private var blockLowE = 0.0
    private var blockMidE = 0.0
    private var blockHighE = 0.0
    private var blockN = 0

    private var totalLowE = 0.0
    private var totalMidE = 0.0
    private var totalHighE = 0.0
    private val vocalBlocks = ArrayList<Float>(32)
    private val structuralList = ArrayList<Float>(32 * 16)
    private var prevMidRatio = 0f
    private var hasPrevMidRatio = false

    fun sample(mono: Float) {
        lpLow += alphaLow * (mono - lpLow)
        lpHigh += alphaHigh * (mono - lpHigh)
        val low = lpLow
        val high = mono - lpHigh
        val mid = lpHigh - lpLow

        blockLowE += (low * low).toDouble()
        blockMidE += (mid * mid).toDouble()
        blockHighE += (high * high).toDouble()
        if ((decimCount++ and 3) == 0) {
            for (pc in 0 until 12) {
                val s = mono + goertzelCoeffs[pc] * gS1[pc] - gS2[pc]
                gS2[pc] = gS1[pc]
                gS1[pc] = s
            }
        }
        blockN++
        if (blockN >= blockSize) flushBlock()
    }

    private fun flushBlock() {
        val total = (blockLowE + blockMidE + blockHighE).coerceAtLeast(1e-12)
        val midRatio = (blockMidE / total).toFloat()
        val lowRatio = (blockLowE / total).toFloat()
        val highRatio = (blockHighE / total).toFloat()
        val modFlux = if (hasPrevMidRatio) abs(midRatio - prevMidRatio) else 0f
        hasPrevMidRatio = true
        prevMidRatio = midRatio
        // Vocal presence heuristic: mid-band concentration vs bass-heavy percussion + syllabic modulation.
        val raw = (midRatio * 1.15f - lowRatio * 0.35f + modFlux * 0.8f).coerceIn(0f, 1f)
        vocalBlocks.add(raw)

        // Append 16-D structural feature row [12 chroma + low + mid + high + rmsDb]
        if (structuralList.size < 64 * 16) {
            var chromaNormSq = 0.0
            val cEnergies = DoubleArray(12)
            for (pc in 0 until 12) {
                val s1 = gS1[pc].toDouble()
                val s2 = gS2[pc].toDouble()
                val e = (s1 * s1 + s2 * s2 - goertzelCoeffs[pc].toDouble() * s1 * s2).coerceAtLeast(0.0)
                cEnergies[pc] = e
                chromaNormSq += e * e
            }
            val cNorm = sqrt(chromaNormSq).coerceAtLeast(1e-9)
            for (pc in 0 until 12) structuralList.add((cEnergies[pc] / cNorm).toFloat())
            structuralList.add(lowRatio)
            structuralList.add(midRatio)
            structuralList.add(highRatio)
            val rms = sqrt(total / blockN.coerceAtLeast(1)).coerceAtLeast(1e-6)
            structuralList.add((20.0 * log10(rms)).toFloat())
        }
        gS1.fill(0f)
        gS2.fill(0f)

        totalLowE += blockLowE
        totalMidE += blockMidE
        totalHighE += blockHighE
        blockLowE = 0.0; blockMidE = 0.0; blockHighE = 0.0; blockN = 0
    }

    fun finish(): Summary {
        if (blockN >= blockSize / 4) flushBlock()
        val tot = (totalLowE + totalMidE + totalHighE).coerceAtLeast(1e-12)
        val l = (totalLowE / tot).toFloat()
        val m = (totalMidE / tot).toFloat()
        val h = (totalHighE / tot).toFloat()
        val centroid = l * 150f + m * 1400f + h * 5500f
        val meanVocal = if (vocalBlocks.isNotEmpty()) vocalBlocks.average().toFloat() else 0f
        val sArr = FloatArray(structuralList.size) { structuralList[it] }
        return Summary(meanVocal, vocalBlocks, centroid, l, m, h, sArr)
    }
}

package com.ytmrs.lossless.player

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

object AutoMixStrategies {
    private data class StageSpec(
        val stages: List<AutomationStage>,
        val durationMs: Int,
        val eligible: Boolean,
        val rationale: String
    )

    fun buildStrategyTimeline(
        strategy: DjStrategy,
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        blendMsHint: Int = 4000,
        entrySkipMs: Int = 0,
        tempoRatio: Float = 1f,
        sampleRate: Int = 48_000,
        fixedDurationMs: Int? = null
    ): TransitionTimeline {
        val bpmA = (tailA?.bpm ?: 122f).coerceIn(60f, 190f)
        val bpmB = (headB?.bpm ?: bpmA).coerceIn(60f, 190f)
        val beatMs = (60_000f / bpmA).coerceIn(280f, 1100f)
        val barMs = beatMs * 4f

        val vocalA = tailA?.vocalActivityMean ?: 0.25f
        val vocalB = headB?.vocalActivityMean ?: 0.25f
        val lowA = tailA?.lowEnergyRatio ?: 0.32f
        val lowB = headB?.lowEnergyRatio ?: 0.32f
        val keyA = tailA?.key
        val keyB = headB?.key
        val harmCompat = if (keyA != null && keyB != null) keyA.isCompatible(keyB) else true
        val driftPct = abs(bpmB - bpmA) / max(1f, bpmA)
        val hasBreakdown = (tailA?.rhythm?.sectionBoundaries?.any { it.role == SectionRole.BREAKDOWN } == true) ||
            ((tailA?.naturalFadeMs ?: 0) >= 2800)

        fun stage(
            name: String,
            s: Float,
            e: Float,
            dur: Int,
            bass: Boolean,
            flt: String,
            echo: Boolean,
            loopBars: Int = 0
        ) = AutomationStage(
            name = name,
            startNorm = s,
            endNorm = e,
            durationMs = (dur * (e - s)).toInt(),
            bassSwapActive = bass,
            filterModeA = flt,
            echoActive = echo,
            loopBarsA = loopBars
        )

        val preset: StageSpec = when (strategy) {
            DjStrategy.DRUM_LED_TRANSITION -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3200, 9600)
                StageSpec(
                    stages = listOf(
                        stage("drum_tease", 0f, 0.35f, dur, false, "flat", false),
                        stage("bass_lock", 0.35f, 0.72f, dur, true, "flat", false),
                        stage("full_drive", 0.72f, 1f, dur, false, "hpf", false)
                    ),
                    durationMs = dur,
                    eligible = driftPct <= 0.08f && (lowB >= 0.24f || lowA >= 0.24f),
                    rationale = "Incoming kick/percussion enters early while outgoing highs clear the pocket"
                )
            }
            DjStrategy.PHRASE_BLEND -> {
                val dur = maxOf(blendMsHint, (barMs * 4f).roundToInt()).coerceIn(4000, 12000)
                StageSpec(
                    stages = listOf(
                        stage("phrase_entry", 0f, 0.30f, dur, false, "flat", false),
                        stage("phrase_swap", 0.30f, 0.75f, dur, true, "flat", false),
                        stage("phrase_resolve", 0.75f, 1f, dur, false, "hpf", false)
                    ),
                    durationMs = dur,
                    eligible = tailA?.rhythm != null && headB?.rhythm != null,
                    rationale = "Phrase-aligned 3-stage overlap preserving full 4/8-bar harmonic structure"
                )
            }
            DjStrategy.BASS_HANDOFF -> {
                val dur = (barMs * 2.5f).roundToInt().coerceIn(3000, 8000)
                StageSpec(
                    stages = listOf(
                        stage("pre_swap_bed", 0f, 0.42f, dur, false, "flat", false),
                        stage("downbeat_bass_swap", 0.42f, 0.62f, dur, true, "flat", false),
                        stage("outgoing_low_clear", 0.62f, 1f, dur, true, "flat", false)
                    ),
                    durationMs = dur,
                    eligible = lowA >= 0.22f && lowB >= 0.22f && driftPct <= 0.08f,
                    rationale = "Downbeat sub-bass handoff avoiding simultaneous low-end masking"
                )
            }
            DjStrategy.VOCAL_HANDOFF -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3200, 8500)
                StageSpec(
                    stages = listOf(
                        stage("hold_vocal_a", 0f, 0.50f, dur, true, "flat", false),
                        stage("pocket_handoff", 0.50f, 0.78f, dur, true, "flat", false),
                        stage("lead_vocal_b", 0.78f, 1f, dur, false, "flat", false)
                    ),
                    durationMs = dur,
                    eligible = max(vocalA, vocalB) >= 0.20f,
                    rationale = "Preserves outgoing lyric completion before lifting incoming vocal pocket"
                )
            }
            DjStrategy.VOCAL_CALL_AND_RESPONSE -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3500, 9000)
                StageSpec(
                    stages = listOf(
                        stage("call_a", 0f, 0.38f, dur, false, "flat", false),
                        stage("response_b", 0.38f, 0.72f, dur, true, "flat", false),
                        stage("resolve_b", 0.72f, 1f, dur, true, "flat", true)
                    ),
                    durationMs = dur,
                    eligible = vocalA >= 0.25f && vocalB >= 0.25f && harmCompat,
                    rationale = "Alternates outgoing/incoming mid vocal windows over unified groove"
                )
            }
            DjStrategy.INSTRUMENTAL_BRIDGE -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3200, 8800)
                StageSpec(
                    stages = listOf(
                        stage("exit_vocal_a", 0f, 0.25f, dur, false, "flat", false),
                        stage("instrumental_bed", 0.25f, 0.75f, dur, true, "flat", false),
                        stage("enter_lead_b", 0.75f, 1f, dur, true, "flat", false)
                    ),
                    durationMs = dur,
                    eligible = true,
                    rationale = "Carves vocal band during overlap midpoint so instrumental grooves carry the seam"
                )
            }
            DjStrategy.HARMONIC_BLEND -> {
                val dur = (barMs * 4f).roundToInt().coerceIn(4000, 11000)
                StageSpec(
                    stages = listOf(
                        stage("tonal_pad_in", 0f, 0.45f, dur, true, "flat", false),
                        stage("harmonic_bloom", 0.45f, 1f, dur, true, "flat", false)
                    ),
                    durationMs = dur,
                    eligible = harmCompat && driftPct <= 0.06f,
                    rationale = "Extended key-locked blend leveraging Camelot harmonic compatibility"
                )
            }
            DjStrategy.BUILD_UP_TO_DROP -> {
                val dur = (barMs * 2.5f).roundToInt().coerceIn(2800, 7500)
                StageSpec(
                    stages = listOf(
                        stage("tension_riser", 0f, 0.72f, dur, false, "hpf", true),
                        stage("downbeat_drop", 0.72f, 1f, dur, true, "hpf", false)
                    ),
                    durationMs = dur,
                    eligible = true,
                    rationale = "High-pass tension sweep on outgoing deck releasing into full incoming drop"
                )
            }
            DjStrategy.BREAKDOWN_TRANSITION -> {
                val dur = (barMs * 2f).roundToInt().coerceIn(2400, 7000)
                StageSpec(
                    stages = listOf(
                        stage("breakdown_float", 0f, 0.60f, dur, false, "lpf", true),
                        stage("re_entry", 0.60f, 1f, dur, true, "lpf", false)
                    ),
                    durationMs = dur,
                    eligible = hasBreakdown || ((tailA?.endRmsDb ?: -18f) < -20f),
                    rationale = "Airy breakdown handoff preserving reverb tail without low-end clash"
                )
            }
            DjStrategy.ECHO_OUT -> {
                val dur = (beatMs * 6f).roundToInt().coerceIn(2000, 5200)
                StageSpec(
                    stages = listOf(
                        stage("dry_blend", 0f, 0.35f, dur, true, "flat", false),
                        stage("echo_throw", 0.35f, 0.72f, dur, true, "hpf", true),
                        stage("wet_tail_fade", 0.72f, 1f, dur, false, "hpf", true)
                    ),
                    durationMs = dur,
                    eligible = true,
                    rationale = "Tempo-synced 3/4-beat damped echo tail clearing large tempo or key gaps"
                )
            }
            DjStrategy.FILTER_SWEEP -> {
                val dur = (barMs * 2.5f).roundToInt().coerceIn(2800, 7500)
                StageSpec(
                    stages = listOf(
                        stage("warmup_mix", 0f, 0.25f, dur, false, "flat", false),
                        stage("sweeping_cross", 0.25f, 0.85f, dur, true, "hpf", false),
                        stage("clean_land", 0.85f, 1f, dur, false, "hpf", false)
                    ),
                    durationMs = dur,
                    eligible = true,
                    rationale = "Resonant outgoing HPF + incoming LPF sweep isolating dominant harmonics"
                )
            }
            DjStrategy.TEMPO_BRIDGE -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3200, 8000)
                StageSpec(
                    stages = listOf(
                        stage("tempo_ramp", 0f, 0.70f, dur, true, "flat", false),
                        stage("tempo_settle", 0.70f, 1f, dur, false, "flat", false)
                    ),
                    durationMs = dur,
                    eligible = driftPct > 0.015f && driftPct <= 0.10f,
                    rationale = "Gradual WSOLA tempo ramp bridging adjacent BPMs without pitch jump"
                )
            }
            DjStrategy.INTELLIGENT_LOOPING -> {
                val dur = (barMs * 3f).roundToInt().coerceIn(3000, 8000)
                StageSpec(
                    stages = listOf(
                        stage("loop_extend_outro", 0f, 0.65f, dur, true, "flat", false, loopBars = 1),
                        stage("loop_release", 0.65f, 1f, dur, true, "hpf", true, loopBars = 0)
                    ),
                    durationMs = dur,
                    eligible = driftPct <= 0.07f,
                    rationale = "1-bar outgoing tail loop extends runway when natural outro is short"
                )
            }
        }

        val spec = if (fixedDurationMs == null) preset else preset.copy(
            durationMs = fixedDurationMs,
            stages = preset.stages.map { stage ->
                stage.copy(durationMs = ((stage.endNorm - stage.startNorm) * fixedDurationMs).roundToInt())
            }
        )
        val steps = 65
        val safeRatio = tempoRatio.coerceIn(0.92f, 1.08f)
        val curve = ArrayList<AutomationKeyframe>(steps)
        for (idx in 0 until steps) {
            val p = idx.toFloat() / (steps - 1)
            val angle = p * (PI.toFloat() * 0.5f)
            val gainPair = when (strategy) {
                DjStrategy.DRUM_LED_TRANSITION -> {
                    val ga = if (p < 0.30f) 1f else sqrt(1f - AutoMixAutomation.smoothstep((p - 0.30f) / 0.70f))
                    val gb = sqrt(AutoMixAutomation.smoothstep(p / 0.55f)) * 0.94f
                    ga to gb
                }
                DjStrategy.BUILD_UP_TO_DROP -> {
                    val floor = if (p < 0.72f) 0.35f else 0f
                    val ga = max(1f - AutoMixAutomation.smoothstep((p - 0.30f) / 0.50f), floor)
                    val gb = if (p < 0.72f) {
                        AutoMixAutomation.smoothstep(p / 0.72f) * 0.55f
                    } else {
                        0.55f + AutoMixAutomation.smoothstep((p - 0.72f) / 0.28f) * 0.45f
                    }
                    ga to gb
                }
                else -> {
                    val headroom = 1f - 0.14f * sin(p * PI.toFloat())
                    val ga = if (p >= 1f) 0f else cos(angle) * headroom
                    val gb = sin(angle) * headroom
                    ga to gb
                }
            }

            val bassT = AutoMixAutomation.smoothstep((p - 0.32f) / 0.32f)
            val lowPair = when (strategy) {
                DjStrategy.BASS_HANDOFF -> {
                    val snap = AutoMixAutomation.smoothstep((p - 0.42f) / 0.14f)
                    (1f - snap * 0.90f) to (0.10f + snap * 0.90f)
                }
                DjStrategy.DRUM_LED_TRANSITION -> (1f - bassT * 0.85f) to (0.15f + bassT * 0.85f)
                else -> (1f - bassT * 0.80f) to (0.20f + bassT * 0.80f)
            }

            val midPair = when (strategy) {
                DjStrategy.VOCAL_HANDOFF -> {
                    val gaM = if (p < 0.55f) 1f else 1f - AutoMixAutomation.smoothstep((p - 0.55f) / 0.30f) * 0.45f
                    val gbM = if (p < 0.45f) 0.60f else 0.60f + AutoMixAutomation.smoothstep((p - 0.45f) / 0.35f) * 0.40f
                    gaM to gbM
                }
                DjStrategy.VOCAL_CALL_AND_RESPONSE -> {
                    val wave = 0.5f + 0.5f * cos(p * 4f * PI.toFloat())
                    (0.65f + 0.35f * wave) to (1f - 0.35f * wave)
                }
                DjStrategy.INSTRUMENTAL_BRIDGE -> {
                    val dip = 1f - 0.38f * sin(p * PI.toFloat())
                    dip to dip
                }
                else -> 1f to 1f
            }

            val cutoffA = when (strategy) {
                DjStrategy.FILTER_SWEEP, DjStrategy.BUILD_UP_TO_DROP -> {
                    val u = AutoMixAutomation.smoothstep((p - 0.18f) / 0.72f)
                    30f * (2200f / 30f).pow(u)
                }
                DjStrategy.ECHO_OUT, DjStrategy.INTELLIGENT_LOOPING -> {
                    val u = AutoMixAutomation.smoothstep((p - 0.45f) / 0.50f)
                    28f * (950f / 28f).pow(u)
                }
                DjStrategy.BREAKDOWN_TRANSITION -> 18_500f - AutoMixAutomation.smoothstep(p / 0.75f) * 14_500f
                else -> 25f
            }
            val cutoffB = when (strategy) {
                DjStrategy.FILTER_SWEEP -> 600f + AutoMixAutomation.smoothstep(p / 0.55f) * 17_900f
                else -> 18_500f
            }
            val tempoAt = when (strategy) {
                DjStrategy.TEMPO_BRIDGE -> {
                    val u = AutoMixAutomation.smoothstep((p - 0.15f) / 0.75f)
                    safeRatio + (1f - safeRatio) * u
                }
                else -> if (p <= 0.55f) {
                    safeRatio
                } else {
                    safeRatio + (1f - safeRatio) * AutoMixAutomation.smoothstep((p - 0.55f) / 0.45f)
                }
            }
            val echoSendA = when (strategy) {
                DjStrategy.ECHO_OUT -> if (p < 0.35f) 0f else {
                    AutoMixAutomation.smoothstep((p - 0.35f) / 0.37f) *
                        (1f - AutoMixAutomation.smoothstep((p - 0.72f) / 0.28f) * 0.55f)
                }
                DjStrategy.BUILD_UP_TO_DROP, DjStrategy.BREAKDOWN_TRANSITION, DjStrategy.INTELLIGENT_LOOPING ->
                    AutoMixAutomation.smoothstep((p - 0.50f) / 0.40f) * 0.5f
                else -> 0f
            }
            val stemPair = when (strategy) {
                DjStrategy.DRUM_LED_TRANSITION -> StemLaneGains(
                    drums = 1f - AutoMixAutomation.smoothstep(p),
                    bass = lowPair.first,
                    vocals = midPair.first,
                    other = 1f - 0.4f * p
                ) to StemLaneGains(
                    drums = AutoMixAutomation.smoothstep(p / 0.35f),
                    bass = lowPair.second,
                    vocals = AutoMixAutomation.smoothstep((p - 0.45f) / 0.45f),
                    other = AutoMixAutomation.smoothstep(p)
                )
                DjStrategy.VOCAL_HANDOFF -> StemLaneGains(
                    drums = 1f - p,
                    bass = lowPair.first,
                    vocals = midPair.first,
                    other = 1f - p
                ) to StemLaneGains(
                    drums = AutoMixAutomation.smoothstep(p),
                    bass = lowPair.second,
                    vocals = midPair.second,
                    other = p
                )
                else -> StemLaneGains.UNITY to StemLaneGains.UNITY
            }

            curve.add(
                AutomationKeyframe(
                    normT = p,
                    timeMs = p * spec.durationMs,
                    gainA = gainPair.first,
                    gainB = gainPair.second,
                    tempoRatio = tempoAt,
                    lowEqA = lowPair.first,
                    midEqA = midPair.first,
                    highEqA = if (strategy == DjStrategy.BREAKDOWN_TRANSITION) 0.75f else 1f,
                    lowEqB = lowPair.second,
                    midEqB = midPair.second,
                    highEqB = 1f,
                    filterCutoffHzA = cutoffA,
                    filterCutoffHzB = cutoffB,
                    bassHandoffActive = p in 0.35f..0.68f,
                    vocalHandoffActive = p in 0.45f..0.80f,
                    echoSendA = echoSendA,
                    stemA = stemPair.first,
                    stemB = stemPair.second
                )
            )
        }

        val totalFrames = (spec.durationMs.toLong() * sampleRate / 1000L).toInt()
        val events = spec.stages.map { st ->
            AutomationEvent(
                frameOffset = (st.startNorm * totalFrames).roundToInt().coerceIn(0, totalFrames),
                timeMs = st.startNorm * spec.durationMs,
                barIndex = (st.startNorm * spec.durationMs) / barMs,
                beatIndex = (st.startNorm * spec.durationMs) / beatMs,
                kind = when {
                    st.bassSwapActive -> "bass_swap"
                    st.echoActive -> "echo_send"
                    else -> "stage_transition"
                },
                label = st.name
            )
        }

        val beatGridMs = ArrayList<Float>()
        val downbeatsMs = ArrayList<Float>()
        var tMs = 0f
        var bI = 0
        while (tMs <= spec.durationMs + 1f) {
            beatGridMs.add(tMs)
            if (bI % 4 == 0) downbeatsMs.add(tMs)
            bI++
            tMs += beatMs
        }

        val effectPenalty = if ((strategy == DjStrategy.ECHO_OUT || strategy == DjStrategy.FILTER_SWEEP) &&
            harmCompat && driftPct < 0.02f
        ) 0.08f else 0f
        val qScore = (0.72f +
            (if (harmCompat) 0.14f else -0.06f) +
            (if (spec.eligible) 0.10f else -0.35f) -
            effectPenalty).coerceIn(0f, 1f)
        val naturalFallbackPreferred = (strategy == DjStrategy.ECHO_OUT || strategy == DjStrategy.FILTER_SWEEP) &&
            harmCompat && driftPct < 0.02f && vocalA < 0.35f

        return TransitionTimeline(
            strategy = strategy,
            eligible = spec.eligible,
            durationMs = spec.durationMs,
            entrySkipMs = entrySkipMs,
            initialTempoRatio = safeRatio,
            qualityScore = qScore,
            naturalFallbackPreferred = naturalFallbackPreferred,
            fallbackStrategy = if (spec.eligible) DjStrategy.PHRASE_BLEND else DjStrategy.ECHO_OUT,
            rationale = spec.rationale,
            stages = spec.stages,
            events = events,
            beatGridMs = beatGridMs,
            downbeatsMs = downbeatsMs,
            sampledCurve = curve
        )
    }

    fun selectStrategyAndTimelines(
        tailA: BeatAnalysis?,
        headB: BeatAnalysis?,
        blendMsHint: Int = 4000,
        entrySkipMs: Int = 0,
        tempoRatio: Float = 1f,
        sampleRate: Int = 48_000
    ): List<TransitionTimeline> =
        DjStrategy.entries
            .map { s -> buildStrategyTimeline(s, tailA, headB, blendMsHint, entrySkipMs, tempoRatio, sampleRate) }
            .sortedByDescending { it.qualityScore }
}

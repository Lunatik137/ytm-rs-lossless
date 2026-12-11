package com.ytmrs.lossless.player

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.net.Uri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import kotlin.coroutines.coroutineContext

enum class StudioPreset(val label: String) {
    AUTOMIX("AutoMix"),
    SMOOTH_CLUB("Smooth Club"),
    QUICK_CUT("Quick Cut"),
    ECHO_BREAKDOWN("Echo Breakdown"),
    VOCAL_SAFE("Vocal Safe")
}

@Serializable
data class StudioMixConfig(
    val overlapMs: Int = 4000,
    val cueInMs: Int = 0,
    val cueOutOffsetMs: Int = 0,
    val beatSync: Boolean = true,
    val pitchLock: Boolean = true,
    val bassSwap: Boolean = true,
    val filterSweep: Boolean = false,
    val echoOut: Boolean = false,
    val vocalDuckDb: Float = 0f,
    val preset: StudioPreset = StudioPreset.AUTOMIX
) {
    fun appliedPreset(p: StudioPreset, autoPlan: AutoMixPlan): StudioMixConfig = when (p) {
        StudioPreset.AUTOMIX -> copy(
            overlapMs = autoPlan.blendMs,
            cueInMs = autoPlan.entrySkipMs,
            cueOutOffsetMs = 0,
            beatSync = autoPlan.matched,
            pitchLock = true,
            bassSwap = autoPlan.matched || autoPlan.kind == MixPlanKind.CROSSFADE,
            filterSweep = autoPlan.kind == MixPlanKind.PHRASE_MIX,
            echoOut = false,
            vocalDuckDb = 0f,
            preset = p
        )
        StudioPreset.SMOOTH_CLUB -> copy(
            overlapMs = 8000, beatSync = true, pitchLock = true,
            bassSwap = true, filterSweep = true, echoOut = false, vocalDuckDb = -1.5f, preset = p
        )
        StudioPreset.QUICK_CUT -> copy(
            overlapMs = 2000, beatSync = false, pitchLock = false,
            bassSwap = true, filterSweep = false, echoOut = false, vocalDuckDb = 0f, preset = p
        )
        StudioPreset.ECHO_BREAKDOWN -> copy(
            overlapMs = 4800, beatSync = true, pitchLock = true,
            bassSwap = false, filterSweep = true, echoOut = true, vocalDuckDb = -1.0f, preset = p
        )
        StudioPreset.VOCAL_SAFE -> copy(
            overlapMs = 3200, beatSync = true, pitchLock = true,
            bassSwap = true, filterSweep = false, echoOut = false, vocalDuckDb = -3.2f, preset = p
        )
    }

    fun toPlan(basePlan: AutoMixPlan, maxOverlap: Int, maxCue: Int): AutoMixPlan {
        val effMatch = basePlan.matched && beatSync
        return basePlan.copy(
            blendMs = overlapMs.coerceIn(500, maxOverlap.coerceAtLeast(500)),
            entrySkipMs = cueInMs.coerceIn(0, maxCue.coerceAtLeast(0)),
            initialTempoRatio = if (effMatch && pitchLock) basePlan.initialTempoRatio else 1.0f,
            matched = effMatch
        )
    }

    fun serialize(): String = studioJson.encodeToString(serializer(), this)

    companion object {
        private val studioJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

        fun deserialize(raw: String?): StudioMixConfig? {
            if (raw.isNullOrBlank()) return null
            if (raw.trimStart().startsWith("{")) {
                return runCatching { studioJson.decodeFromString(serializer(), raw) }.getOrNull()
            }
            val parts = raw.split(",")
            val overlap = parts.getOrNull(0)?.toIntOrNull()?.takeIf { it in 500..16000 } ?: return null
            val cue = parts.getOrNull(1)?.toIntOrNull()?.takeIf { it in 0..8000 } ?: return null
            return StudioMixConfig(overlapMs = overlap, cueInMs = cue)
        }
    }
}

data class StudioPair(
    val assetKey: String,
    val first: File,
    val second: File,
    val titleA: String,
    val titleB: String,
    val durationMs: Long,
    val maxOverlap: Int,
    val maxCue: Int,
    val tail: BeatAnalysis,
    val head: BeatAnalysis,
    val plan: AutoMixPlan,
    val saved: AutoMixPlan?,
    val config: StudioMixConfig = StudioMixConfig(overlapMs = plan.blendMs, cueInMs = plan.entrySkipMs, beatSync = plan.matched),
    val savedConfig: StudioMixConfig? = null
)

/** Cues apply only to these exact local file versions. The preferences contain no stream URLs. */
internal fun studioKey(a: File, b: File): String =
    listOf(a, b).joinToString("|", prefix = "studio.v1|") { "${it.name}:${it.length()}:${it.lastModified()}" }

/**
 * Preview renders through the production SharedPcmMixerEngine DSP pipeline
 * (PolyphaseResampler -> WsolaTimeStretcher -> DynamicMixEq -> EchoOutEffect -> Equal-Power Mix -> TruePeakLimiter)
 * over a single AudioTrack, leaving the MediaSession queue and its position intact.
 */
internal suspend fun previewStudio(
    context: Context,
    pair: StudioPair,
    plan: AutoMixPlan,
    protectHeadroom: Boolean,
    config: StudioMixConfig? = null
) {
    val effConfig = config ?: StudioMixConfig(
        overlapMs = plan.blendMs,
        cueInMs = plan.entrySkipMs,
        beatSync = plan.matched,
        bassSwap = plan.matched || plan.kind == MixPlanKind.CROSSFADE,
        filterSweep = plan.kind == MixPlanKind.PHRASE_MIX
    )
    val effPlan = effConfig.toPlan(plan, pair.maxOverlap, pair.maxCue)
    val ctxUs = 2_000_000L
    val cueOutUs = effConfig.cueOutOffsetMs.coerceIn(0, 6000).toLong() * 1000L
    val tailLenUs = (effPlan.blendMs.toLong() * 1000L + ctxUs + cueOutUs + 500_000L).coerceAtLeast(6_000_000L)
    val startAUs = (pair.durationMs * 1000L - tailLenUs).coerceAtLeast(0L)
    val headLenUs = (effPlan.entrySkipMs.toLong() * 1000L + effPlan.blendMs.toLong() * 1000L + ctxUs + 1_000_000L)
        .coerceAtLeast(8_000_000L)

    val pcmA = AudioPcmAnalyzer.decodeStereoPcmRange(Uri.fromFile(pair.first).toString(), startAUs, (tailLenUs - cueOutUs).coerceAtLeast(3_000_000L))
        ?: return
    val pcmB = AudioPcmAnalyzer.decodeStereoPcmRange(Uri.fromFile(pair.second).toString(), 0L, headLenUs)
        ?: return
    coroutineContext.ensureActive()

    val (outTrim, inTrim) = AutoMixPlanner.loudnessMatchTrims(pair.tail.endRmsDb, pair.head.startRmsDb)
    val baseDuck = AutoMixPlanner.vocalDuckDb(pair.tail, pair.head)
    val vocalDuckDb = if (effConfig.vocalDuckDb < -0.1f) effConfig.vocalDuckDb else baseDuck
    val outRate = pcmA.sampleRate.coerceIn(8_000, 192_000)
    val mixed = withContext(Dispatchers.Default) {
        SharedPcmMixerEngine.renderOffline(
            pcmA = pcmA.samples.copyOf(pcmA.sampleCount),
            rateA = pcmA.sampleRate,
            pcmB = pcmB.samples.copyOf(pcmB.sampleCount),
            rateB = pcmB.sampleRate,
            plan = effPlan,
            outputRate = outRate,
            contextFrames = outRate * 2,
            protectHeadroom = protectHeadroom,
            bassSwap = effConfig.bassSwap,
            filterSweep = effConfig.filterSweep,
            vocalDuckDb = vocalDuckDb,
            outgoingTrimGain = outTrim,
            incomingTrimGain = inTrim,
            echoOut = effConfig.echoOut
        )
    }
    if (mixed.isEmpty()) return

    withContext(Dispatchers.IO) {
        val minBuf = AudioTrack.getMinBufferSize(outRate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_FLOAT)
            .coerceAtLeast(4096 * 4)
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(outRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .build()
            )
            .setBufferSizeInBytes(minBuf * 2)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        try {
            track.play()
            var offset = 0
            val chunk = 4096
            while (offset < mixed.size) {
                coroutineContext.ensureActive()
                val n = minOf(chunk, mixed.size - offset)
                val written = track.write(mixed, offset, n, AudioTrack.WRITE_BLOCKING)
                if (written <= 0) break
                offset += written
            }
        } finally {
            runCatching { track.stop() }
            runCatching { track.release() }
        }
    }
}

package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.FlowStage
import kotlin.math.abs
import kotlin.math.*

internal object StageBus {
    @Volatile var config = FlowStage()
    @Volatile var comparing = false
    @Volatile var watching: String? = null
    @Volatile var screenOpen = false
    @Volatile var readingFor: String? = null
    @Volatile var reading = 0L
    @Volatile var timestamp = 0L
}

// Packed percentages avoid per-frame allocation on the audio thread.
internal class StageMeter {
    private var low = 0f
    private var body = 0f
    private var bass = 0f
    private var middle = 0f
    private var high = 0f
    private var count = 0
    private var owner: String? = null
    var tilt = 0f
        private set
    fun clear() {
        low = 0f; body = 0f; bass = 0f; middle = 0f; high = 0f; count = 0; tilt = 0f
    }
    fun prepare() {
        if (owner != StageBus.watching) {
            owner = StageBus.watching
            clear()
        }
    }
    fun sample(x: Float, rate: Int) {
        low += (x-low) * (1257f / (rate+1257f))
        body += (x-body) * (18850f / (rate+18850f))
        val a = 3f/rate
        bass += (low*low-bass)*a
        middle += ((body-low)*(body-low)-middle)*a
        high += ((x-body)*(x-body)-high)*a
        if (++count < rate/5) return
        count = 0
        val sum = bass+middle+high
        if (sum < 1e-9f) return
        val b = (100*bass/sum).roundToInt()
        val h = (100*high/sum).roundToInt().coerceAtMost(100-b)
        tilt += (((b-35-h*.7f)/50f).coerceIn(-1f,1f)-tilt)*.18f
        if (owner != null && owner == StageBus.watching) {
            StageBus.reading = (rate.toLong() shl 16) or (b.toLong() shl 8) or h.toLong()
            StageBus.readingFor = owner
            StageBus.timestamp = System.nanoTime()
        }
    }
}

// One instance per PCM sink. No buffer allocations or locks on the render thread.
internal class FlowStageProcessor {
    // Peaking filters in transposed direct form II. Recalculate only on curve/rate changes.
    private class Band {
        var active = false
        private var b0 = 1f
        private var b1 = 0f
        private var b2 = 0f
        private var a2 = 0f
        private val z1 = FloatArray(2)
        private val z2 = FloatArray(2)
        fun clear() { z1.fill(0f); z2.fill(0f) }
        fun tune(hz: Double, db: Int, rate: Int) {
            clear()
            active = db != 0 && hz < rate * .48
            if (!active) return
            val w = 2 * PI * hz / rate
            val gain = 10.0.pow(db / 40.0)
            val alpha = sin(w) / 2.8
            val norm = 1 / (1 + alpha / gain)
            b0 = ((1 + alpha * gain) * norm).toFloat()
            b1 = (-2 * cos(w) * norm).toFloat()
            b2 = ((1 - alpha * gain) * norm).toFloat()
            a2 = ((1 - alpha / gain) * norm).toFloat()
        }
        fun filter(x: Float, c: Int): Float {
            val y = b0 * x + z1[c]
            z1[c] = b1 * (x - y) + z2[c]
            z2[c] = b2 * x - a2 * y
            return y
        }
    }
    private val meter = StageMeter()
    private var measuring = false
    private var focus = 0f
    private var presenceLow = 0f
    private var bassMix = 0f
    private var vocalMix = 0f
    private val bands = Array(10) { Band() }
    private var filtering = false
    private val sides = FloatArray(8192)
    private var shadow = 0f
    private var energy = 0f
    private var limiter = 1f
    private val delay = FloatArray(8192)
    private var cursor = 0
    private var history = 0
    private var low = 0f
    private var peak = 0f
    private var spread = 0f
    private var mix = 0f
    private var rate = 0
    private var config = FlowStage()
    private var target = 0f
    var left = 0f
        private set
    var right = 0f
        private set

    fun reset() {
        meter.clear()
        focus = 0f; presenceLow = 0f; bassMix = 0f; vocalMix = 0f
        bands.forEach { it.clear() }
        shadow = 0f
        energy = 0f
        limiter = 1f
        history = 0
        low = 0f
        peak = 0f
        spread = 0f
        mix = 0f
    }

    fun begin(sampleRate: Int, stage: FlowStage, bypass: Boolean): Boolean {
        if (rate != sampleRate || config.curve != stage.curve) {
            reset()
            filtering = false
            for (i in bands.indices) {
                bands[i].tune(31.25 * (1 shl i), stage.curve.getOrNull(i) ?: 0, sampleRate.coerceIn(8000, 192000))
                filtering = filtering || bands[i].active
            }
        }
        rate = sampleRate.coerceIn(8000, 192000)
        config = stage
        target = if (stage.enabled && !bypass) 1f else 0f
        meter.prepare()
        measuring = StageBus.watching != null || (stage.enabled && stage.smartTone)
        if (target == 0f && mix == 0f) {
            if (history > 0) reset()
            return false
        }
        return true
    }

    fun measure(l: Float, r: Float) {
        meter.sample((l+r)*.5f, rate)
    }

    fun frame(l: Float, r: Float) {
        if (measuring) measure(l,r)
        var xl = l
        var xr = r
        if (filtering) for (band in bands) if (band.active) {
            xl = band.filter(xl, 0)
            xr = band.filter(xr, 1)
        }
        val mid = (xl + xr) * .5f
        val side = (xl - xr) * .5f
        energy += (mid * mid + side * side - energy) * (4f / rate)
        // Low-pass contralateral feed with a short interaural delay, preserving mono.
        val offset = rate * 32 / 100000
        val far = if (history >= offset) sides[(cursor - offset) and 8191] else 0f
        shadow += (far - shadow) * (4600f / (rate + 4600f))
        val rear = rate * 7 / 1000
        val diffuse = if (history >= rear) sides[(cursor - rear) and 8191] else 0f
        sides[cursor] = side
        low += (mid - low) * (1100f / rate)
        peak = max(max(abs(l), abs(r)), peak * (1f - 6f / rate))
        spread += (abs(side) - spread) * (12f / rate)
        // Reduce widening for signals that already carry strong side information.
        val amount = if (config.adaptive) 1f / (1f + 8f * spread) else 1f
        val width = config.width * .01f
        val wide = when {
            config.surround -> side * 1.08f - shadow * .26f + diffuse * .17f
            else -> (side - shadow * config.crossfeed * .004f) *
                (1f + width * if (width > 0) .65f * amount else 1f)
        }
        val tint = config.tone * .003f
        // Smooth boosts and correct broad spectral imbalance slowly in adaptive mode.
        val tilt = if (config.smartTone) meter.tilt else 0f
        bassMix += (config.bass*.007f - .24f*tilt - bassMix)*(60f/rate)
        vocalMix += (config.presence*.006f + .16f*max(0f,tilt) - vocalMix)*(60f/rate)
        focus += (mid-focus)*(21000f/(rate+21000f))
        presenceLow += (mid-presenceLow)*(1900f/(rate+1900f))
        val center = mid + tint * (mid - 2f * low) + low*bassMix + (focus-presenceLow)*vocalMix
        val a = rate * when(config.space) { 1 -> 23; 2 -> 9; else -> 13 } / 1000
        val b = rate * when(config.space) { 1 -> 41; 2 -> 35; else -> 29 } / 1000
        val early = if (history >= a) delay[(cursor - a) and 8191] else 0f
        val late = if (history >= b) delay[(cursor - b) and 8191] else 0f
        delay[cursor] = mid + when(config.space) { 1 -> .34f*late; 2 -> .18f*early; else -> 0f }
        cursor = (cursor + 1) and 8191
        if (history < 8192) history++
        val room = config.room * .0025f + if (config.surround) .09f else 0f
        val gain = if (config.smartLevel) (0.16f / sqrt(energy + .001f)).coerceIn(.45f, 1.25f)
            else 1f / (1f + config.night * .018f * peak)
        val x = (center + wide + room * early) * gain
        val y = (center - wide + room * late) * gain
        // Linked stereo peak limiter, instantaneous attack and gradual recovery.
        limiter = min(1f / max(1f, max(abs(x), abs(y))), limiter + (1f - limiter) * (14f / rate))
        val scale = limiter
        val step = 100f / rate
        mix += (target - mix).coerceIn(-step, step)
        left = l + (x * scale - l) * mix
        right = r + (y * scale - r) * mix
    }
}

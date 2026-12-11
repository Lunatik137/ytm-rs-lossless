package com.ytmrs.lossless.player

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.ln1p
import kotlin.math.pow
import kotlin.math.sqrt

/** Pitch-class estimate from a decoded excerpt. Root zero is C. */
data class LocalKey(val root: Int, val minor: Boolean, val confidence: Double) {
    fun isCompatible(other: LocalKey): Boolean {
        val majorRoot = (root + if (minor) 3 else 0) % 12
        val otherRoot = (other.root + if (other.minor) 3 else 0) % 12
        return Math.floorMod(majorRoot - otherRoot, 12) in setOf(0, 5, 7)
    }
}

/** Off-playback-thread Goertzel bank. Aggregate spectra across short Hann windows.
 * Three octaves limit sensitivity to the fundamental register of each instrument.
 */
internal class Tonality(inputRate: Int) {
    private val stride = (inputRate / 6000).coerceAtLeast(1)
    private val rate = inputRate.toDouble() / stride
    private val block = DoubleArray((rate * 0.35).toInt().coerceAtLeast(128))
    private val window = DoubleArray(block.size) { 0.5 - 0.5 * cos(2 * PI * it / (block.size - 1)) }
    private val bins = DoubleArray(36) {
        val frequency = 440.0 * 2.0.pow((48 + it - 69) / 12.0)
        2 * cos(2 * PI * frequency / rate)
    }
    private val chroma = DoubleArray(12)
    private var count = 0
    private var sum = 0.0
    private var position = 0
    private var frames = 0

    fun sample(mono: Float) {
        sum += mono
        if (++count < stride) return
        block[position] = sum / count * window[position]
        sum = 0.0
        count = 0
        if (++position != block.size) return
        position = 0
        frames++
        for (i in bins.indices) {
            val coefficient = bins[i]
            var prev = 0.0
            var older = 0.0
            for (x in block) {
                val next = x + coefficient * prev - older
                older = prev
                prev = next
            }
            val energy = (prev * prev + older * older - coefficient * prev * older).coerceAtLeast(0.0)
            chroma[i % 12] += ln1p(sqrt(energy))
        }
    }

    fun estimate(): LocalKey? {
        if (frames < 3) return null
        val mean = chroma.average()
        val norm = sqrt(chroma.sumOf { (it - mean) * (it - mean) })
        if (norm < 1e-6) return null
        var best = Double.NEGATIVE_INFINITY
        var runnerUp = best
        var root = 0
        var minor = false
        for ((mode, profile) in profiles.withIndex()) {
            for (tonic in 0 until 12) {
                var score = 0.0
                for (i in 0 until 12) score += profile[i] * (chroma[(tonic + i) % 12] - mean) / norm
                if (score > best) {
                    runnerUp = best
                    best = score
                    root = tonic
                    minor = mode == 1
                } else if (score > runnerUp) runnerUp = score
            }
        }
        // Margin and correlation are evidence of tonality, not calibrated probabilities.
        return LocalKey(root, minor, (best * (best - runnerUp)).coerceIn(0.0, 1.0))
    }

    companion object {
        private val profiles = arrayOf(
            doubleArrayOf(6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88),
            doubleArrayOf(6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17)
        ).map { profile ->
            val mean = profile.average()
            val norm = sqrt(profile.sumOf { (it - mean) * (it - mean) })
            DoubleArray(profile.size) { (profile[it] - mean) / norm }
        }
    }
}

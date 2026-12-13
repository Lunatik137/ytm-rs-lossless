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
    private val rate = inputRate.coerceAtLeast(8000).toDouble()
    private val bins = DoubleArray(36) { bin ->
        val freq = 261.6255653 * 2.0.pow(bin / 12.0) * 0.5
        2.0 * cos(2.0 * PI * freq / rate)
    }
    private val s1 = DoubleArray(36)
    private val s2 = DoubleArray(36)
    private val energies = DoubleArray(36)
    private var samples = 0

    fun sample(mono: Float) {
        val x = mono.toDouble()
        for (b in 0 until 36) {
            val s = x + bins[b] * s1[b] - s2[b]
            s2[b] = s1[b]
            s1[b] = s
        }
        samples++
        if (samples >= 4096) flushBlock()
    }

    private fun flushBlock() {
        if (samples == 0) return
        for (b in 0 until 36) {
            val e = (s1[b] * s1[b] + s2[b] * s2[b] - bins[b] * s1[b] * s2[b]).coerceAtLeast(0.0)
            energies[b] += e
            s1[b] = 0.0
            s2[b] = 0.0
        }
        samples = 0
    }

    fun estimate(): LocalKey? {
        flushBlock()
        val chroma = DoubleArray(12)
        for (b in 0 until 36) chroma[b % 12] += energies[b]
        val tot = chroma.sum()
        if (tot <= 1e-12) return null
        for (i in 0 until 12) chroma[i] /= tot

        val cMean = 1.0 / 12.0
        fun corr(profile: DoubleArray, shift: Int): Double {
            var pMean = 0.0
            for (v in profile) pMean += v
            pMean /= 12.0
            var num = 0.0
            var da = 0.0
            var db = 0.0
            for (i in 0 until 12) {
                val x = chroma[(i + shift) % 12] - cMean
                val y = profile[i] - pMean
                num += x * y
                da += x * x
                db += y * y
            }
            return num / sqrt(da * db).coerceAtLeast(1e-12)
        }

        var bestRoot = 0
        var bestMinor = false
        var bestC = -2.0
        var secondC = -2.0
        for (tonic in 0 until 12) {
            for (mode in 0..1) {
                val r = corr(rawProfiles[mode], tonic)
                if (r > bestC) {
                    secondC = bestC
                    bestC = r
                    bestRoot = tonic
                    bestMinor = mode == 1
                } else if (r > secondC) {
                    secondC = r
                }
            }
        }
        val conf = (bestC.coerceAtLeast(0.0) * (bestC - secondC).coerceAtLeast(0.0) * 3.0).coerceIn(0.0, 1.0)
        return LocalKey(bestRoot, bestMinor, conf)
    }

    companion object {
        private val rawProfiles = arrayOf(
            doubleArrayOf(6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88),
            doubleArrayOf(6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17)
        )
    }
}

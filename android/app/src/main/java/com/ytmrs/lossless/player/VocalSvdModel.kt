package com.ytmrs.lossless.player

import android.content.Context
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pure Kotlin/JVM runtime for the Jamendo-trained Singing Voice Detection model
 * (`temporal_mlp_harmonic_hmm`: 108 spectral + harmonicity + temporal-delta features ->
 * MLP(48, 24) -> 2-state Viterbi HMM smoother).
 *
 * Designed strictly for background analysis off the realtime audio thread.
 */
internal class VocalSvdModel private constructor(
    private val mean: FloatArray,
    private val scale: FloatArray,
    private val w0: Array<FloatArray>,
    private val b0: FloatArray,
    private val w1: Array<FloatArray>,
    private val b1: FloatArray,
    private val w2: FloatArray,
    private val b2: FloatArray,
    val threshold: Float,
    private val stayProb: Float
) {
    data class Analysis(
        val vocalMean: Float,
        val vocalProfile: List<Float>, // 0.512s steps aligned with 16kHz hop 256 * 32
        val activeFraction: Float
    )

    fun analyze(pcm: FloatArray, numFrames: Int, sampleRate: Int): Analysis? {
        if (numFrames < sampleRate * 2 || pcm.isEmpty()) return null
        val targetRate = RATE
        val srcLimit = numFrames.coerceAtMost(pcm.size)
        val mono16k = if (sampleRate == targetRate) {
            pcm.copyOf(srcLimit)
        } else {
            val outLen = ((srcLimit.toLong() * targetRate) / sampleRate).toInt()
            if (outLen < FFT * 4) return null
            val step = sampleRate.toDouble() / targetRate
            FloatArray(outLen) { i ->
                val pos = i * step
                val i0 = pos.toInt().coerceIn(0, srcLimit - 1)
                val i1 = (i0 + 1).coerceIn(0, srcLimit - 1)
                val frac = (pos - i0).toFloat()
                pcm[i0] + (pcm[i1] - pcm[i0]) * frac
            }
        }

        val numRaw = ((mono16k.size - FFT) / HOP) + 1
        if (numRaw <= CONTEXT * 2 + 4) return null

        val spectral = Array(numRaw) { FloatArray(BANDS) }
        val enriched = Array(numRaw) { FloatArray(4) } // std, max-min, flux, harm
        val fftRe = FloatArray(FFT)
        val fftIm = FloatArray(FFT)
        val acRe = FloatArray(FFT * 2)
        val acIm = FloatArray(FFT * 2)
        val power = FloatArray(FFT / 2 + 1)

        for (f in 0 until numRaw) {
            val base = f * HOP
            for (k in 0 until FFT) {
                val w = HANN_512[k]
                val s = mono16k[base + k] * w
                fftRe[k] = s
                fftIm[k] = 0f
                acRe[k] = s
                acIm[k] = 0f
            }
            for (k in FFT until FFT * 2) {
                acRe[k] = 0f
                acIm[k] = 0f
            }

            fft512(fftRe, fftIm, false)
            var totSpec = 0.0
            for (b in 0..FFT / 2) {
                val p = fftRe[b] * fftRe[b] + fftIm[b] * fftIm[b]
                power[b] = p
                totSpec += p
            }
            val denom = totSpec + 1e-10
            val specRow = spectral[f]
            for (band in 0 until BANDS) {
                val lo = BAND_BIN_START[band]
                val hi = BAND_BIN_END[band]
                var sumB = 0.0
                for (bin in lo until hi) sumB += power[bin]
                val normB = (sumB / denom).coerceAtLeast(1e-8)
                specRow[band] = ln(normB).toFloat()
            }

            // Vocal-band spectral contrast (indices 3..15)
            var vMean = 0f
            var vMin = Float.POSITIVE_INFINITY
            var vMax = Float.NEGATIVE_INFINITY
            for (k in 3 until 16) {
                val v = specRow[k]
                vMean += v
                if (v < vMin) vMin = v
                if (v > vMax) vMax = v
            }
            vMean /= 13f
            var vVar = 0f
            for (k in 3 until 16) {
                val d = specRow[k] - vMean
                vVar += d * d
            }
            val vStd = sqrt(vVar / 13f)
            val flux = if (f == 0) 0f else {
                var fAcc = 0f
                val prev = spectral[f - 1]
                for (k in 0 until BANDS) fAcc += abs(specRow[k] - prev[k])
                fAcc / BANDS
            }

            // Autocorrelation harmonic pitch salience (75..450 Hz -> lags 35..213 @ 16 kHz)
            fft1024(acRe, acIm, false)
            for (k in 0 until FFT * 2) {
                val magSq = acRe[k] * acRe[k] + acIm[k] * acIm[k]
                acRe[k] = magSq
                acIm[k] = 0f
            }
            fft1024(acRe, acIm, true)
            val e0 = max(acRe[0], 1e-10f)
            var maxSal = 0f
            for (lag in 35..213) {
                val s = acRe[lag] / e0
                if (s > maxSal) maxSal = s
            }
            enriched[f][0] = vStd
            enriched[f][1] = vMax - vMin
            enriched[f][2] = flux
            enriched[f][3] = maxSal
        }

        // Aggregate 64-frame context windows every 32 raw frames (0.512s hop).
        val centers = ArrayList<Int>((numRaw / BINS_PER_STEP) + 1)
        var c = CONTEXT
        while (c < numRaw - CONTEXT) {
            centers.add(c)
            c += BINS_PER_STEP
        }
        if (centers.isEmpty()) return null

        val m = centers.size
        val baseMean20 = Array(m) { FloatArray(BANDS) }
        val feats = Array(m) { FloatArray(FEAT_DIM) }
        val invWin = 1f / (CONTEXT * 2)
        val invHalf = 1f / CONTEXT

        for (i in 0 until m) {
            val center = centers[i]
            val row = feats[i]
            val bm = baseMean20[i]
            // [0..19] mean, [20..39] std, [40..59] abs delta
            for (k in 0 until BANDS) {
                var sum = 0f
                var sumPre = 0f
                var sumPost = 0f
                for (t in center - CONTEXT until center + CONTEXT) {
                    val v = spectral[t][k]
                    sum += v
                    if (t < center) sumPre += v else sumPost += v
                }
                val mu = sum * invWin
                bm[k] = mu
                row[k] = mu
                var varAcc = 0f
                for (t in center - CONTEXT until center + CONTEXT) {
                    val d = spectral[t][k] - mu
                    varAcc += d * d
                }
                row[20 + k] = sqrt(varAcc * invWin)
                row[40 + k] = abs(sumPost * invHalf - sumPre * invHalf)
            }
            // [60..63] enriched mean, [64..67] enriched std
            for (e in 0 until 4) {
                var sum = 0f
                for (t in center - CONTEXT until center + CONTEXT) sum += enriched[t][e]
                val mu = sum * invWin
                row[60 + e] = mu
                var varAcc = 0f
                for (t in center - CONTEXT until center + CONTEXT) {
                    val d = enriched[t][e] - mu
                    varAcc += d * d
                }
                row[64 + e] = sqrt(varAcc * invWin)
            }
        }
        // [68..87] prev-step delta, [88..107] next-step delta
        for (i in 0 until m) {
            val cur = baseMean20[i]
            val prev = baseMean20[(i - 1).coerceAtLeast(0)]
            val next = baseMean20[(i + 1).coerceAtMost(m - 1)]
            val row = feats[i]
            for (k in 0 until BANDS) {
                row[68 + k] = cur[k] - prev[k]
                row[88 + k] = next[k] - cur[k]
            }
        }

        val rawProbs = FloatArray(m) { forwardMlp(feats[it]) }
        val smoothed = hmmSmooth(rawProbs, stayProb)
        val profile = List(m) { smoothed[it] }
        val meanProb = smoothed.average().toFloat().coerceIn(0f, 1f)
        val activeFrac = smoothed.count { it >= threshold }.toFloat() / m
        return Analysis(meanProb, profile, activeFrac)
    }

    private fun forwardMlp(x: FloatArray): Float {
        val h0 = FloatArray(b0.size)
        for (j in h0.indices) h0[j] = b0[j]
        for (i in 0 until FEAT_DIM) {
            val xi = (x[i] - mean[i]) / scale[i].coerceAtLeast(1e-6f)
            val wi = w0[i]
            for (j in h0.indices) h0[j] += xi * wi[j]
        }
        for (j in h0.indices) if (h0[j] < 0f) h0[j] = 0f

        val h1 = FloatArray(b1.size)
        for (j in h1.indices) h1[j] = b1[j]
        for (i in h0.indices) {
            val v = h0[i]
            if (v > 0f) {
                val wi = w1[i]
                for (j in h1.indices) h1[j] += v * wi[j]
            }
        }
        for (j in h1.indices) if (h1[j] < 0f) h1[j] = 0f

        var logit = b2[0]
        for (i in h1.indices) logit += h1[i] * w2[i]
        return (1.0 / (1.0 + exp(-logit.coerceIn(-40f, 40f).toDouble()))).toFloat()
    }

    private fun hmmSmooth(probs: FloatArray, stay: Float): FloatArray {
        val n = probs.size
        if (n == 0) return probs
        val lpStay = ln(stay.toDouble())
        val lpSwitch = ln((1.0 - stay).coerceAtLeast(1e-6))
        val dp = Array(n) { DoubleArray(2) }
        val back = Array(n) { IntArray(2) }
        val p0 = probs[0].toDouble().coerceIn(1e-4, 1.0 - 1e-4)
        dp[0][0] = ln(1.0 - p0)
        dp[0][1] = ln(p0)

        for (i in 1 until n) {
            val pi = probs[i].toDouble().coerceIn(1e-4, 1.0 - 1e-4)
            val e0 = ln(1.0 - pi)
            val e1 = ln(pi)
            val c00 = dp[i - 1][0] + lpStay
            val c10 = dp[i - 1][1] + lpSwitch
            if (c00 >= c10) {
                dp[i][0] = c00 + e0; back[i][0] = 0
            } else {
                dp[i][0] = c10 + e0; back[i][0] = 1
            }
            val c01 = dp[i - 1][0] + lpSwitch
            val c11 = dp[i - 1][1] + lpStay
            if (c01 >= c11) {
                dp[i][1] = c01 + e1; back[i][1] = 0
            } else {
                dp[i][1] = c11 + e1; back[i][1] = 1
            }
        }
        val states = IntArray(n)
        states[n - 1] = if (dp[n - 1][1] > dp[n - 1][0]) 1 else 0
        for (i in n - 1 downTo 1) states[i - 1] = back[i][states[i]]
        return FloatArray(n) { i ->
            if (states[i] == 1) max(probs[i], 0.55f) else min(probs[i], 0.45f)
        }
    }

    companion object {
        private const val RATE = 16_000
        private const val FFT = 512
        private const val HOP = 256
        private const val CONTEXT = 64
        private const val BINS_PER_STEP = 32
        private const val BANDS = 20
        private const val FEAT_DIM = 108

        private val HANN_512 = FloatArray(FFT) { n ->
            (0.5 - 0.5 * cos(2.0 * PI * n / (FFT - 1))).toFloat()
        }

        private val BAND_BIN_START = IntArray(BANDS)
        private val BAND_BIN_END = IntArray(BANDS)

        init {
            // Exact numpy.geomspace(95, 7500, 21) mapped onto rfftfreq(512, 1/16000)
            val edges = DoubleArray(BANDS + 1) { k -> 95.0 * (7500.0 / 95.0).pow(k / 20.0) }
            val df = RATE.toDouble() / FFT
            for (b in 0 until BANDS) {
                var lo = -1
                var hi = 0
                for (bin in 0..FFT / 2) {
                    val f = bin * df
                    if (f >= edges[b] && f < edges[b + 1]) {
                        if (lo == -1) lo = bin
                        hi = bin + 1
                    }
                }
                if (lo == -1) {
                    val mid = (((edges[b] + edges[b + 1]) * 0.5) / df).roundToInt().coerceIn(0, FFT / 2)
                    lo = mid
                    hi = mid + 1
                }
                BAND_BIN_START[b] = lo
                BAND_BIN_END[b] = hi
            }
        }

        @Volatile private var cached: VocalSvdModel? = null

        fun fromContext(context: Context): VocalSvdModel? {
            cached?.let { return it }
            synchronized(this) {
                cached?.let { return it }
                val raw = runCatching {
                    context.assets.open("vocal_svd_weights.json").bufferedReader().use { it.readText() }
                }.getOrNull() ?: return null
                return parseJson(raw)?.also { cached = it }
            }
        }

        fun fromFile(file: File): VocalSvdModel? {
            cached?.let { return it }
            synchronized(this) {
                cached?.let { return it }
                if (!file.isFile) return null
                return runCatching { parseJson(file.readText()) }.getOrNull()?.also { cached = it }
            }
        }

        fun installForTest(model: VocalSvdModel?) {
            cached = model
        }

        @Serializable
        private data class SvdWeightsPayload(
            val mean: FloatArray,
            val scale: FloatArray,
            val coefs: List<List<FloatArray>>,
            val intercepts: List<FloatArray>,
            val threshold: Float,
            val stay_prob: Float = 0.93f
        )

        private val jsonParser = Json { ignoreUnknownKeys = true }

        fun parseJson(text: String): VocalSvdModel? = runCatching {
            val p = jsonParser.decodeFromString<SvdWeightsPayload>(text)
            val w2Mat = p.coefs[2]
            VocalSvdModel(
                mean = p.mean,
                scale = p.scale,
                w0 = p.coefs[0].toTypedArray(),
                b0 = p.intercepts[0],
                w1 = p.coefs[1].toTypedArray(),
                b1 = p.intercepts[1],
                w2 = FloatArray(w2Mat.size) { w2Mat[it][0] },
                b2 = p.intercepts[2],
                threshold = p.threshold,
                stayProb = p.stay_prob
            )
        }.getOrNull()

        private fun fft512(re: FloatArray, im: FloatArray, inverse: Boolean) = fftRadix2(re, im, 512, inverse)
        private fun fft1024(re: FloatArray, im: FloatArray, inverse: Boolean) = fftRadix2(re, im, 1024, inverse)

        private fun fftRadix2(re: FloatArray, im: FloatArray, n: Int, inverse: Boolean) {
            var j = 0
            for (i in 1 until n) {
                var bit = n shr 1
                while ((j and bit) != 0) {
                    j = j xor bit
                    bit = bit shr 1
                }
                j = j xor bit
                if (i < j) {
                    val tr = re[i]; re[i] = re[j]; re[j] = tr
                    val ti = im[i]; im[i] = im[j]; im[j] = ti
                }
            }
            val dir = if (inverse) 1.0 else -1.0
            var len = 2
            while (len <= n) {
                val ang = dir * 2.0 * PI / len
                val wLenRe = cos(ang)
                val wLenIm = sin(ang)
                var i = 0
                while (i < n) {
                    var wRe = 1.0
                    var wIm = 0.0
                    for (k in 0 until len / 2) {
                        val uRe = re[i + k]
                        val uIm = im[i + k]
                        val idx2 = i + k + len / 2
                        val vRe = (re[idx2] * wRe - im[idx2] * wIm).toFloat()
                        val vIm = (re[idx2] * wIm + im[idx2] * wRe).toFloat()
                        re[i + k] = uRe + vRe
                        im[i + k] = uIm + vIm
                        re[idx2] = uRe - vRe
                        im[idx2] = uIm - vIm
                        val nextWRe = wRe * wLenRe - wIm * wLenIm
                        wIm = wRe * wLenIm + wIm * wLenRe
                        wRe = nextWRe
                    }
                    i += len
                }
                len = len shl 1
            }
            if (inverse) {
                val inv = 1f / n
                for (i in 0 until n) {
                    re[i] *= inv
                    im[i] *= inv
                }
            }
        }
    }
}

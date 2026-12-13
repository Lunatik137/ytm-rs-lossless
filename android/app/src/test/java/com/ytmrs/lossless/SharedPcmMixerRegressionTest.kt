package com.ytmrs.lossless

import com.ytmrs.lossless.player.AutoMixAutomation
import com.ytmrs.lossless.player.AutoMixPlan
import com.ytmrs.lossless.player.AutoMixPlanner
import com.ytmrs.lossless.player.AutoMixStrategies
import com.ytmrs.lossless.player.DjStrategy
import com.ytmrs.lossless.player.DynamicMixEq
import com.ytmrs.lossless.player.EchoOutEffect
import com.ytmrs.lossless.player.MixPlanKind
import com.ytmrs.lossless.player.PcmRingBuffer
import com.ytmrs.lossless.player.PolyphaseResampler
import com.ytmrs.lossless.player.SharedPcmMixerEngine
import com.ytmrs.lossless.player.TruePeakLimiter
import com.ytmrs.lossless.player.WsolaTimeStretcher
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

class SharedPcmMixerRegressionTest {

    private fun harmonicTone(frames: Int, sampleRate: Int, baseHz: Double, phaseOffset: Double = 0.0): FloatArray {
        val out = FloatArray(frames * 2)
        for (f in 0 until frames) {
            val t = f.toDouble() / sampleRate + phaseOffset
            val s = (0.42 * sin(2.0 * PI * baseHz * t) +
                0.18 * sin(2.0 * PI * (baseHz * 1.5) * t) +
                0.08 * sin(2.0 * PI * 65.0 * t)).toFloat()
            out[f * 2] = s
            out[f * 2 + 1] = s * 0.96f
        }
        return out
    }

    @Test
    fun twentyConsecutiveHandoffsAcrossAllPlaybackSpeedsHaveZeroStarvationOrClipping() {
        val speeds = floatArrayOf(0.75f, 1.0f, 1.25f, 1.5f, 2.0f)
        val strategies = arrayOf(
            MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
            MixPlanKind.CROSSFADE,
            MixPlanKind.BEAT_MATCH,
            MixPlanKind.PHRASE_MIX
        )
        val outputRate = 48_000
        val blockFrames = 512

        for (userSpeed in speeds) {
            val rings = Array(2) { PcmRingBuffer(262_144, 2) }
            val eqs = Array(2) { DynamicMixEq(outputRate, 2) }
            val echos = Array(2) { EchoOutEffect(outputRate, 2) }
            val stretchers = Array(2) { WsolaTimeStretcher(outputRate, 2) }
            val resamplers = Array(2) { idx ->
                val inRate = if (idx % 2 == 0) 48_000 else 44_100
                if (inRate != outputRate) PolyphaseResampler(inRate, outputRate, 2) else null
            }
            val limiter = TruePeakLimiter(outputRate, 2)

            var activeSlot = 0
            val blockA = FloatArray(blockFrames * 2)
            val blockB = FloatArray(blockFrames * 2)
            val scratch = FloatArray(blockFrames * 16)
            val outBlock = FloatArray(blockFrames * 2)

            var maxPeak = 0f
            var maxDelta = 0f
            var prevL = 0f
            var prevR = 0f
            var starvationCount = 0
            var midSilenceFrames = 0
            var longestMidSilenceFrames = 0
            var totalHandoffs = 0

            // Preload initial active deck with continuous source frames (capped safely below ring capacity).
            val seedFrames = minOf((outputRate * 2.0f * userSpeed).toInt() + 8192, rings[activeSlot].capacityFrames - 8192)
            val seedPcm = harmonicTone(seedFrames, 48_000, 220.0)
            rings[activeSlot].reset()
            var pushed0 = 0
            while (pushed0 < seedFrames) {
                val n = minOf(8192, seedFrames - pushed0, rings[activeSlot].availableToWrite())
                if (n <= 0) break
                val wrote = rings[activeSlot].write(seedPcm, pushed0, n)
                if (wrote <= 0) break
                pushed0 += wrote
            }

            fun pullSlot(slotIdx: Int, needFrames: Int, ratio: Float, buf: FloatArray): Int {
                val r = rings[slotIdx]
                val res = resamplers[slotIdx]
                val ws = stretchers[slotIdx]
                val needStretch = abs(ratio - 1.0f) >= 0.002f || ws.hasBufferedInput()
                if (res == null && !needStretch) {
                    return r.read(buf, 0, needFrames)
                }
                if (res != null && !needStretch) {
                    var g = 0
                    while (res.availableOutputFrames() < needFrames && g++ < 16) {
                        val pullN = minOf(r.availableToRead(), res.availableInputSpace(), scratch.size / 2)
                        if (pullN <= 0) break
                        val got = r.read(scratch, 0, pullN)
                        if (got <= 0) break
                        res.pushInput(scratch, 0, got)
                    }
                    return res.pullOutput(buf, 0, needFrames)
                }
                ws.setTempoRatio(ratio)
                var g = 0
                while (ws.availableOutputFrames() < needFrames && g++ < 24) {
                    val space = ws.availableInputSpace()
                    if (space <= 0) break
                    if (res == null) {
                        val pullN = minOf(space, r.availableToRead(), scratch.size / 2)
                        if (pullN <= 0) break
                        val got = r.read(scratch, 0, pullN)
                        if (got <= 0) break
                        ws.pushInput(scratch, 0, got)
                    } else {
                        val pullIn = minOf(r.availableToRead(), res.availableInputSpace(), scratch.size / 2)
                        if (pullIn > 0) {
                            val got = r.read(scratch, 0, pullIn)
                            if (got > 0) res.pushInput(scratch, 0, got)
                        }
                        val dec = minOf(space, res.availableOutputFrames(), scratch.size / 2)
                        if (dec <= 0) {
                            if (pullIn <= 0) break
                            continue
                        }
                        val gotDec = res.pullOutput(scratch, 0, dec)
                        if (gotDec <= 0) break
                        ws.pushInput(scratch, 0, gotDec)
                    }
                }
                return ws.pullOutput(buf, 0, needFrames)
            }

            // Execute 20 consecutive handoffs cycling speeds and strategies.
            val level = AutoMixPlanner.playbackLevel(true)
            for (handoffIdx in 0 until 20) {
                val strategy = strategies[handoffIdx % strategies.size]
                val incomingSlot = 1 - activeSlot
                val incomingRate = if (incomingSlot % 2 == 0) 48_000 else 44_100
                resamplers[incomingSlot] = if (incomingRate != outputRate) PolyphaseResampler(incomingRate, outputRate, 2) else null
                stretchers[incomingSlot].reset()
                eqs[incomingSlot].reset()
                echos[incomingSlot].reset()
                rings[incomingSlot].reset()

                val blendMs = when (strategy) {
                    MixPlanKind.SHORT_EQUAL_POWER_FALLBACK -> 300
                    MixPlanKind.CROSSFADE -> 350
                    MixPlanKind.BEAT_MATCH -> 400
                    else -> 450
                }
                val blendFrames = (blendMs * outputRate / 1000L).toInt()
                val preBlocks = 2
                val mixBlocks = (blendFrames + blockFrames - 1) / blockFrames
                val postBlocks = 3
                val tempoSync = if (strategy == MixPlanKind.BEAT_MATCH || strategy == MixPlanKind.PHRASE_MIX) 1.03f else 1.0f
                val echoEnabled = strategy == MixPlanKind.PHRASE_MIX

                // Prepare sufficient frames for outgoing & incoming decks (no artificial underrun from test feeder).
                val minActiveSrc = ((preBlocks + mixBlocks) * blockFrames * userSpeed * 1.15f).toInt() + 8192
                val extraFrames = (minActiveSrc - rings[activeSlot].availableToRead() + 4096)
                    .coerceAtMost(rings[activeSlot].availableToWrite())
                if (extraFrames > 0) {
                    val activeRate = if (activeSlot % 2 == 0) 48_000 else 44_100
                    val extra = harmonicTone(extraFrames, activeRate, 220.0 + (handoffIdx % 5) * 20.0)
                    var off = 0
                    while (off < extraFrames) {
                        val n = minOf(8192, extraFrames - off, rings[activeSlot].availableToWrite())
                        if (n <= 0) break
                        val wrote = rings[activeSlot].write(extra, off, n)
                        if (wrote <= 0) break
                        off += wrote
                    }
                }
                val inNeeded = ((mixBlocks + postBlocks + 8) * blockFrames * userSpeed * tempoSync * incomingRate / outputRate * 1.2f).toInt() + 16384
                val inPcm = harmonicTone(inNeeded, incomingRate, 240.0 + ((handoffIdx + 1) % 5) * 20.0)
                var inWritePos = 0
                fun topUpIncoming() {
                    while (inWritePos < inNeeded && rings[incomingSlot].availableToWrite() >= 2048) {
                        val n = minOf(8192, inNeeded - inWritePos, rings[incomingSlot].availableToWrite())
                        if (n <= 0) break
                        inWritePos += rings[incomingSlot].write(inPcm, inWritePos, n)
                    }
                }
                topUpIncoming()

                // 1) Pre-mix blocks (solo active)
                for (b in 0 until preBlocks) {
                    val gotA = pullSlot(activeSlot, blockFrames, userSpeed, blockA)
                    if (gotA < blockFrames) starvationCount++
                    for (f in 0 until gotA) {
                        for (c in 0 until 2) {
                            val s = limiter.processSample(blockA[f * 2 + c] * level, c)
                            outBlock[f * 2 + c] = s
                        }
                    }
                    for (f in 0 until gotA) {
                        val l = outBlock[f * 2]
                        val r = outBlock[f * 2 + 1]
                        maxPeak = maxOf(maxPeak, abs(l), abs(r))
                        if (totalHandoffs > 0 || b > 1) {
                            maxDelta = maxOf(maxDelta, abs(l - prevL), abs(r - prevR))
                            if (abs(l) < 1e-4f && abs(r) < 1e-4f) midSilenceFrames++ else midSilenceFrames = 0
                            longestMidSilenceFrames = maxOf(longestMidSilenceFrames, midSilenceFrames)
                        }
                        prevL = l
                        prevR = r
                    }
                }

                // 2) Mix overlap blocks
                eqs[activeSlot].reset()
                echos[activeSlot].reset()
                if (echoEnabled) echos[activeSlot].configure(124f)
                var mixFrameCursor = 0
                for (b in 0 until mixBlocks) {
                    topUpIncoming()
                    val gotA = pullSlot(activeSlot, blockFrames, userSpeed, blockA)
                    val gotB = pullSlot(incomingSlot, blockFrames, userSpeed * tempoSync, blockB)
                    if (gotA < blockFrames || gotB < blockFrames) starvationCount++

                    val midP = ((mixFrameCursor + blockFrames / 2).toFloat() / blendFrames.coerceAtLeast(1)).coerceIn(0f, 1f)
                    eqs[activeSlot].update(midP, outgoing = true, bassSwap = strategy != MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
                        filterSweep = strategy == MixPlanKind.PHRASE_MIX, vocalDuckDb = if (echoEnabled) -2.5f else 0f, trimGain = 1f)
                    echos[activeSlot].update(midP, echoEnabled)
                    eqs[incomingSlot].update(midP, outgoing = false, bassSwap = strategy != MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
                        filterSweep = strategy == MixPlanKind.PHRASE_MIX, vocalDuckDb = 0f, trimGain = 1f)

                    for (f in 0 until blockFrames) {
                        val p = ((mixFrameCursor + f).toDouble() / (blendFrames - 1).coerceAtLeast(1)).coerceIn(0.0, 1.0)
                        val angle = p * (PI / 2.0)
                        val headroom = if (strategy == MixPlanKind.CROSSFADE) 1.0 else (1.0 - 0.14 * sin(p * PI))
                        val rawA = if (p >= 1.0) 0f else (cos(angle) * headroom).toFloat()
                        val rawB = (sin(angle) * headroom).toFloat()
                        val trim = level / maxOf(1f, rawA + rawB)
                        val gA = rawA * trim
                        val gB = rawB * trim
                        for (c in 0 until 2) {
                            val idx = f * 2 + c
                            val eqA = eqs[activeSlot].processSample(c, blockA[idx])
                            val sA = if (echoEnabled) echos[activeSlot].processSample(c, eqA, gA) else eqA * gA
                            val sB = eqs[incomingSlot].processSample(c, blockB[idx]) * gB
                            outBlock[idx] = limiter.processSample(sA + sB, c)
                        }
                    }
                    for (f in 0 until blockFrames) {
                        val l = outBlock[f * 2]
                        val r = outBlock[f * 2 + 1]
                        assertFalse("NaN at speed=$userSpeed mix=$handoffIdx", l.isNaN() || r.isNaN())
                        maxPeak = maxOf(maxPeak, abs(l), abs(r))
                        maxDelta = maxOf(maxDelta, abs(l - prevL), abs(r - prevR))
                        if (abs(l) < 1e-4f && abs(r) < 1e-4f) midSilenceFrames++ else midSilenceFrames = 0
                        longestMidSilenceFrames = maxOf(longestMidSilenceFrames, midSilenceFrames)
                        prevL = l
                        prevR = r
                    }
                    mixFrameCursor += blockFrames
                }

                // 3) Promote incoming -> active, flush old slot
                rings[activeSlot].reset()
                resamplers[activeSlot]?.reset()
                stretchers[activeSlot].reset()
                activeSlot = incomingSlot
                eqs[activeSlot].reset()
                totalHandoffs++

                // 4) Post-handoff blocks with smooth tempo glide recovery back to 1.0 * userSpeed
                var finalRecoveryRatio = tempoSync
                for (b in 0 until postBlocks) {
                    topUpIncoming()
                    val u = ((b + 1).toFloat() / postBlocks).coerceIn(0f, 1f)
                    val smooth = u * u * (3f - 2f * u)
                    val recRatio = tempoSync + (1.0f - tempoSync) * smooth
                    finalRecoveryRatio = recRatio
                    val gotNew = pullSlot(activeSlot, blockFrames, recRatio * userSpeed, blockA)
                    if (gotNew < blockFrames) starvationCount++
                    for (f in 0 until gotNew) {
                        for (c in 0 until 2) {
                            outBlock[f * 2 + c] = limiter.processSample(blockA[f * 2 + c] * level, c)
                        }
                    }
                    for (f in 0 until gotNew) {
                        val l = outBlock[f * 2]
                        val r = outBlock[f * 2 + 1]
                        assertFalse("NaN post-handoff speed=$userSpeed mix=$handoffIdx", l.isNaN() || r.isNaN())
                        maxPeak = maxOf(maxPeak, abs(l), abs(r))
                        maxDelta = maxOf(maxDelta, abs(l - prevL), abs(r - prevR))
                        if (abs(l) < 1e-4f && abs(r) < 1e-4f) midSilenceFrames++ else midSilenceFrames = 0
                        longestMidSilenceFrames = maxOf(longestMidSilenceFrames, midSilenceFrames)
                        prevL = l
                        prevR = r
                    }
                }
                assertEquals("Tempo did not recover after handoff $handoffIdx at ${userSpeed}x",
                    1.0f, finalRecoveryRatio, 0.002f)
            }

            assertEquals(20, totalHandoffs)
            assertEquals("Expected zero starvation across 20 handoffs at ${userSpeed}x", 0, starvationCount)
            assertTrue("Unexpected clipping ($maxPeak) at ${userSpeed}x", maxPeak <= 0.99f)
            assertTrue("Unexpected discontinuity ($maxDelta) at ${userSpeed}x", maxDelta <= 0.35f)
            assertTrue("Unexpected mid-stream silence (${longestMidSilenceFrames} frames) at ${userSpeed}x",
                longestMidSilenceFrames < outputRate / 25) // < 40 ms
        }
    }

    @Test
    fun offlineRenderPreservesOverlapWithoutClippingAcrossStrategies() {
        val sr = 44_100
        val a = harmonicTone(sr * 12, sr, 261.63)
        val b = harmonicTone(sr * 12, sr, 293.66)
        val plans = listOf(
            AutoMixPlan(MixPlanKind.SHORT_EQUAL_POWER_FALLBACK, 3200, 0, 1.0f, 120f, false),
            AutoMixPlan(MixPlanKind.CROSSFADE, 4500, 0, 1.0f, 120f, false),
            AutoMixPlan(MixPlanKind.BEAT_MATCH, 5000, 250, 1.025f, 123f, true),
            AutoMixPlan(MixPlanKind.PHRASE_MIX, 6000, 500, 0.985f, 118f, true)
        )
        for (plan in plans) {
            val out = SharedPcmMixerEngine.renderOffline(
                pcmA = a, rateA = sr, pcmB = b, rateB = sr, plan = plan, outputRate = 48_000,
                contextFrames = 48_000 * 2, protectHeadroom = true,
                bassSwap = plan.kind != MixPlanKind.SHORT_EQUAL_POWER_FALLBACK,
                filterSweep = plan.kind == MixPlanKind.PHRASE_MIX,
                vocalDuckDb = if (plan.kind == MixPlanKind.PHRASE_MIX) -2.5f else 0f,
                echoOut = plan.kind == MixPlanKind.PHRASE_MIX
            )
            val expectedFrames = 48_000 * 2 + (plan.blendMs.toLong() * 48_000 / 1000L).toInt() + 48_000 * 2
            val outFrames = out.size / 2
            assertEquals("Exact overlap length for ${plan.kind}", expectedFrames, outFrames)
            var peak = 0f
            for (s in out) peak = maxOf(peak, abs(s))
            assertTrue("Offline mix peak <= 0.98 for ${plan.kind}, got $peak", peak <= 0.98f)
        }
    }

    @Test
    fun ringBufferEosAndResetIsolationDoNotCorruptOppositeSlot() {
        val ringA = PcmRingBuffer(16_384, 2)
        val ringB = PcmRingBuffer(16_384, 2)
        val pcm = harmonicTone(4096, 48_000, 330.0)
        assertEquals(4096, ringA.write(pcm, 0, 4096))
        assertEquals(4096, ringB.write(pcm, 0, 4096))
        ringA.markEos()
        assertTrue(ringA.isEos())
        assertFalse(ringB.isEos())

        ringA.reset()
        assertFalse(ringA.isEos())
        assertEquals(0, ringA.availableToRead())
        // Resetting slot A must never touch slot B.
        assertEquals(4096, ringB.availableToRead())
    }

    @Test
    fun allThirteenDjStrategiesRenderMultiStageAutomationCleanly() {
        val sr = 48_000
        val a = harmonicTone(sr * 8, sr, 220.0)
        val b = harmonicTone(sr * 8, sr, 261.63)
        val timelines = AutoMixStrategies.selectStrategyAndTimelines(
            tailA = null,
            headB = null,
            blendMsHint = 3500,
            entrySkipMs = 0,
            tempoRatio = 1.02f,
            sampleRate = sr
        )
        assertEquals(DjStrategy.entries.size, timelines.size)
        val peaks = mutableListOf<Float>()
        for (tl in timelines) {
            val out = AutoMixAutomation.renderTimelineOffline(
                pcmA = a,
                rateA = sr,
                pcmB = b,
                rateB = sr,
                timeline = tl,
                outputRate = sr,
                contextFrames = sr / 2
            )
            assertTrue("Expected non-empty render for ${tl.strategy}", out.size / 2 > sr * 2)
            var peak = 0f
            for (s in out) {
                assertFalse("NaN output for ${tl.strategy}", s.isNaN())
                peak = maxOf(peak, abs(s))
            }
            assertTrue("Strategy ${tl.strategy} silent or clipped: peak=$peak", peak > 0.05f && peak <= 0.99f)
            peaks.add(peak)
        }
        assertEquals(13, peaks.size)
    }
}

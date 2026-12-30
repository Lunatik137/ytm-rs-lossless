package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.FlowStage
import org.junit.Assert.*
import org.junit.Test
import kotlin.math.abs
import kotlin.random.Random

class FlowStageTest {
    private val dsp = FlowStageProcessor()
    private val stage = FlowStage(enabled = true)

    @Test fun bypassAndFade() {
        assertFalse(dsp.begin(48000, FlowStage(), false))
        assertTrue(dsp.begin(48000, stage, false))
        repeat(2000) { dsp.frame(.4f, -.2f) }
        assertTrue(dsp.begin(48000, stage, true))
        repeat(500) { dsp.frame(.4f, -.2f) }
        assertEquals(.4f, dsp.left, .00001f)
        assertEquals(-.2f, dsp.right, .00001f)
        assertFalse(dsp.begin(48000, stage, true))
    }

    @Test fun centerAndNight() {
        dsp.begin(44100, stage.copy(width = -100, room = 0, night = 100), false)
        repeat(2000) { dsp.frame(.9f, .1f) }
        assertEquals(dsp.left, dsp.right, .00001f)
        assertTrue(dsp.left in .1f.. .3f)
    }

    @Test fun boundsAcrossRates() {
        val rng = Random(16)
        for (rate in listOf(44100, 48000, 96000, 192000)) {
            dsp.begin(rate, stage.copy(width = 100, tone = 100, room = 100), false)
            repeat(rate) {
                dsp.frame(rng.nextFloat() * 2 - 1, rng.nextFloat() * 2 - 1)
                assertTrue(abs(dsp.left) <= 1.000001f && abs(dsp.right) <= 1.000001f)
            }
        }
    }

    @Test fun tenBandGainAtCenter() {
        for (i in 0..9) {
            val curve = List(10) { if (it==i) 6 else 0 }
            dsp.begin(48000,stage.copy(room=0,curve=curve),false)
            var peak = 0f
            repeat(24000) { n ->
                val sample = .1f * kotlin.math.sin(2*Math.PI*31.25*(1 shl i)*n/48000).toFloat()
                dsp.frame(sample,sample)
                if (n>12000) peak = maxOf(peak,abs(dsp.left))
            }
            assertEquals("band $i",.1995f,peak,.035f)
        }
    }

    @Test fun crossfeedArrivesAfterDirectSound() {
        dsp.begin(48000,stage.copy(room=0,width=0,crossfeed=80),false)
        repeat(1000) { dsp.frame(0f,0f) }
        dsp.frame(.5f,0f)
        assertEquals(0f,dsp.right,.0001f)
        repeat(15) { dsp.frame(0f,0f) }
        assertTrue(dsp.right>0f)
    }

    @Test fun surroundAndLimiterReset() {
        dsp.begin(48000,stage.copy(surround=true,smartLevel=true,curve=List(10){9}),false)
        repeat(6000) {
            dsp.frame(if (it%4==0) 1f else -.8f,.98f)
            assertTrue(abs(dsp.left)<=1.000001f && abs(dsp.right)<=1.000001f)
        }
        dsp.reset()
        repeat(1600) {
            dsp.frame(0f,0f)
            assertEquals(0f,dsp.left,0f)
            assertEquals(0f,dsp.right,0f)
        }
    }

    @Test fun smartLevelExcludesNight() {
        val value = stage.copy(night=50,smartLevel=true,curve=listOf(60),crossfeed=120).bounded()
        assertEquals(0,value.night)
        assertEquals(100,value.crossfeed)
        assertEquals(10,value.curve.size)
        assertEquals(9,value.curve.first())
    }

    @Test fun roomClearsOnReset() {
        dsp.begin(48000, stage, false)
        repeat(2000) { dsp.frame(.6f, .6f) }
        dsp.reset()
        repeat(2000) {
            dsp.frame(0f, 0f)
            assertEquals(0f, dsp.left, 0f)
            assertEquals(0f, dsp.right, 0f)
        }
    }
}

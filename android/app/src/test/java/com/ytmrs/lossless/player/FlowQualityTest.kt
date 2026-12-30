package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class FlowQualityTest {
    private val t = TrackItem("01", "Nhịp", "Đan Trường")

    @Test fun acousticReferenceAndTrackIsolation() {
        val model=SongCharacter()
        val input=(48000L shl 16) or (25L shl 8) or 12L
        val evidence=BeatAnalysis(vocalActivityMean=.6f)
        repeat(11) { assertNull(model.observe(t,it+1L,input,evidence)) }
        val hint=requireNotNull(model.observe(t,12L,input,evidence))
        assertEquals("Acoustic",hint.style)
        assertEquals(50,hint.preset.presence)
        assertEquals(50,hint.preset.width)
        assertEquals(1,hint.preset.space)
        assertEquals(20,hint.preset.room)
        val other=t.copy(id="next")
        assertNull(model.observe(other,13L,input,null))
        repeat(30) { assertNull(model.observe(other,13L,input,null)) }
    }

    @Test fun characterUsesSignalsNotSongIdentity() {
        fun result(b:Int,h:Int,beat:BeatAnalysis?=null):String {
            val model=SongCharacter()
            val sample=(48000L shl 16) or (b.toLong() shl 8) or h.toLong()
            repeat(11) { model.observe(t,it+1L,sample,beat) }
            return requireNotNull(model.observe(t,12L,sample,beat)).style
        }
        assertEquals("Trầm",result(85,0))
        assertEquals("Trung âm",result(4,14))
        assertEquals("Sáng",result(10,60))
        assertEquals("Điện tử",result(51,19,BeatAnalysis(bpm=128f,confidence=.92f)))
        assertEquals("Ballad",result(14,8,BeatAnalysis(bpm=75f,confidence=.8f,vocalActivityMean=.8f)))
    }

    @Test fun avoidFlippingOnShortChange() {
        val model=SongCharacter()
        val bass=(48000L shl 16) or (47L shl 8)
        repeat(12) { model.observe(t,it+1L,bass,null) }
        val bright=(48000L shl 16) or 90L
        repeat(7) { assertEquals("Trầm",model.observe(t,it+13L,bright,null)?.style) }
    }

    @Test fun preferenceSignalsImproveRankingAcrossSeeds() {
        val pool = (0..99).map { TrackItem("id$it","Title $it","Artist $it") }
        val preferred = pool.take(10).associate { it.id to 2 }
        val baseline = FlowTaste()
        repeat(30) { seed ->
            val picks = baseline.rank(pool, emptySet(),emptySet(),seed,preferenceHits=preferred)
            assertEquals(10,picks.take(10).count { it.id in preferred })
            assertEquals(30,picks.distinctBy { it.id }.size)
        }
    }

    @Test fun homePicksDoNotRepeatListenAgain() {
        val replay = ShelfItem("Listen again",cards=listOf(CardItem(id=t.id,track=t)))
        val fresh = t.copy(id="3",title="Mới")
        val home = YtmHomeResponse(listOf(t,t.copy(id="2")),
            listOf(replay,ShelfItem("More",tracks=listOf(fresh))))
        assertEquals(listOf(fresh),home.withDistinctPicks().quickPicks)
        assertEquals(replay,home.withDistinctPicks().shelves.first())
        assertTrue(home.copy(shelves=listOf(replay.copy(title="Nghe lại"))).withDistinctPicks().quickPicks.isEmpty())
    }

    @Test fun vietnamese() {
        assertEquals("dan truong",t.artist.searchKey())
    }

    @Test fun duplicatesButKeepRemix() {
        val pool = listOf(t,t.copy(id="2",title="Nhịp (Official Audio)"),t.copy(id="3",title="Nhịp [Lyrics]"),
            t.copy(id="4",title="Nhịp (Remix)"))
        assertEquals(2, FlowTaste().rank(pool,emptySet(),emptySet(),1).size)
    }

    @Test fun cooldownAndRecovery() {
        val day = java.time.LocalDate.now().toEpochDay()
        val taste = (1..3).fold(FlowTaste()) { f,_ -> f.listen(t,false,day) }
        assertEquals(day+30,taste.restUntil[t.id])
        fun visible(f: FlowTaste) = f.rank(listOf(t),emptySet(),emptySet(),4).isNotEmpty()
        assertFalse(visible(taste))
        assertTrue(visible(taste.listen(t,true)))
        assertTrue(visible(taste.copy(restUntil=mapOf(t.id to day))))
        assertTrue(visible(taste.copy(restEnabled=false)))
    }

    @Test fun analysisBeforeEffects() {
        try {
            StageBus.watching = "fixture"
            for ((freq,band) in listOf(60 to 0,1000 to 1,9500 to 2)) {
                val dsp = FlowStageProcessor()
                assertFalse(dsp.begin(48000,FlowStage(),false))
                repeat(24000) {
                    val v = .1f*kotlin.math.sin(Math.PI*2*freq*it/48000).toFloat()
                    dsp.measure(v,v)
                }
                val b = StageBus.reading.toInt() shr 8 and 255
                val h = StageBus.reading.toInt() and 255
                assertTrue(listOf(b,100-b-h,h)[band]>50)
            }
        } finally { StageBus.watching=null }
    }

    @Test fun roomResponsesDiffer() {
        val peaks = (0..2).map { space ->
            val dsp=FlowStageProcessor()
            dsp.begin(48000,FlowStage(enabled=true,room=100,space=space),false)
            repeat(1200) { dsp.frame(0f,0f) }
            dsp.frame(.5f,.5f)
            (1..2500).first { dsp.frame(0f,0f); dsp.left>0 }
        }
        assertEquals(3,peaks.distinct().size)
    }

    @Test fun smartToneAndBoosts() {
        fun level(freq:Int, stage: FlowStage):Float {
            val dsp=FlowStageProcessor()
            dsp.begin(48000,stage,false)
            var peak=0f
            repeat(96000) {
                val v=.1f*kotlin.math.sin(Math.PI*2*freq*it/48000).toFloat()
                dsp.frame(v,v)
                if(it>90000) peak=maxOf(peak,kotlin.math.abs(dsp.left))
            }
            return peak
        }
        val plain=FlowStage(enabled=true,room=0)
        assertTrue(level(60,plain.copy(bass=90))>.13f)
        assertTrue(level(1300,plain.copy(presence=90))>.12f)
        assertTrue(level(60,plain.copy(smartTone=true))<.095f)
    }

    @Test fun queryReuseExpiryAndClear() = runBlocking {
        var time=0L
        var calls=0
        val cache = QueryCache<Int>(2,100L) {time}
        suspend fun request()=cache.get("one"){delay(10);++calls}
        assertEquals(listOf(1,1),listOf(async{request()},async{request()}).awaitAll())
        time=100L
        assertEquals(2,request())
        cache.clear()
        assertEquals(3,request())
    }
}

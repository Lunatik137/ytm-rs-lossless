package com.ytmrs.lossless.player

import com.ytmrs.lossless.data.TrackItem
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.junit.Assert.*
import org.junit.Test

class FlowTasteTest {
    @Test fun filterSpokenWordAndVideo() {
        val mixed = listOf(song(0), song(1).copy(artist = "Episode"), song(2).copy(id = "pod:2"),
            song(3).copy(youtubeVideoOnly = true), song(4).copy(durationSec = 2000))
        assertEquals(listOf(song(0)), FlowTaste().rank(mixed, emptySet(), emptySet(), 1))
    }

    @Test fun timeContextAndExplicitFeedback() {
        val taste = FlowTaste(weights = mapOf("slot/1/artist1" to 3.0, "slot/3/artist2" to 3.0))
        fun first(slot: Int) = taste.rank(listOf(song(1), song(2)), emptySet(), emptySet(), 1, slot).first()
        assertEquals(song(1), first(1))
        assertEquals(song(2), first(3))
        val updated = taste.feedback(song(3), true)
        assertTrue(updated.recent.isEmpty())
        assertTrue(updated.weights.getValue("artist/artist3") > 0)
        assertTrue(taste.learn(song(4), true, 2).weights.getValue("slot/2/artist4") > 0)
    }

    @Test fun coldStartAndSkipRecovery() {
        val taste = FlowTaste(artists = setOf("A"), mood = "Jazz")
        assertEquals(6, taste.queries(5, 0).size)
        assertEquals(listOf("A", "Jazz"), taste.queries(5, 100))
        val skip = taste.learn(song(1), false)
        val small = listOf(song(1), song(2))
        assertEquals(listOf(song(2)), skip.rank(small, emptySet(), emptySet(), 1))
        assertEquals(2, skip.learn(song(1), true).rank(small, emptySet(), emptySet(), 1).size)
    }

    @Test fun radioExcludesDailyVersionsAndRecentTracks() {
        val taste = FlowTaste(recent = listOf("id2"))
        val alias = song(1).copy(id = "other", artist = "ARTIST1, guest", title = " Song1 ")
        val radio = taste.radio(listOf(song(1), alias, song(2), song(3)), listOf(song(1)),
            emptySet(), emptySet(), 7)
        assertEquals(listOf(song(3)), radio)
        assertTrue(taste.radio(radio, radio, emptySet(), emptySet(), 7).isEmpty())
    }

    @Test fun reasonsReflectActualSignals() {
        val t = song(1)
        val taste = FlowTaste()
        assertEquals("", taste.reason(t, emptySet(), emptySet()))
        assertEquals("Từ lịch sử nghe", taste.learn(t, true).reason(t, emptySet(), emptySet()))
        assertEquals("Bạn đã thích", taste.reason(t, setOf(t.id), emptySet()))
        assertEquals("Nghệ sĩ bạn chọn", FlowTaste(artists = setOf("ARTIST1")).reason(t, emptySet(), emptySet()))
    }

    @Test fun artistHistorySurvivesShortWindow() {
        val learned = (0..3).fold(FlowTaste()) { t,_ -> t.learn(song(1),true,1) }
        val taste = (2..50).fold(learned) { t,n -> t.learn(song(n),true,3) }
        assertFalse("id1" in taste.recent)
        assertTrue("artist1" in taste.seeds(1))
        assertTrue("artist1" in taste.queries(1,100))
        assertTrue(taste.affinities.getValue("artist1") < learned.affinities.getValue("artist1"))
    }

    @Test fun radioRespectsExplicitFeedbackAndBoundary() {
        val taste = FlowTaste(artists=setOf("artist1")).feedback(song(0),false)
        val recent = listOf(song(1).copy(id="last",title="other"))
        val radio = taste.continueRadio(pool,recent,emptySet(),1)
        assertEquals(30,radio.size)
        assertNotEquals("artist1",radio.first().artist)
        assertFalse(song(0) in radio)
        assertTrue(taste.feedback(song(0),true).blocked.isEmpty())
    }

    @Test fun preferencesRemainBounded() {
        val taste = (0..210).fold(FlowTaste()) { t,n -> t.feedback(song(n),false) }
        assertEquals(160,taste.affinities.size)
        assertEquals(200,taste.blocked.size)
    }

    @Test fun contextChangesWithTimeAndFiltersPlaylistResults() {
        val taste = FlowTaste(genres=setOf("Jazz"),mood="Chill")
        assertNotEquals(taste.contextQueries(0),taste.contextQueries(2))
        assertEquals("Jazz Chill",taste.contextQueries(1).first())
        assertFalse(song(0).copy(title="Playlist Nhạc Buồn").musicCandidate())
    }

    private fun song(i: Int) = TrackItem("id$i", "song$i", "artist$i")
    private val pool = (0..99).map(::song)

    @Test fun boundedDailyMix() {
        val taste = FlowTaste()
        fun daily(day: Int) = taste.rank(pool + pool, emptySet(), emptySet(), day)
        assertEquals(30, daily(10).distinct().size)
        assertEquals(daily(10), daily(10))
        assertNotEquals(daily(10), daily(11))
    }

    @Test fun feedbackAndPersistence() {
        val t = song(1)
        val heard = FlowTaste().learn(t, true)
        val skipped = heard.learn(t, false)
        assertTrue(heard.weights.getValue("artist/artist1") > 0)
        assertTrue(skipped.weights.getValue("track/id1") < 0)
        assertEquals(skipped, Json.decodeFromString<FlowTaste>(Json.encodeToString(skipped)))
        assertFalse(t in skipped.rank(pool, emptySet(), emptySet(), 11))
    }

    @Test fun diversityAndDuplicates() {
        val first = song(0)
        val mix = FlowTaste(artists = setOf("Artist0")).rank(listOf(first, first.copy(id = "dup"),
            song(1).copy(artist = first.artist), song(2), TrackItem()), emptySet(), emptySet(), 1)
        assertEquals(3, mix.size)
        assertEquals(first.artist, mix.first().artist)
        assertEquals(song(2), mix[1])
    }

    @Test fun limitHistory() {
        val taste = (0..350).fold(FlowTaste()) { t, i -> t.learn(song(i), true) }
        assertEquals(600, taste.weights.size)
        assertEquals(40, taste.recent.size)
        assertEquals("id350", taste.recent.first())
    }
}

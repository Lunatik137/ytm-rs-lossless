package com.ytmrs.lossless.data

import okhttp3.OkHttpClient
import org.junit.Assert.*
import org.junit.Test

class MainSyncTest {
    @Test fun guestTermsIgnoreEmptyAndDuplicateSuggestions() {
        val engine = YtmEngine(OkHttpClient())
        assertEquals(listOf("Nhạc", "Jazz"), engine.publicTerms("""["q",[" Nhạc ","NHẠC","",null,4,"Jazz"]]""").map { it.text })
        assertTrue(engine.publicTerms("[]").isEmpty())
    }

    @Test fun humanTextBeatsAutomaticCaptions() {
        val engine = LyricsEngine(OkHttpClient())
        val auto = LyricsResponse(source = "YouTube Captions", lines = listOf(LyricLine(startMs = 1000, text = "test")))
        val plain = LyricsResponse(plain = "test")
        assertTrue(engine.scoreResponse(plain) > engine.scoreResponse(auto))
        assertTrue(engine.scoreResponse(auto.copy(source = "YouTube Captions Manual")) > engine.scoreResponse(plain))
    }

    private val target = TrackItem(title = "Gió Qua Đồi Xa", artist = "Ban Mẫu", durationSec = 201)
    private val short = target.copy(title = "GQĐX", artist = "Ban Mau - Topic")
    private val matching = LosslessMatching

    @Test fun abbreviatedTitleIsOnlyAcceptedForYoutube() {
        assertTrue(matching.youtubeFallback(target, short) > 0)
        assertEquals(0.0, matching.scoreMatch(target, short.title, short.artist, 201), 0.0)
    }

    @Test fun artistDurationAndCodesGuardAgainstWrongRecording() {
        assertEquals(0, matching.youtubeFallback(target, short.copy(artist = "Ban Khác")))
        assertEquals(0, matching.youtubeFallback(target, short.copy(durationSec = 214)))
        assertEquals(0, matching.youtubeFallback(target.copy(isrc = "USAAA2300001"), short.copy(isrc = "USAAA2300002")))
    }

    @Test fun rejectConflictingVersions() {
        for (tag in listOf("Live", "Remix", "Karaoke", "Sped Up", "Cover")) {
            assertEquals(0, matching.youtubeFallback(target, target.copy(title = "${target.title} ($tag)")))
        }
    }

    @Test fun searchIncludesOriginalAndCoreWithoutUnboundedRetries() {
        val full = target.copy(title = "${target.title} (Mùa đông)")
        val queries = matching.youtubeQueries(full)
        assertTrue(queries.size <= 3)
        assertTrue(queries.contains("${target.title} ${target.artist}"))
        assertTrue(queries.first().startsWith(full.title))
        assertTrue(matching.youtubeFallback(full, target) > 0)
    }

    @Test fun lyricsRequireAnArtistCredit() {
        val engine = LyricsEngine(OkHttpClient())
        assertTrue(engine.artistMatches("Ban Mẫu", "Band B, Ban Mau"))
        assertFalse(engine.artistMatches("Ban Mẫu", "Ban Mẫu Hai"))
        assertFalse(engine.artistMatches("Ban Mẫu", ""))
    }

    @Test fun truncatedWordSyncRanksBelowPlainText() {
        val engine = LyricsEngine(OkHttpClient())
        val partial = LyricsResponse(lines = (1..8).map { LyricLine(startMs = it * 5000L, text = "test") },
            source = "Unison", isWordSynced = true)
        val plain = LyricsResponse(plain = "test")
        assertTrue(engine.scoreResponse(partial, 200000) < engine.scoreResponse(plain, 200000))
        assertFalse(engine.isSeverelyTruncated(partial, 50000))
    }
}

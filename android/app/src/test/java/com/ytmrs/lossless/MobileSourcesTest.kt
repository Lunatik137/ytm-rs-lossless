package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import org.json.JSONObject
import com.ytmrs.lossless.player.*
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

class MobileSourcesTest {
    @Test fun appleOverlapUsesEnergyAndKeyWithinSafeWindow() {
        val a = BeatAnalysis(bpm = 120f, key = LocalKey(0, false, 0.9), endRmsDb = -16f)
        val b = a.copy(startRmsDb = -15f)
        val base = AutoMixPlan(MixPlanKind.BEAT_MATCH, 8000, 40, 1f, 120f, true)
        assertEquals(4000, AutoMixPlanner.appleOverlap(base, a, b).blendMs)
        assertEquals(2000, AutoMixPlanner.appleOverlap(base, a, b.copy(startRmsDb = -12f)).blendMs)
        assertEquals(2000, AutoMixPlanner.appleOverlap(base, a, b.copy(key = LocalKey(1, false, 0.9))).blendMs)
        assertEquals(base.copy(blendMs = 900), AutoMixPlanner.appleOverlap(base.copy(blendMs = 900), a, b))
        assertEquals(base, AutoMixPlanner.appleOverlap(base, null, b))
    }

    @Test fun podcastSampleFindsShiftAndRejectsAmbiguousSpeech() {
        val sentence = "one two three four five six seven eight nine ten eleven twelve"
        val sample = listOf(PodcastPreviewCue(0.0, 8.0, sentence))
        val full = listOf(PodcastPreviewCue(35.0, 43.0, sentence))
        assertEquals(-15.0, TranscriptAlignment.matchSample(full, sample, 50.0)!!, 0.01)
        assertNull(TranscriptAlignment.matchSample(full, listOf(PodcastPreviewCue(0.0, 3.0, "a a a a a a")), 50.0))
    }

    @Test fun podcastAlignmentRoundTripsAfterAnAd() {
        val alignment = TranscriptAlignment()
        alignment.record(0.0, 0.0)
        alignment.record(100.0, -20.0)
        assertEquals(60.0, alignment.correctedTime(60.0), 0.01)
        assertEquals(110.0, alignment.correctedTime(130.0), 0.01)
        assertEquals(130.0, alignment.seekTime(110.0, 140.0), 0.01)
        assertFalse(AppSettings().audioTranscription)
    }

    @Test fun spotifySearchIncludesShowsAndEpisodesInServerOrder() {
        val prefs = android.content.SharedPreferences::class.java
        val fake = java.lang.reflect.Proxy.newProxyInstance(prefs.classLoader, arrayOf(prefs)) { _, _, _ -> null }
        val engine = SpotifyEngine(okhttp3.OkHttpClient(), fake as android.content.SharedPreferences)
        val show = """{"itemV2":{"_uri":"spotify:show:abc123","data":{"name":"Example show"}}}"""
        val episode = """{"entity":{"uri":"spotify:episode:def456","data":{"name":"Intro"}}}"""
        val raw = """{"topResultsV2":{"itemsV2":[$show,$episode]},"podcasts":{"items":[$show]},"episodesV2":{"items":[$episode]}}"""
        val page = engine.parseSearchPage("test", kotlinx.serialization.json.Json.parseToJsonElement(raw) as kotlinx.serialization.json.JsonObject)
        assertEquals(listOf("show", "episode"), page.top.map { it.kind })
        assertEquals("abc123", page.shows.single().id)
        assertEquals("def456", page.episodes.single().id)
    }

    @Test fun songSearchReadsTitleLinksAndMergesTheTopHitOnce() {
        val http = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            val body = okio.Buffer()
            chain.request().body!!.writeTo(body)
            val filtered = JSONObject(body.readUtf8()).has("params")
            val data = if (filtered) {
                val rows = listOf("first", "second", "third").joinToString(",") { id ->
                    """{"musicResponsiveListItemRenderer":{"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song $id","navigationEndpoint":{"watchEndpoint":{"videoId":"$id"}}}]}}}]}}"""
                }
                """{"musicShelfRenderer":{"contents":[$rows]}}"""
            } else {
                """{"musicCardShelfRenderer":{"onTap":{"watchEndpoint":{"videoId":"first"}},"title":{"runs":[{"text":"Top hit"}]}}}"""
            }
            okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                .code(200).message("OK").body(data.toResponseBody()).build()
        }.build()
        val results = kotlinx.coroutines.runBlocking { YtmEngine(http).searchResults("tìm em") }
        assertEquals(listOf("first", "second", "third"), results.tracks.map { it.id })
        assertEquals("Song first", results.tracks.first().title)
    }

    @org.junit.Test fun phoneLoginHandlesLocalAndInternationalFormats() {
        for (input in listOf("090 000 0000", "900000000", "+84900000000", "84900000000", "+84 (0)900000000")) {
            org.junit.Assert.assertEquals("+84900000000", com.ytmrs.lossless.data.nctPhoneLogin(input))
        }
        for (input in listOf("user@example.org", "+1 123456789", "090", "abcdefghij")) {
            org.junit.Assert.assertNull(com.ytmrs.lossless.data.nctPhoneLogin(input))
        }
    }

    @Test fun spotifyUsesMasterThenHdThenOriginal() {
        val base = "https://i.scdn.co/image/ab67616d0000"
        val original = base + "1e02abc123"
        assertEquals(listOf(base + "82c1abc123", base + "b273abc123", original),
            SpotifyArtwork.variants(original, 1500))
        assertEquals(listOf("https://example.org/cover"), SpotifyArtwork.variants("https://example.org/cover", 1500))
    }

    @Test fun artworkKeepsAudioAndExistingMetadata() {
        val file = File.createTempFile("spotify", ".tmp")
        try {
            val samples = byteArrayOf(1, 2, 3, 4)
            val picture = byteArrayOf(7, 8, 9)
            file.writeBytes("fLaC".toByteArray() + byteArrayOf(-128, 0, 0, 34) + ByteArray(34) + samples)
            SpotifyArtwork.insertPicture(file, "flac", picture, 1, 1)
            val flac = file.readBytes()
            assertEquals(0, flac[4].toInt())
            assertEquals(134, flac[42].toInt() and 255)
            assertEquals(45, flac[45].toInt())
            assertArrayEquals(picture + samples, flac.copyOfRange(88, flac.size))
            file.writeBytes("ID3".toByteArray() + byteArrayOf(4,0,0,0,0,0,2,0,0) + samples)
            SpotifyArtwork.insertPicture(file, "mp3", picture, 1, 1)
            val mp3 = file.readBytes()
            assertEquals(29, mp3[9].toInt())
            assertArrayEquals(picture + byteArrayOf(0,0) + samples, mp3.copyOfRange(34, mp3.size))
        } finally { file.delete() }
    }

    @Test fun nctUsesIsolatedHooks() {
        val source = """
            myspoti.provide("audio-source", function(t) {
                if (typeof Packages !== "undefined") throw Error("unsafe");
                myspoti.storage.set("last", t.title);
                return {url:myspoti.http.get("https://graph.nct.vn", {headers:{}}).body};
            });
        """
        val state = JSONObject()
        val result = invokeNctScript(source, JSONObject().put("title", "fixture"), state) {
            JSONObject().put("body", "mock").toString()
        }
        assertEquals("mock", result.getString("url"))
        assertEquals("fixture", state.getString("last"))
    }

    @Test fun nctScriptHandlesRegExpAndProguardKeepsRhinoReflectionClasses() {
        val source = """
            myspoti.provide("message", function(msg) {
                var trimmed = String(msg.account || "").replace(/^\s+|\s+$/g, "");
                var matched = /^\+84\d{9}$/.test(trimmed);
                return { trimmed: trimmed, matched: matched };
            });
        """
        val out = invokeNctScript(
            source,
            JSONObject().put("kind", "nct_page_login").put("account", "  +84901234567  "),
            JSONObject()
        ) { "" }
        assertEquals("+84901234567", out.getString("trimmed"))
        assertTrue(out.getBoolean("matched"))

        val proguard = File("proguard-rules.pro").readText()
        assertTrue(proguard.contains("-keep class org.mozilla.javascript.* { *; }"))
        assertTrue(proguard.contains("-keep class org.mozilla.javascript.jdk18.** { *; }"))
        assertTrue(proguard.contains("-keep class org.mozilla.javascript.regexp.** { *; }"))
    }

    @Test fun nctScriptCacheReusesCompiledScriptAndIsolatesState() {
        val source = """
            myspoti.provide("audio-source", function(t) {
                var count = Number(myspoti.storage.get("count") || 0) + 1;
                myspoti.storage.set("count", count);
                return { title: t.title, count: count };
            });
        """
        val state = JSONObject()
        val first = invokeNctScript(source, JSONObject().put("title", "one"), state) { "" }
        assertEquals("one", first.getString("title"))
        assertEquals(1, first.getInt("count"))
        val second = invokeNctScript(source, JSONObject().put("title", "two"), state) { "" }
        assertEquals("two", second.getString("title"))
        assertEquals(2, second.getInt("count"))
        assertEquals(2, state.getInt("count"))
    }

    @Test fun nctProviderResolvesMockCatalogWithoutNetwork() {
        val file = File("../../target/nct-source.js")
        assumeTrue(file.isFile)
        val bytes = file.readBytes()
        assertTrue(validNctProvider(bytes))
        val script = String(bytes, Charsets.UTF_8)
        val state = JSONObject()
        val song = """{"name":"Demo","artistName":"Example","key":"fixture","duration":120}"""
        val respond: (JSONObject) -> String = { request ->
            val body = when {
                request.getString("url").contains("/search/song") -> """{"songs":[$song]}"""
                request.getString("url").contains("/song/detail/") ->
                    """{"name":"Demo","artistName":"Example","duration":120,"streamURL":[{"type":"lossless","stream":"https://media.nct.vn/mock.flac"}]}"""
                else -> """{"jwtToken":"fixture","userId":"fixture"}"""
            }
            JSONObject().put("status", 200).put("ok", true).put("body", """{"code":0,"data":$body}""").toString()
        }
        val login = invokeNctScript(script, JSONObject().put("kind", "nct_page_login")
            .put("account","demo").put("pwd","example"), state, respond)
        assertTrue(login.optBoolean("ok"))
        assertTrue(state.has("nctflow_session_v1"))
        val result = invokeNctScript(script, JSONObject().put("title","Demo").put("artist","Example")
            .put("durationMs",120000), state, respond)
        assertEquals("https://media.nct.vn/mock.flac", result.optString("url"))
    }

    @Test fun spotifyColorLyricsParsesSyncedAndUnsyncedAndSkipsMusicNotes() {
        val prefs = android.content.SharedPreferences::class.java
        val fake = java.lang.reflect.Proxy.newProxyInstance(prefs.classLoader, arrayOf(prefs)) { _, _, _ -> null }
        val engine = SpotifyEngine(okhttp3.OkHttpClient(), fake as android.content.SharedPreferences)
        val raw = """
            {"lyrics":{"syncType":"LINE_SYNCED","lines":[
                {"startTimeMs":"4000","words":"First line","endTimeMs":"7000"},
                {"startTimeMs":"7500","words":"♪","endTimeMs":"9000"},
                {"startTimeMs":"13000","words":"Second line","endTimeMs":"16000"}
            ]}}
        """.trimIndent()
        val parsed = engine.parseColorLyrics(
            kotlinx.serialization.json.Json.parseToJsonElement(raw) as kotlinx.serialization.json.JsonObject,
            20_000L
        )
        assertNotNull(parsed)
        assertEquals(LyricSourceId.SPOTIFY, parsed!!.sourceId)
        assertEquals("Spotify", parsed.source)
        assertEquals(2, parsed.lines.count { it.instrumental })
        assertEquals(listOf("First line", "Second line"), parsed.lines.filter { !it.instrumental }.map { it.text })
        assertTrue(AppSettings().lyricsSourceOrder.contains(LyricSourceId.SPOTIFY))

        val plainRaw = """{"lyrics":{"syncType":"UNSYNCED","lines":[{"startTimeMs":"0","words":"Only plain"}]}}"""
        val plain = engine.parseColorLyrics(
            kotlinx.serialization.json.Json.parseToJsonElement(plainRaw) as kotlinx.serialization.json.JsonObject,
            0L
        )
        assertNotNull(plain)
        assertTrue(plain!!.lines.isEmpty())
        assertEquals("Only plain", plain.plain)
    }

    @Test fun neteaseCreditAndNoticeFilterRemovesMetadataOnlyLines() {
        val lyrics = LyricsEngine(okhttp3.OkHttpClient())
        assertTrue(lyrics.isNeteaseCreditOrNotice("作词 : Phương Mỹ Chi"))
        assertTrue(lyrics.isNeteaseCreditOrNotice("作曲：Hoài Sa"))
        assertTrue(lyrics.isNeteaseCreditOrNotice("纯音乐，请欣赏"))
        assertTrue(lyrics.isNeteaseCreditOrNotice("Producer: Example"))
        assertFalse(lyrics.isNeteaseCreditOrNotice("Tìm em giữa đêm thâu"))
        assertFalse(lyrics.isNeteaseCreditOrNotice("Hello from the other side"))
    }

    @Test fun nctLrcDecodesPlainAndRc4Hex() {
        val plain = "[00:01.00]Xin chào Việt Nam\n[00:04.00]Đêm nay có anh"
        assertEquals(plain, LyricsParser.decodeNctLrc(plain.toByteArray(Charsets.UTF_8)))

        val key = "Lyr1cjust4nct".toByteArray(Charsets.UTF_8)
        val s = IntArray(256) { it }
        var j = 0
        for (i in 0 until 256) {
            j = (j + s[i] + (key[i % key.size].toInt() and 0xFF)) and 0xFF
            val tmp = s[i]; s[i] = s[j]; s[j] = tmp
        }
        val input = plain.toByteArray(Charsets.UTF_8)
        val enc = ByteArray(input.size)
        var i = 0; j = 0
        for (k in input.indices) {
            i = (i + 1) and 0xFF
            j = (j + s[i]) and 0xFF
            val tmp = s[i]; s[i] = s[j]; s[j] = tmp
            val t = (s[i] + s[j]) and 0xFF
            enc[k] = ((input[k].toInt() and 0xFF) xor s[t]).toByte()
        }
        val hex = enc.joinToString("") { "%02x".format(it) }
        assertEquals(plain, LyricsParser.decodeNctLrc(hex.toByteArray(Charsets.UTF_8)))
    }

    @Test fun captionReflowSegmentsSentencesAndCleansTypography() {
        val ytm = YtmEngine(okhttp3.OkHttpClient())
        val tokens = listOf(
            YtmEngine.CaptionToken("anh", 1000, 1300),
            YtmEngine.CaptionToken("đã", 1300, 1600),
            YtmEngine.CaptionToken("tìm", 1600, 1900),
            YtmEngine.CaptionToken("em.", 1900, 2300),
            YtmEngine.CaptionToken("nhưng", 3200, 3500),
            YtmEngine.CaptionToken("chẳng", 3500, 3800),
            YtmEngine.CaptionToken("thấy,", 3800, 4200)
        )
        val lines = ytm.reflowCaptionTokens(tokens, 60_000L).filter { !it.instrumental }
        assertEquals(2, lines.size)
        assertEquals("Anh đã tìm em", lines[0].text)
        assertEquals("Nhưng chẳng thấy", lines[1].text)
        assertEquals(20, ytm.VIETNAMESE_SUBGENRES.size)
    }

    @Test fun lyricsSpeedEditParsesAndScalesLines() {
        val parsed = LyricsSpeedEdit.parseOriginalTitle("Tìm Em (Slowed + Reverb)")
        assertNotNull(parsed)
        assertEquals("Tìm Em", parsed!!.first)
        assertEquals(LyricsSpeedEdit.SLOWED, parsed.second)
        val ratio = parsed.second.ratio(250.0, 200.0)
        assertNotNull(ratio)
        val scaled = LyricsSpeedEdit.scaleLines(
            listOf(LyricLine(startMs = 1000L, endMs = 3000L, text = "Test", words = listOf(LyricWord(1000L, 500L, "Test")))),
            ratio!!
        )
        assertEquals(1250L, scaled[0].startMs)
        assertEquals(3750L, scaled[0].endMs)
        assertEquals(625L, scaled[0].words[0].durMs)
    }

    @Test fun synthesizePlainLinesSkipsSourceFooter() {
        val lines = LyricsParser.synthesizePlainLines("Dòng một\nDòng hai\n\nDòng ba\nNguồn: YouTube Music", 180_000L)
            .filter { !it.instrumental }
        assertEquals(listOf("Dòng một", "Dòng hai", "Dòng ba"), lines.map { it.text })
        assertTrue(lines[0].startMs < lines[1].startMs && lines[1].startMs < lines[2].startMs)
    }

    @Test fun spotifyCleanPlaylistDescriptionStripsCoverCredit() {
        val prefs = android.content.SharedPreferences::class.java
        val fake = java.lang.reflect.Proxy.newProxyInstance(prefs.classLoader, arrayOf(prefs)) { _, _, _ -> null }
        val engine = SpotifyEngine(okhttp3.OkHttpClient(), fake as android.content.SharedPreferences)
        assertEquals("Những bản hit Việt mới nhất", engine.cleanPlaylistDescription("<b>Những bản hit Việt mới nhất.</b> Ảnh bìa: Dangrangto"))
        assertEquals("Chill vibes", engine.cleanPlaylistDescription("Chill vibes | Cover: SZA"))
    }
}

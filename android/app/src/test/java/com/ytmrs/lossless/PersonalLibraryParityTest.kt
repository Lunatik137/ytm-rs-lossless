package com.ytmrs.lossless

import com.ytmrs.lossless.data.*
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.*
import org.junit.Test

class PersonalLibraryParityTest {

    @Test
    fun spotubePlaylistMatchesIosWireSchemaAndSanitizes() {
        val iosJson = """
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "title": "  My Playlist  ",
              "description": "Demo",
              "tracks": [{
                "id": "sp:1234567890123456789012",
                "title": "Song A",
                "artist": "Artist A",
                "duration_sec": 210,
                "explicit": false,
                "spotify": true,
                "local_path": "/data/private.flac",
                "thumb": "http://i.scdn.co/image/ab67616d0000b273abc"
              }],
              "podcastEpisodes": [{
                "id": "ABCDEFGHIJKLMNOPQRSTUV",
                "title": "Ep 1",
                "description": "Desc",
                "durationMs": 600000,
                "releaseDate": "2026-01-01",
                "explicit": false,
                "videoPreview": true,
                "previewURL": "https://p.scdn.co/preview.mp4"
              }]
            }
        """.trimIndent()
        val imported = PersonalLibrary.importPlaylistBytes(iosJson.toByteArray(), PlatformMode.SPOTIFY)
        assertEquals("My Playlist", imported.title)
        assertNotEquals("11111111-2222-3333-4444-555555555555", imported.id)
        assertEquals(1, imported.tracks.size)
        assertNull(imported.tracks[0].localPath)
        assertEquals("https://i.scdn.co/image/ab67616d0000b273abc", imported.tracks[0].thumb)
        assertEquals(1, imported.episodes.size)
        assertEquals("false", imported.episodes[0].jsonObject["videoPreview"]?.jsonPrimitive?.content)
        assertNull(imported.episodes[0].jsonObject["previewURL"])

        val exported = Json.parseToJsonElement(imported.exportBytes().toString(Charsets.UTF_8)).jsonObject
        for (k in listOf("id", "title", "description", "tracks")) {
            assertTrue("missing required root key $k", exported.containsKey(k))
        }
        val t0 = exported["tracks"]!!.jsonArray[0].jsonObject
        assertTrue(t0.containsKey("explicit"))
        assertTrue(t0.containsKey("spotify"))
        assertTrue(t0.containsKey("duration_sec"))
        assertFalse(t0.containsKey("local_path"))
    }

    @Test
    fun playlistSuggestionsRotatesAndExcludesExisting() {
        val tracks = (1..7).map { i ->
            TrackItem(id = "sp:${i.toString().padStart(22, '0')}", title = "Song $i", artist = "Artist", spotify = true)
        }
        val existing = listOf(tracks[0])
        val p1 = PlaylistSuggestions.page(tracks, existing, PlatformMode.SPOTIFY, 0)
        val p2 = PlaylistSuggestions.page(tracks, existing, PlatformMode.SPOTIFY, 5)
        assertEquals(5, p1.size)
        assertFalse(p1.any { it.id == tracks[0].id })
        assertNotEquals(p1.first().id, p2.first().id)
    }
}

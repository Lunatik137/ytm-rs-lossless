package com.ytmrs.lossless.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

enum class PlatformMode {
    YOUTUBE,
    SPOTIFY
}

enum class MainTab {
    HOME,
    SEARCH,
    LIBRARY,
    SETTINGS
}

@Serializable
data class TrackItem(
    val id: String = "",
    val title: String = "",
    val artist: String = "",
    val album: String? = null,
    val thumb: String? = null,
    @SerialName("duration_sec") val durationSec: Int? = null,
    val duration: Int? = null,
    val explicit: Boolean = false,
    val spotify: Boolean = false
) {
    val effectiveDurationSec: Int
        get() = durationSec ?: duration ?: 0

    val isSpotify: Boolean
        get() = spotify || id.startsWith("sp:")
}

@Serializable
data class CardItem(
    val title: String = "",
    val subtitle: String = "",
    val thumb: String? = null,
    val kind: String = "",
    val id: String = "",
    val round: Boolean = false,
    val track: TrackItem? = null
)

@Serializable
data class ShelfItem(
    val title: String = "",
    val cards: List<CardItem> = emptyList(),
    val tracks: List<TrackItem> = emptyList()
)

@Serializable
data class SuggestTerm(
    val text: String = "",
    val forget: String? = null
)

@Serializable
data class SuggestResponse(
    val suggestions: List<SuggestTerm> = emptyList(),
    val hits: List<CardItem> = emptyList()
)

@Serializable
data class SearchResponse(
    val query: String = "",
    val tracks: List<TrackItem> = emptyList(),
    val albums: List<CardItem> = emptyList(),
    val artists: List<CardItem> = emptyList(),
    val playlists: List<CardItem> = emptyList()
)

@Serializable
data class YtmHomeResponse(
    @SerialName("quick_picks") val quickPicks: List<TrackItem> = emptyList(),
    val shelves: List<ShelfItem> = emptyList()
)

@Serializable
data class SpotifyHomeResponse(
    val greeting: String = "",
    @SerialName("recommended_tracks") val recommendedTracks: List<TrackItem> = emptyList(),
    @SerialName("recently_played") val recentlyPlayed: List<TrackItem> = emptyList(),
    val shelves: List<ShelfItem> = emptyList()
)

@Serializable
data class SpotifyLibraryResponse(
    @SerialName("liked_total") val likedTotal: Int = 0,
    @SerialName("liked_tracks") val likedTracks: List<TrackItem> = emptyList(),
    val playlists: List<CardItem> = emptyList()
)

@Serializable
data class YtmLibraryResponse(
    val liked: List<TrackItem> = emptyList(),
    val playlists: List<CardItem> = emptyList()
)

@Serializable
data class LyricLine(
    @SerialName("start_ms") val startMs: Long = 0,
    val text: String = "",
    val translation: String? = null
)

@Serializable
data class LyricsResponse(
    val lines: List<LyricLine> = emptyList(),
    val plain: String? = null,
    val source: String? = null
)

@Serializable
data class StreamPrepareResponse(
    val url: String = "",
    val codec: String = "",
    val lossless: Boolean = false,
    @SerialName("bit_depth") val bitDepth: Int? = null,
    @SerialName("sample_rate") val sampleRate: Int? = null,
    @SerialName("bitrate_kbps") val bitrateKbps: Int? = null,
    @SerialName("source_label") val sourceLabel: String = "",
    @SerialName("duration_ms") val durationMs: Long = 0
) {
    fun qualityBadge(): String = buildString {
        if (lossless) {
            append(codec.ifBlank { "FLAC" })
            if (bitDepth != null && sampleRate != null) {
                append(" ${bitDepth}b/${"%.1f".format(sampleRate / 1000.0)}k")
            }
        } else {
            append(codec.ifBlank { "HQ" })
            if (bitrateKbps != null && bitrateKbps > 0) {
                append(" ${bitrateKbps}k")
            }
        }
    }
}

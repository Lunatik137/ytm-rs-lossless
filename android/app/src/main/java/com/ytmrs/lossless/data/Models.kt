package com.ytmrs.lossless.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

enum class PlatformMode {
    YOUTUBE,
    SPOTIFY
}

enum class MainTab {
    HOME,
    GENRES,
    SEARCH,
    LIBRARY,
    SETTINGS
}

enum class AudioQualityMode {
    AUTO_LOSSLESS,
    YTM_ONLY
}

@Serializable
enum class AudioSourceId(val key: String, val label: String) {
    AUTO("auto", "Tự động (Lossless ưu tiên)"),
    NCT("nct.flow.lossless", "NCT Flow · Lossless"),
    QOBUZ_HIRES("qobuz_hires", "Qobuz Hi-Res (24-bit FLAC)"),
    MONOCHROME("monochrome", "Monochrome (Tidal FLAC)"),
    NETEASE("netease", "NetEase (FLAC / 320k)"),
    QQ_MUSIC("qq_music", "QQ Music (FLAC / 320k)"),
    JIOSAAVN("jiosaavn", "JioSaavn (320k HQ)"),
    YOUTUBE("youtube", "Chỉ dùng YouTube Music"),
    OFFLINE("offline", "Offline (Đã tải)")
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
    val spotify: Boolean = false,
    val isrc: String? = null,
    @SerialName("local_path") val localPath: String? = null,
    val playlistEntryId: String? = null,
    val youtubeVideoOnly: Boolean = false
) {
    val effectiveDurationSec: Int
        get() = durationSec ?: duration ?: 0

    val isSpotify: Boolean
        get() = spotify || id.startsWith("sp:")

    val spotifyTrackId: String
        get() = id.removePrefix("sp:")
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
data class RecentSearchEntry(
    val query: String = "",
    val track: TrackItem? = null
)

@Serializable
data class SearchResponse(
    val query: String = "",
    val tracks: List<TrackItem> = emptyList(),
    val albums: List<CardItem> = emptyList(),
    val artists: List<CardItem> = emptyList(),
    val playlists: List<CardItem> = emptyList(),
    val top: List<CardItem> = emptyList(),
    val videos: List<TrackItem> = emptyList(),
    val community: List<CardItem> = emptyList(),
    val shows: List<CardItem> = emptyList(),
    val episodes: List<CardItem> = emptyList()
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
data class CollectionDetail(
    val id: String = "",
    val kind: String = "",
    val title: String = "",
    val subtitle: String = "",
    val thumb: String? = null,
    val tracks: List<TrackItem> = emptyList(),
    val platform: PlatformMode = PlatformMode.YOUTUBE
)

@Serializable
enum class LyricSourceId(val key: String, val label: String, val syncDesc: String) {
    UNISON("unison", "Unison", "Theo từ / Đồng bộ"),
    SPOTIFY("spotify", "Spotify", "Đồng bộ / Văn bản"),
    NCT("nct", "NCT", "Đồng bộ dòng (RC4)"),
    NETEASE("netease", "NetEase Cloud Music", "Theo từ / Đồng bộ"),
    LRCLIB("lrclib", "LRCLIB", "Theo dòng / Văn bản"),
    YOUTUBE_CC("youtube_cc", "YouTube CC", "Phụ đề đồng bộ"),
    CLOUD("cloud", "Cloud Lyrics", "AI hiệu đính / KV"),
    YOUTUBE("youtube", "YouTube Music", "Văn bản gốc")
}

@Serializable
data class SpotifyBrowseCategory(
    val uri: String,
    val title: String,
    val colorHex: String,
    val artworkUrl: String = ""
) {
    val id: String get() = uri
}

@Serializable
data class SpotifyBrowseSection(
    val id: String,
    val title: String,
    val categories: List<SpotifyBrowseCategory>
)

@Serializable
data class SpotifyBrowsePage(
    val uri: String,
    val title: String,
    val subcategories: List<SpotifyBrowseCategory> = emptyList(),
    val shelves: List<ShelfItem> = emptyList()
)

@Serializable
data class LyricWord(
    @SerialName("start_ms") val startMs: Long = 0L,
    @SerialName("dur_ms") val durMs: Long = 0L,
    val text: String = "",
    @SerialName("is_bg") val isBg: Boolean = false
)

@Serializable
data class LyricLine(
    @SerialName("start_ms") val startMs: Long = 0,
    @SerialName("end_ms") val endMs: Long = 0,
    val text: String = "",
    val translation: String? = null,
    val words: List<LyricWord> = emptyList(),
    val instrumental: Boolean = false,
    val agent: String? = null
)

@Serializable
data class LyricsResponse(
    val lines: List<LyricLine> = emptyList(),
    val plain: String? = null,
    val source: String? = null,
    @SerialName("is_word_synced") val isWordSynced: Boolean = false,
    @SerialName("source_id") val sourceId: LyricSourceId? = null,
    @SerialName("plain_translation") val plainTranslation: String? = null
)

data class LyricsBundle(
    val selected: LyricsResponse = LyricsResponse(),
    val available: List<LyricsResponse> = emptyList()
)

data class ResolvedAudio(
    val url: String = "",
    val codec: String = "",
    val lossless: Boolean = false,
    val bitDepth: Int? = null,
    val sampleRate: Int? = null,
    val bitrateKbps: Int? = null,
    val sourceLabel: String = "",
    val sourceId: AudioSourceId = AudioSourceId.YOUTUBE,
    val durationMs: Long = 0L,
    val isHls: Boolean = false,
    val isLocal: Boolean = false,
    val sizeBytes: Long? = null,
    val channels: Int? = 2,
    val streamHost: String? = null,
    val resolveMs: Long = 0L
) {
    fun qualityBadge(): String = buildString {
        if (isLocal && !lossless) {
            append(codec.ifBlank { "Offline" })
            return@buildString
        }
        if (lossless) {
            append(codec.ifBlank { "FLAC" })
            if (bitDepth != null && sampleRate != null && sampleRate > 0) {
                append(" ${bitDepth}b/${"%.1f".format(sampleRate / 1000.0)}k")
            }
        } else {
            append(codec.ifBlank { "HQ" })
            if (bitrateKbps != null && bitrateKbps > 0) {
                append(" ${bitrateKbps}k")
            }
        }
        if (isLocal) append(" · Offline")
    }
}

data class ResolveTraceEntry(
    val sourceId: AudioSourceId,
    val sourceName: String,
    val elapsedMs: Long,
    val matched: Boolean,
    val outcome: String
)

data class ResolveResult(
    val selected: ResolvedAudio,
    val candidates: List<ResolvedAudio> = emptyList(),
    val trace: List<ResolveTraceEntry> = emptyList(),
    val totalMs: Long = 0L
)

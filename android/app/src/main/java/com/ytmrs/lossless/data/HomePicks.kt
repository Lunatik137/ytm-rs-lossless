package com.ytmrs.lossless.data

// Apply to cached and fresh responses. Listen Again owns its songs, including
// video cards whose ID is available only on the card.
internal fun YtmHomeResponse.withDistinctPicks(): YtmHomeResponse {
    fun ShelfItem.replays() = title.trim().lowercase().let {
        it.startsWith("listen again") || it.startsWith("nghe lại") || it.startsWith("phát lại")
    }
    fun TrackItem.key() = title.trim().lowercase() to artist.trim().lowercase()
    val replay = shelves.filter { it.replays() }
    val tracks = replay.flatMap { it.tracks + it.cards.mapNotNull(CardItem::track) }
    val ids = (tracks.map { it.id } + replay.flatMap { it.cards }.map { it.id }).toSet()
    val names = tracks.filter { it.artist.isNotBlank() }.map { it.key() }.toSet()
    val candidates = shelves.filterNot { it.replays() }.flatMap { it.tracks }
    val picks = (quickPicks + candidates).asSequence()
        .filter { it.id.isNotBlank() && it.id !in ids && it.key() !in names }
        .distinctBy { it.id }.distinctBy { it.key() }.take(quickPicks.size).toList()
    val picked = picks.map { it.id }.toSet()
    return copy(quickPicks=picks, shelves=shelves.map { shelf ->
        if (shelf.replays()) shelf else shelf.copy(cards=shelf.cards.filterNot {
            it.track?.id in picked || (it.kind in setOf("song","video") && it.id in picked)
        })
    })
}

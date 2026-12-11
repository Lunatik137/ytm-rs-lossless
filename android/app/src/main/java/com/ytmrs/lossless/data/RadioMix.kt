package com.ytmrs.lossless.data

/** Desktop's Similar mix ordering. Deduplicate across provider pools, then rotate artists. */
internal fun interleaveRadioPools(seed: TrackItem, pools: List<List<TrackItem>>, limit: Int): List<TrackItem> {
    fun artist(track: TrackItem) = LosslessMatching.norm(track.artist.substringBefore(','))
    fun signature(track: TrackItem) = LosslessMatching.norm(track.title) to artist(track)
    val ids = hashSetOf(seed.id)
    val recordings = hashSetOf(signature(seed))
    val clean = pools.map { pool ->
        ArrayDeque(pool.filter { it.id.isNotBlank() && it.title.isNotBlank() && ids.add(it.id) && recordings.add(signature(it)) })
    }
    val buckets = linkedMapOf<String, ArrayDeque<TrackItem>>()
    var count = 0
    while (count < limit * 2 && clean.any { it.isNotEmpty() }) {
        for (pool in clean) {
            val track = pool.removeFirstOrNull() ?: continue
            buckets.getOrPut(artist(track).ifBlank { track.id }) { ArrayDeque() }.add(track)
            count++
        }
    }
    val pendingArtists = ArrayDeque(buckets.keys)
    return buildList {
        var previous = ""
        while (size < limit && pendingArtists.isNotEmpty()) {
            if (pendingArtists.size > 1 && pendingArtists.first() == previous) {
                pendingArtists.addLast(pendingArtists.removeFirst())
            }
            val name = pendingArtists.removeFirst()
            val tracks = buckets.getValue(name)
            add(tracks.removeFirst())
            if (tracks.isNotEmpty()) pendingArtists.addLast(name)
            previous = name
        }
    }
}

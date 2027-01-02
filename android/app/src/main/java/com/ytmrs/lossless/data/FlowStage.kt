package com.ytmrs.lossless.data

import kotlinx.serialization.Serializable

@Serializable
data class FlowStage(
    val enabled: Boolean = false,
    val adaptive: Boolean = true,
    val width: Int = 25,
    val room: Int = 12,
    val night: Int = 0,
    val tone: Int = 0,
    val crossfeed: Int = 0,
    val surround: Boolean = false,
    val smartLevel: Boolean = false,
    val bass: Int = 0,
    val presence: Int = 0,
    val space: Int = 0,
    val autoStyle: Boolean = false,
    val smartTone: Boolean = false,
    val curve: List<Int> = List(10) { 0 }
) {
    fun bounded() = copy(width = width.coerceIn(-100, 100), room = room.coerceIn(0, 100),
        bass = bass.coerceIn(0,100), presence = presence.coerceIn(0,100), space = space.coerceIn(0,2),
        tone = tone.coerceIn(-100, 100),
        crossfeed = crossfeed.coerceIn(0, 100), night = if (smartLevel) 0 else night.coerceIn(0, 100),
        curve = List(10) { curve.getOrNull(it)?.coerceIn(-9, 9) ?: 0 })
}

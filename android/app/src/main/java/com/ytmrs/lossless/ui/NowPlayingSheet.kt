package com.ytmrs.lossless.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel

private enum class NpTab { PLAYER, UP_NEXT, LYRICS }

@Composable
fun NowPlayingSheet(
    state: AppUiState,
    vm: PlayerViewModel,
    onDismiss: () -> Unit
) {
    val track = state.currentTrack ?: return
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent
    var tab by remember { mutableStateOf(NpTab.PLAYER) }
    var draggingFraction by remember { mutableStateOf<Float?>(null) }
    val liked = track.id in state.likedIds
    val downloaded = remember(state.downloadedTracks, track.id) {
        state.downloadedTracks.any { it.id == track.id }
    }
    val downloading = track.id in state.downloadingIds

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(
                Brush.verticalGradient(
                    colors = listOf(
                        accent.copy(alpha = 0.28f),
                        Color(0xFF0E0F14),
                        Color(0xFF08080B)
                    )
                )
            )
            .statusBarsPadding()
            .navigationBarsPadding()
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 20.dp, vertical = 10.dp)
        ) {
            // Top bar: collapse + quality badge + offline download
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                IconButton(onClick = onDismiss) {
                    Icon(Icons.Rounded.KeyboardArrowDown, contentDescription = "Close", tint = Color.White, modifier = Modifier.size(30.dp))
                }
                if (state.qualityBadge.isNotBlank()) {
                    Surface(
                        shape = RoundedCornerShape(50),
                        color = accent.copy(alpha = 0.2f)
                    ) {
                        Text(
                            text = buildString {
                                append(state.qualityBadge)
                                if (state.sourceLabel.isNotBlank()) append(" · ${state.sourceLabel}")
                            },
                            color = Color.White,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
                IconButton(
                    onClick = {
                        if (downloaded) vm.deleteDownload(track.id) else vm.downloadTrack(track)
                    }
                ) {
                    when {
                        downloading -> CircularProgressIndicator(
                            color = Color.White,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(20.dp)
                        )
                        downloaded -> Icon(
                            Icons.Rounded.DownloadDone,
                            contentDescription = "Downloaded",
                            tint = AppColors.SpotifyGreen
                        )
                        else -> Icon(
                            Icons.Rounded.Download,
                            contentDescription = "Download offline",
                            tint = Color.White
                        )
                    }
                }
            }

            when (tab) {
                NpTab.PLAYER -> {
                    Spacer(Modifier.height(14.dp))
                    AsyncImage(
                        model = track.thumb,
                        contentDescription = track.title,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier
                            .fillMaxWidth()
                            .aspectRatio(1f)
                            .clip(RoundedCornerShape(16.dp))
                            .background(Color(0xFF1A1B22))
                    )
                    Spacer(Modifier.height(20.dp))
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = track.title,
                                color = Color.White,
                                fontSize = 22.sp,
                                fontWeight = FontWeight.Bold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Spacer(Modifier.height(4.dp))
                            Text(
                                text = track.artist,
                                color = AppColors.TextSecondary,
                                fontSize = 15.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        IconButton(onClick = { vm.toggleLike(track) }) {
                            Icon(
                                imageVector = if (liked) Icons.Rounded.Favorite else Icons.Rounded.FavoriteBorder,
                                contentDescription = "Like",
                                tint = if (liked) accent else AppColors.TextSecondary
                            )
                        }
                    }

                    Spacer(Modifier.height(14.dp))
                    val sliderVal = draggingFraction ?: state.progressFraction
                    Slider(
                        value = sliderVal,
                        onValueChange = { draggingFraction = it },
                        onValueChangeFinished = {
                            draggingFraction?.let { vm.seekToFraction(it) }
                            draggingFraction = null
                        },
                        colors = SliderDefaults.colors(
                            thumbColor = Color.White,
                            activeTrackColor = accent,
                            inactiveTrackColor = Color.White.copy(alpha = 0.22f)
                        ),
                        modifier = Modifier.fillMaxWidth()
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        val shownPos = draggingFraction?.let { (it * state.durationMs).toLong() } ?: state.positionMs
                        Text(fmtMs(shownPos), color = AppColors.TextSecondary, fontSize = 12.sp)
                        Text(fmtMs(state.durationMs), color = AppColors.TextSecondary, fontSize = 12.sp)
                    }

                    Spacer(Modifier.height(10.dp))
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceEvenly,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        IconButton(onClick = { vm.toggleShuffle() }) {
                            Icon(
                                Icons.Rounded.Shuffle,
                                contentDescription = "Shuffle",
                                tint = if (state.shuffleEnabled) accent else AppColors.TextSecondary,
                                modifier = Modifier.size(24.dp)
                            )
                        }
                        IconButton(onClick = { vm.prevTrack() }, modifier = Modifier.size(48.dp)) {
                            Icon(Icons.Rounded.SkipPrevious, contentDescription = "Previous", tint = Color.White, modifier = Modifier.size(34.dp))
                        }
                        Box(
                            modifier = Modifier
                                .size(66.dp)
                                .clip(CircleShape)
                                .background(Color.White)
                                .clickable { vm.togglePlayPause() },
                            contentAlignment = Alignment.Center
                        ) {
                            if (state.isBuffering) {
                                CircularProgressIndicator(color = Color.Black, strokeWidth = 3.dp, modifier = Modifier.size(28.dp))
                            } else {
                                Icon(
                                    imageVector = if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                                    contentDescription = "Play/Pause",
                                    tint = Color.Black,
                                    modifier = Modifier.size(36.dp)
                                )
                            }
                        }
                        IconButton(onClick = { vm.nextTrack() }, modifier = Modifier.size(48.dp)) {
                            Icon(Icons.Rounded.SkipNext, contentDescription = "Next", tint = Color.White, modifier = Modifier.size(34.dp))
                        }
                        IconButton(onClick = { vm.toggleRepeatOne() }) {
                            Icon(
                                Icons.Rounded.RepeatOne,
                                contentDescription = "Repeat One",
                                tint = if (state.repeatOne) accent else AppColors.TextSecondary,
                                modifier = Modifier.size(24.dp)
                            )
                        }
                    }
                    Spacer(Modifier.weight(1f))
                }

                NpTab.UP_NEXT -> {
                    Spacer(Modifier.height(8.dp))
                    Text("Up Next (${state.queue.size})", color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.Bold)
                    Spacer(Modifier.height(10.dp))
                    LazyColumn(modifier = Modifier.weight(1f)) {
                        itemsIndexed(state.queue) { idx, item ->
                            val current = idx == state.queueIndex
                            TrackRow(
                                track = item,
                                highlight = current,
                                accent = accent,
                                onClick = { vm.playQueue(state.queue, idx) }
                            )
                        }
                    }
                }

                NpTab.LYRICS -> {
                    Spacer(Modifier.height(8.dp))
                    Text(
                        text = state.lyrics.source?.let { "Lyrics · $it" } ?: "Lyrics",
                        color = Color.White,
                        fontSize = 17.sp,
                        fontWeight = FontWeight.Bold
                    )
                    Spacer(Modifier.height(12.dp))
                    if (state.lyrics.lines.isNotEmpty()) {
                        val activeIdx = state.lyrics.lines.indexOfLast { it.startMs <= state.positionMs }
                        LazyColumn(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            itemsIndexed(state.lyrics.lines) { idx, line ->
                                val isActive = idx == activeIdx
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clickable {
                                            if (state.durationMs > 0L) {
                                                vm.seekToFraction(line.startMs.toFloat() / state.durationMs.toFloat())
                                            }
                                        }
                                ) {
                                    Text(
                                        text = line.text,
                                        color = if (isActive) Color.White else AppColors.TextSecondary.copy(alpha = 0.65f),
                                        fontSize = if (isActive) 21.sp else 17.sp,
                                        fontWeight = if (isActive) FontWeight.Bold else FontWeight.Medium
                                    )
                                    if (!line.translation.isNullOrBlank()) {
                                        Text(
                                            text = line.translation,
                                            color = accent.copy(alpha = if (isActive) 0.95f else 0.55f),
                                            fontSize = 13.sp
                                        )
                                    }
                                }
                            }
                        }
                    } else if (!state.lyrics.plain.isNullOrBlank()) {
                        LazyColumn(modifier = Modifier.weight(1f)) {
                            item {
                                Text(state.lyrics.plain, color = AppColors.TextPrimary, fontSize = 16.sp, lineHeight = 26.sp)
                            }
                        }
                    } else {
                        Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                            Text("No lyrics available for this track", color = AppColors.TextSecondary)
                        }
                    }
                }
            }

            // Bottom mode switcher (YouTube Music style: PLAYER | UP NEXT | LYRICS)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 8.dp),
                horizontalArrangement = Arrangement.SpaceEvenly
            ) {
                listOf(
                    NpTab.PLAYER to "PLAYER",
                    NpTab.UP_NEXT to "UP NEXT",
                    NpTab.LYRICS to "LYRICS"
                ).forEach { (t, label) ->
                    val sel = tab == t
                    TextButton(onClick = { tab = t }) {
                        Text(
                            text = label,
                            color = if (sel) Color.White else AppColors.TextSecondary,
                            fontWeight = if (sel) FontWeight.Bold else FontWeight.Medium,
                            fontSize = 13.sp
                        )
                    }
                }
            }
        }
    }
}

fun fmtMs(ms: Long): String {
    val totalSec = (ms / 1000L).coerceAtLeast(0L)
    val m = totalSec / 60L
    val s = totalSec % 60L
    return "%d:%02d".format(m, s)
}

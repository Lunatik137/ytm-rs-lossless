package com.ytmrs.lossless.ui

import android.app.Activity
import android.view.WindowManager
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import kotlinx.coroutines.launch
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.ThemePreset
import com.ytmrs.lossless.data.YtmEngine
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
    val palette = rememberAnimatedPalette(state.artworkPalette)
    val accent = palette.primary
    val amoled = state.settings.themePreset == ThemePreset.AMOLED
    val tabs = remember { NpTab.entries }
    val pagerState = rememberPagerState(initialPage = 0, pageCount = { tabs.size })
    val pagerScope = rememberCoroutineScope()
    val tab = tabs[pagerState.currentPage]
    var draggingFraction by remember { mutableStateOf<Float?>(null) }
    var showSleepSheet by remember { mutableStateOf(false) }

    val liked = track.id in state.likedIds
    val downloaded = remember(state.downloadedTracks, track.id) {
        state.downloadedTracks.any { it.id == track.id }
    }

    // Keep screen on when viewing Karaoke Lyrics
    val view = LocalView.current
    val keepOn = tab == NpTab.LYRICS && state.settings.keepScreenOnLyrics
    DisposableEffect(keepOn, view) {
        val window = (view.context as? Activity)?.window
        if (keepOn) {
            window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        onDispose {
            window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(if (amoled) Color.Black else Color(0xFF09090E))
            .clickable(
                indication = null,
                interactionSource = remember { MutableInteractionSource() }
            ) {}
    ) {
        KawarpMeshBackground(
            palette = palette,
            animated = state.settings.kawarpMesh,
            amoled = amoled,
            modifier = Modifier.fillMaxSize()
        )

        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .navigationBarsPadding()
                .padding(vertical = 10.dp)
        ) {
            // Top bar: collapse + flexible quality/source switcher + fixed-size info & circular download
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                IconButton(
                    onClick = onDismiss,
                    modifier = Modifier.requiredSize(40.dp)
                ) {
                    Icon(
                        Icons.Rounded.KeyboardArrowDown,
                        contentDescription = "Thu gọn",
                        tint = Color.White,
                        modifier = Modifier.size(30.dp)
                    )
                }

                Box(
                    modifier = Modifier.weight(1f),
                    contentAlignment = Alignment.Center
                ) {
                    Surface(
                        shape = RoundedCornerShape(50),
                        color = accent.copy(alpha = 0.25f),
                        modifier = Modifier.clickable {
                            vm.openSourceSwitcher(true)
                        }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp)
                        ) {
                            Text(
                                text = buildString {
                                    append(state.qualityBadge.ifBlank { "Nguồn phát" })
                                    if (state.sourceLabel.isNotBlank()) append(" · ${state.sourceLabel}")
                                },
                                color = Color.White,
                                fontSize = 11.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false)
                            )
                            Icon(
                                Icons.Rounded.KeyboardArrowDown,
                                contentDescription = "Chuyển nguồn phát",
                                tint = Color.White.copy(alpha = 0.85f),
                                modifier = Modifier.size(16.dp)
                            )
                        }
                    }
                }

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(2.dp)
                ) {
                    IconButton(
                        onClick = { vm.openTrackDetail(track) },
                        modifier = Modifier.requiredSize(40.dp)
                    ) {
                        Icon(
                            Icons.Rounded.Info,
                            contentDescription = "Chi tiết bài hát",
                            tint = Color.White.copy(alpha = 0.92f),
                            modifier = Modifier.size(22.dp)
                        )
                    }
                    CircularDownloadButton(
                        progress = state.downloadProgress[track.id],
                        isDownloaded = downloaded,
                        accent = accent
                    ) {
                        if (downloaded) vm.deleteDownload(track.id) else vm.downloadTrack(track)
                    }
                }
            }

            if (state.error != null || state.statusMessage != null) {
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = if (state.error != null) Color(0xFF3A1A20) else AppColors.SpotifyGreen.copy(alpha = 0.22f),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 20.dp, vertical = 4.dp)
                        .clickable {
                            vm.dismissError()
                            vm.dismissStatusMessage()
                        }
                ) {
                    Text(
                        text = state.error ?: state.statusMessage.orEmpty(),
                        color = Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)
                    )
                }
            }

            HorizontalPager(
                state = pagerState,
                beyondViewportPageCount = 1,
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
            ) { page ->
                when (tabs[page]) {
                    NpTab.PLAYER -> {
                        Column(
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(horizontal = 20.dp)
                        ) {
                            Spacer(Modifier.height(10.dp))
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .weight(1f, fill = false)
                                    .aspectRatio(1f)
                                    .shadow(
                                        elevation = 24.dp,
                                        shape = RoundedCornerShape(18.dp),
                                        ambientColor = accent,
                                        spotColor = accent
                                    )
                                    .clip(RoundedCornerShape(18.dp))
                                    .background(Color(0xFF1A1B22))
                            ) {
                                AsyncImage(
                                    model = YtmEngine.upscaleThumb(track.thumb, 720),
                                    contentDescription = track.title,
                                    contentScale = ContentScale.Crop,
                                    modifier = Modifier.fillMaxSize()
                                )
                            }

                            Spacer(Modifier.height(18.dp))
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
                                        color = Color.White.copy(alpha = 0.72f),
                                        fontSize = 15.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                                IconButton(onClick = { vm.toggleLike(track) }) {
                                    Icon(
                                        imageVector = if (liked) Icons.Rounded.Favorite else Icons.Rounded.FavoriteBorder,
                                        contentDescription = "Thích",
                                        tint = if (liked) accent else Color.White.copy(alpha = 0.75f)
                                    )
                                }
                            }

                            Spacer(Modifier.height(10.dp))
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
                                Text(fmtMs(shownPos), color = Color.White.copy(alpha = 0.7f), fontSize = 12.sp)
                                Text(fmtMs(state.durationMs), color = Color.White.copy(alpha = 0.7f), fontSize = 12.sp)
                            }

                            Spacer(Modifier.height(8.dp))
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceEvenly,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                IconButton(onClick = { vm.toggleShuffle() }) {
                                    Icon(
                                        Icons.Rounded.Shuffle,
                                        contentDescription = "Trộn bài",
                                        tint = if (state.shuffleEnabled) accent else Color.White.copy(alpha = 0.65f),
                                        modifier = Modifier.size(24.dp)
                                    )
                                }
                                IconButton(onClick = { vm.prevTrack() }, modifier = Modifier.size(48.dp)) {
                                    Icon(Icons.Rounded.SkipPrevious, contentDescription = "Trước", tint = Color.White, modifier = Modifier.size(34.dp))
                                }
                                Box(
                                    modifier = Modifier
                                        .size(66.dp)
                                        .clip(CircleShape)
                                        .background(Color.White)
                                        .clickable { vm.togglePlayPause() },
                                    contentAlignment = Alignment.Center
                                ) {
                                    if (state.isResolving || state.isBuffering) {
                                        CircularProgressIndicator(color = Color.Black, strokeWidth = 3.dp, modifier = Modifier.size(28.dp))
                                    } else {
                                        Icon(
                                            imageVector = if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                                            contentDescription = "Phát/Tạm dừng",
                                            tint = Color.Black,
                                            modifier = Modifier.size(36.dp)
                                        )
                                    }
                                }
                                IconButton(onClick = { vm.nextTrack() }, modifier = Modifier.size(48.dp)) {
                                    Icon(Icons.Rounded.SkipNext, contentDescription = "Tiếp", tint = Color.White, modifier = Modifier.size(34.dp))
                                }
                                IconButton(onClick = { vm.toggleRepeatOne() }) {
                                    Icon(
                                        Icons.Rounded.RepeatOne,
                                        contentDescription = "Lặp 1 bài",
                                        tint = if (state.repeatOne) accent else Color.White.copy(alpha = 0.65f),
                                        modifier = Modifier.size(24.dp)
                                    )
                                }
                            }

                            Spacer(Modifier.height(10.dp))
                            // PC-inspired quick feature pills (Speed, A-B Loop, Sleep Timer, Lyrics)
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally)
                            ) {
                                val nextSpeed = when (state.settings.playbackSpeed) {
                                    1.0f -> 1.25f
                                    1.25f -> 1.5f
                                    1.5f -> 0.85f
                                    else -> 1.0f
                                }
                                FeatureChip(
                                    text = "${String.format(java.util.Locale.US, "%.2f", state.settings.playbackSpeed).trimEnd('0').trimEnd('.')}x",
                                    active = state.settings.playbackSpeed != 1.0f,
                                    accent = accent
                                ) {
                                    vm.updateSettings { it.copy(playbackSpeed = nextSpeed) }
                                }

                                val abLabel = when {
                                    state.abLoopStartMs == null -> "A-B"
                                    state.abLoopEndMs == null -> "A: ${fmtMs(state.abLoopStartMs)}"
                                    else -> "${fmtMs(state.abLoopStartMs)}-${fmtMs(state.abLoopEndMs)}"
                                }
                                FeatureChip(
                                    text = abLabel,
                                    active = state.abLoopStartMs != null,
                                    accent = accent
                                ) {
                                    vm.cycleAbLoop()
                                }

                                val sleepLabel = when {
                                    state.sleepAfterCurrentTrack -> "Hết bài"
                                    state.sleepTimerRemainingMs > 0L -> fmtMs(state.sleepTimerRemainingMs)
                                    else -> "Hẹn giờ"
                                }
                                FeatureChip(
                                    text = sleepLabel,
                                    active = state.sleepTimerRemainingMs > 0L || state.sleepAfterCurrentTrack,
                                    accent = accent
                                ) {
                                    showSleepSheet = !showSleepSheet
                                }

                                FeatureChip(
                                    text = "EQ",
                                    active = state.settings.eqEnabled,
                                    accent = accent
                                ) {
                                    onDismiss()
                                    vm.selectTab(com.ytmrs.lossless.data.MainTab.SETTINGS)
                                    vm.openSettingsSection("sound")
                                }
                            }

                            if (showSleepSheet) {
                                Spacer(Modifier.height(8.dp))
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally)
                                ) {
                                    listOf(0 to "Tắt", 15 to "15p", 30 to "30p", 60 to "60p").forEach { (m, lbl) ->
                                        FeatureChip(lbl, false, accent) {
                                            vm.setSleepTimerMinutes(m)
                                            showSleepSheet = false
                                        }
                                    }
                                    FeatureChip("Hết bài", state.sleepAfterCurrentTrack, accent) {
                                        vm.setSleepAfterCurrentTrack(true)
                                        showSleepSheet = false
                                    }
                                }
                            }
                        }
                    }

                    NpTab.UP_NEXT -> {
                        Column(
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(horizontal = 20.dp)
                        ) {
                            Spacer(Modifier.height(8.dp))
                            Text(
                                text = "Tiếp theo (${state.queue.size})",
                                color = Color.White,
                                fontSize = 18.sp,
                                fontWeight = FontWeight.Bold
                            )
                            Spacer(Modifier.height(10.dp))
                            LazyColumn(modifier = Modifier.weight(1f)) {
                                itemsIndexed(state.queue) { idx, item ->
                                    TrackRow(
                                        track = item,
                                        highlight = idx == state.queueIndex,
                                        accent = accent,
                                        onClick = { vm.playQueue(state.queue, idx) }
                                    )
                                }
                            }
                        }
                    }

                    NpTab.LYRICS -> {
                        KaraokeLyricsView(
                            lyrics = state.lyrics,
                            positionMs = state.positionMs,
                            durationMs = state.durationMs,
                            isPlaying = state.isPlaying,
                            playbackSpeed = state.settings.playbackSpeed,
                            palette = palette,
                            settings = state.settings,
                            translating = state.translatingLyrics,
                            onSeekMs = { vm.seekToMs(it) },
                            onUpdateSettings = { vm.updateSettings(it) },
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(horizontal = 20.dp)
                        )
                    }
                }
            }

            // Bottom mode switcher (YT Music style: PLAYER | UP NEXT | LYRICS)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp)
                    .padding(top = 6.dp),
                horizontalArrangement = Arrangement.SpaceEvenly
            ) {
                listOf(
                    NpTab.PLAYER to "TRÌNH PHÁT",
                    NpTab.UP_NEXT to "TIẾP THEO",
                    NpTab.LYRICS to "LỜI BÀI HÁT"
                ).forEach { (t, label) ->
                    val sel = tab == t
                    TextButton(onClick = { pagerScope.launch { pagerState.animateScrollToPage(t.ordinal) } }) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            Text(
                                text = label,
                                color = if (sel) Color.White else Color.White.copy(alpha = 0.55f),
                                fontWeight = if (sel) FontWeight.Bold else FontWeight.Medium,
                                fontSize = 13.sp
                            )
                            Spacer(Modifier.height(4.dp))
                            Box(
                                modifier = Modifier
                                    .width(28.dp)
                                    .height(2.5.dp)
                                    .clip(RoundedCornerShape(2.dp))
                                    .background(if (sel) accent else Color.Transparent)
                            )
                        }
                    }
                }
            }
        }

        if (state.sourceSheetOpen) {
            SourceSwitcherSheet(
                state = state,
                vm = vm,
                onOpenTrackDetail = { vm.openTrackDetail(track) },
                onDismiss = { vm.openSourceSwitcher(false) }
            )
        }
    }
}

@Composable
private fun FeatureChip(text: String, active: Boolean, accent: Color, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(50),
        color = if (active) accent.copy(alpha = 0.30f) else Color.White.copy(alpha = 0.12f),
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Text(
            text = text,
            color = Color.White,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 5.dp)
        )
    }
}

fun fmtMs(ms: Long): String {
    val totalSec = (ms / 1000L).coerceAtLeast(0L)
    val m = totalSec / 60L
    val s = totalSec % 60L
    return "%d:%02d".format(m, s)
}

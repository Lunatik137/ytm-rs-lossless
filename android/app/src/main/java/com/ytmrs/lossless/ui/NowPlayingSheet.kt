package com.ytmrs.lossless.ui

import android.app.Activity
import android.provider.Settings
import android.view.WindowManager
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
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
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.unit.LayoutDirection
import coil.compose.AsyncImage
import coil.request.ImageRequest
import com.ytmrs.lossless.data.ThemePreset
import com.ytmrs.lossless.data.TransitionMode
import com.ytmrs.lossless.data.YtmEngine
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.QueueRepeat
import com.ytmrs.lossless.player.PlayerViewModel
import kotlin.math.PI
import kotlin.math.roundToInt
import kotlin.math.sin

private enum class NpTab { PLAYER, UP_NEXT, LYRICS }

@Composable
private fun MixingArtwork(
    current: String?,
    incoming: String?,
    title: String,
    progress: Float?,
    outgoingColor: Color,
    incomingColor: Color,
    reduceMotion: Boolean,
    modifier: Modifier
) {
    val context = LocalContext.current
    val shape = RoundedCornerShape(18.dp)
    val currentRequest = remember(context, current) { ImageRequest.Builder(context).data(current).size(720).build() }
    val incomingRequest = remember(context, incoming) { ImageRequest.Builder(context).data(incoming).size(720).build() }
    val p = progress ?: 0f
    val glow = if (reduceMotion) 0f else sin(PI.toFloat() * p).coerceAtLeast(0f)
    val tint = lerp(outgoingColor, incomingColor, p)
    Box(modifier.shadow(24.dp + 12.dp * glow, shape, ambientColor = tint, spotColor = tint)) {
        Box(Modifier.matchParentSize().clip(shape).background(Color(0xFF1A1B22))) {
            AsyncImage(currentRequest, title, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            if (incoming != null && incoming != current) {
                AsyncImage(
                    incomingRequest,
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize().graphicsLayer {
                        alpha = p * p * (3f - 2f * p)
                        val scale = if (reduceMotion) 1f else 1f + 0.045f * (1f - p)
                        scaleX = scale
                        scaleY = scale
                    }
                )
            }
            if (glow > 0.01f) Canvas(Modifier.matchParentSize()) {
                val center = size.width * (1.35f * p - .16f)
                val halfWidth = size.width * .24f
                drawRect(Brush.linearGradient(
                    listOf(Color.Transparent, tint.copy(alpha = .20f * glow), Color.Transparent),
                    start = Offset(center - halfWidth, 0f),
                    end = Offset(center + halfWidth, size.height * .34f)
                ))
                drawRoundRect(
                    Brush.linearGradient(listOf(outgoingColor.copy(alpha = .65f * glow),
                        Color.White.copy(alpha = .50f * glow), incomingColor.copy(alpha = .65f * glow))),
                    cornerRadius = CornerRadius(18.dp.toPx()),
                    style = Stroke(2.dp.toPx())
                )
            }
        }
    }
}

private fun Modifier.mixProgressSheen(
    played: Float,
    progress: Float?,
    outgoing: Color,
    incoming: Color
): Modifier {
    val p = progress ?: return this
    return drawWithContent {
        drawContent()
        val inset = 12.dp.toPx()
        val width = (size.width - 2 * inset).coerceAtLeast(0f) * played.coerceIn(0f, 1f)
        if (width <= 1f) return@drawWithContent
        val left = if (layoutDirection == LayoutDirection.Ltr) inset else size.width - inset - width
        val height = 3.dp.toPx()
        val envelope = sin(PI.toFloat() * p).coerceAtLeast(0f)
        val center = left + width * if (layoutDirection == LayoutDirection.Ltr) p else 1f - p
        val span = 24.dp.toPx()
        val accent = lerp(outgoing, incoming, p)
        drawRoundRect(
            Brush.horizontalGradient(
                listOf(Color.Transparent, lerp(accent, Color.White, .64f).copy(alpha = envelope), Color.Transparent),
                startX = center - span, endX = center + span
            ),
            topLeft = Offset(left, (size.height - height) / 2),
            size = Size(width, height),
            cornerRadius = CornerRadius(height / 2)
        )
    }
}

@Composable
fun NowPlayingSheet(
    state: AppUiState,
    vm: PlayerViewModel,
    onDismiss: () -> Unit
) {
    val track = state.currentTrack ?: return
    val context = LocalContext.current
    val targetPalette = rememberAnimatedPalette(state.artworkPalette)
    val mixP = if (state.isMixing) state.mixProgress?.coerceIn(0f, 1f) else null
    val nextIndex = if (state.queueIndex == state.queue.lastIndex && state.repeat == QueueRepeat.PLAYLIST) 0
        else state.queueIndex + 1
    val upcoming = state.mixIncomingTrack ?: state.queue.getOrNull(nextIndex)?.takeIf {
        nextIndex != state.queueIndex && !state.shuffleEnabled && !state.repeatOne && state.settings.transitionMode != TransitionMode.OFF
    }
    val nextArt = YtmEngine.upscaleThumb(upcoming?.thumb, 720)
    val incomingPalette by produceState<ArtworkPalette?>(null, nextArt, state.settings.dynamicColor) {
        value = null
        if (state.settings.dynamicColor && nextArt != null) value = extractArtworkPalette(context, nextArt)
    }
    val oldPalette = state.previousTrackPalette ?: targetPalette
    val nextPalette = incomingPalette ?: targetPalette
    val palette = if (mixP != null) {
        ArtworkPalette(
            primary = lerp(oldPalette.primary, nextPalette.primary, mixP),
            secondary = lerp(oldPalette.secondary, nextPalette.secondary, mixP),
            deep = lerp(oldPalette.deep, nextPalette.deep, mixP),
            glow = lerp(oldPalette.glow, nextPalette.glow, mixP)
        )
    } else targetPalette
    val accent = palette.primary
    val amoled = state.settings.themePreset == ThemePreset.AMOLED
    val reduceMotion = remember(context) {
        runCatching {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
        }.getOrDefault(false)
    }
    val tabs = remember { NpTab.entries }
    val pagerState = rememberPagerState(initialPage = 0, pageCount = { tabs.size })
    val pagerScope = rememberCoroutineScope()
    val tab = tabs[pagerState.currentPage]
    var draggingFraction by remember { mutableStateOf<Float?>(null) }
    var showStudio by remember(state.queueVersion) { mutableStateOf(false) }
    if (showStudio && state.queueIndex < state.queue.lastIndex) StudioDialog(vm, state.queueIndex.coerceAtLeast(0), state.queue.lastIndex - 1) { showStudio = false }
    var showSmartQueue by remember(state.queueVersion) { mutableStateOf(false) }
    var queueLocks by remember(state.queueVersion) { mutableStateOf(emptySet<Int>()) }
    var journey by remember { mutableStateOf(com.ytmrs.lossless.player.EnergyJourney.BALANCED) }
    if (showSmartQueue) {
        val initial = (state.queueIndex + 1..minOf(state.queue.lastIndex, state.queueIndex + 16)).toList()
        val proposal = state.smartQueuePreview?.takeIf { state.smartQueueRevision == state.queueVersion }
        val close = { vm.dismissSmartPreview(); showSmartQueue = false }
        AlertDialog(onDismissRequest = close, title = { Text("Xếp thứ tự theo nhạc") },
            text = {
                Column {
                    Text(if (proposal != null && proposal == initial) "Thứ tự hiện tại phù hợp với dữ liệu đo được."
                        else "Đánh dấu bài cần giữ vị trí. Ứng dụng phân tích các bài đã tải trên máy.")
                    com.ytmrs.lossless.player.EnergyJourney.entries.forEach { profile ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(selected = journey == profile, enabled = !state.smartQueueBusy, onClick = {
                                vm.dismissSmartPreview()
                                journey = profile
                            })
                            Text(profile.label)
                        }
                    }
                    LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                        items((proposal ?: initial).size) { i ->
                            val index = (proposal ?: initial)[i]
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Checkbox(checked = index in queueLocks || index == initial.first(),
                                    enabled = index != initial.first() && !state.smartQueueBusy,
                                    onCheckedChange = { checked ->
                                        vm.dismissSmartPreview()
                                        queueLocks = if (checked) queueLocks + index else queueLocks - index
                                    })
                                Text(state.queue[index].title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }
            }, dismissButton = { TextButton(onClick = close) { Text("Đóng") } },
            confirmButton = {
                if (proposal != null) TextButton(enabled = proposal != initial && !state.isMixing, onClick = {
                    vm.applySmartQueue()
                    showSmartQueue = false
                }) { Text("Áp dụng") }
                else TextButton(enabled = !state.smartQueueBusy, onClick = { vm.previewSmartQueue(queueLocks, journey) }) {
                    Text(if (state.smartQueueBusy) "Đang phân tích…" else "Xem trước")
                }
            })
    }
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
            animated = state.settings.kawarpMesh && !reduceMotion,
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
                            MixingArtwork(
                                current = YtmEngine.upscaleThumb(track.thumb, 720),
                                incoming = nextArt,
                                title = track.title,
                                progress = mixP,
                                outgoingColor = oldPalette.primary,
                                incomingColor = nextPalette.primary,
                                reduceMotion = reduceMotion,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .weight(1f, fill = false)
                                    .aspectRatio(1f)
                            )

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
                            val sliderTrackColor = if (mixP != null) {
                                lerp(accent, palette.glow, (0.5f + 0.5f * sin(mixP * PI.toFloat())))
                            } else accent
                            Slider(
                                value = sliderVal,
                                onValueChange = { draggingFraction = it },
                                onValueChangeFinished = {
                                    draggingFraction?.let { vm.seekToFraction(it) }
                                    draggingFraction = null
                                },
                                colors = SliderDefaults.colors(
                                    thumbColor = Color.White,
                                    activeTrackColor = sliderTrackColor,
                                    inactiveTrackColor = Color.White.copy(alpha = 0.22f)
                                ),
                                modifier = Modifier.fillMaxWidth().mixProgressSheen(
                                    sliderVal, mixP.takeUnless { reduceMotion || draggingFraction != null },
                                    oldPalette.primary, nextPalette.primary
                                )
                            )
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                val shownPos = draggingFraction?.let { (it * state.durationMs).toLong() } ?: state.positionMs
                                Text(fmtMs(shownPos), color = Color.White.copy(alpha = 0.7f), fontSize = 12.sp)
                                if (mixP != null) {
                                    MixingGlassBadge(
                                        progress = mixP,
                                        bpm = state.mixBpm,
                                        accent = accent,
                                        prevAccent = state.previousTrackPalette?.primary ?: accent,
                                        reduceMotion = reduceMotion
                                    )
                                } else if (state.qualityBadge.isNotBlank()) {
                                    Text(
                                        text = state.qualityBadge,
                                        color = Color.White.copy(alpha = 0.55f),
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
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
                                IconButton(onClick = { vm.cycleRepeat() }) {
                                    Icon(
                                        if (state.repeatOne) Icons.Rounded.RepeatOne else Icons.Rounded.Repeat,
                                        contentDescription = state.repeat.label,
                                        tint = if (state.repeat != QueueRepeat.OFF) accent else Color.White.copy(alpha = 0.65f),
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
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    text = "Tiếp theo (${state.queue.size})",
                                    color = Color.White,
                                    fontSize = 18.sp,
                                    fontWeight = FontWeight.Bold
                                )
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    IconButton(onClick = { vm.toggleShuffle() }, modifier = Modifier.size(34.dp)) {
                                        Icon(
                                            Icons.Rounded.Shuffle,
                                            contentDescription = "Trộn bài",
                                            tint = if (state.shuffleEnabled) accent else Color.White.copy(alpha = 0.6f),
                                            modifier = Modifier.size(19.dp)
                                        )
                                    }
                                    IconButton(onClick = { vm.cycleRepeat() }, modifier = Modifier.size(34.dp)) {
                                        Icon(
                                            if (state.repeatOne) Icons.Rounded.RepeatOne else Icons.Rounded.Repeat,
                                            contentDescription = state.repeat.label,
                                            tint = if (state.repeat != QueueRepeat.OFF) accent else Color.White.copy(alpha = 0.6f),
                                            modifier = Modifier.size(19.dp)
                                        )
                                    }
                                    val amOn = state.settings.transitionMode == TransitionMode.AUTOMIX
                                    FeatureChip(
                                        text = "AutoMix",
                                        active = amOn,
                                        accent = accent
                                    ) {
                                        vm.toggleAutoMixFromUpNext()
                                    }
                                }
                            }
                            Spacer(Modifier.height(10.dp))
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Column(Modifier.weight(1f)) {
                                    Text("Tự động phát", color = Color.White)
                                    Text("Thêm bài tương tự khi hết hàng chờ", color = Color.LightGray, fontSize = 13.sp)
                                }
                                Switch(checked = state.settings.autoplay, onCheckedChange = { enabled ->
                                    vm.updateSettings { it.copy(autoplay = enabled) }
                                })
                            }
                            if (state.queueIndex in 0 until state.queue.lastIndex && !state.shuffleEnabled &&
                                state.settings.transitionMode == TransitionMode.AUTOMIX) {
                                TextButton(enabled = !state.isMixing, onClick = { showStudio = true }) { Text("Chỉnh chuyển tiếp") }
                            }
                            if (!state.shuffleEnabled && state.queue.lastIndex - state.queueIndex >= 3) {
                                Row {
                                    TextButton(enabled = !state.isMixing, onClick = { showSmartQueue = true }) { Text("Xếp thứ tự theo nhạc") }
                                    if (state.smartUndoRevision == state.queueVersion) {
                                        TextButton(enabled = !state.isMixing, onClick = { vm.applySmartQueue(undo = true) }) { Text("Hoàn tác") }
                                    }
                                }
                            }
                            LazyColumn(modifier = Modifier.weight(1f)) {
                                if (state.loadingRecommendations) item {
                                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                                    Text("Đang tìm bài tiếp theo", modifier = Modifier.padding(12.dp))
                                }
                                itemsIndexed(state.queue) { idx, item ->
                                    TrackRow(
                                        track = item,
                                        highlight = idx == state.queueIndex,
                                        accent = accent,
                                        trailingIcon = {
                                            QueueMoveHandle(idx, state.queue.lastIndex, state.queueVersion, vm::moveQueueTrack)
                                        },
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
private fun MixingGlassBadge(
    progress: Float,
    bpm: Float?,
    accent: Color,
    prevAccent: Color,
    reduceMotion: Boolean
) {
    val shine = if (reduceMotion) .5f else sin(PI.toFloat() * progress).coerceIn(0f, 1f)
    val rimStart = lerp(prevAccent, accent, progress)
    val rimEnd = lerp(Color.White.copy(alpha = 0.85f), accent, 0.45f)
    val brush = Brush.horizontalGradient(
        colors = listOf(
            rimStart.copy(alpha = 0.55f),
            rimEnd.copy(alpha = 0.55f + 0.37f * shine),
            rimStart.copy(alpha = 0.55f)
        )
    )
    val label = if (bpm != null && bpm in 40f..220f) {
        "Đang phối · ${bpm.roundToInt()} BPM"
    } else {
        "Đang phối"
    }
    Surface(
        shape = RoundedCornerShape(50),
        color = Color(0xCC12141E),
        border = BorderStroke(1.dp, brush)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Icon(Icons.Rounded.GraphicEq, contentDescription = null,
                tint = lerp(rimStart, rimEnd, shine), modifier = Modifier.size(13.dp))
            Text(
                text = label,
                color = Color.White,
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1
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

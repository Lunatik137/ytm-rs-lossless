package com.ytmrs.lossless.ui

import android.app.Activity
import android.provider.Settings
import android.view.WindowManager
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.sp
import androidx.compose.ui.unit.LayoutDirection
import coil.compose.AsyncImage
import coil.request.ImageRequest
import com.ytmrs.lossless.data.SpotifyArtwork
import com.ytmrs.lossless.data.ThemePreset
import com.ytmrs.lossless.data.TrackItem
import com.ytmrs.lossless.data.TransitionMode
import com.ytmrs.lossless.data.YtmEngine
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.EnergyJourney
import com.ytmrs.lossless.player.QueueRepeat
import com.ytmrs.lossless.player.PlayerViewModel
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.sin

private enum class NpTab { PLAYER, UP_NEXT, LYRICS }

private val UpNextRowHeight = 60.dp
private val UpNextEndPadding = 8.dp

private class QueueDrag(val from: Int, val startY: Float, val rowTop: Int, val rowHeight: Int) {
    var pointerY by mutableFloatStateOf(startY)
    var scroll by mutableFloatStateOf(0f)

    fun target(last: Int): Int =
        (from + ((pointerY - startY + scroll) / rowHeight).roundToInt()).coerceIn(0, last)
}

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
    val covers = remember(current) { SpotifyArtwork.variants(current, 1500) }
    val nextCovers = remember(incoming) { SpotifyArtwork.variants(incoming, 1500) }
    var index by remember(current) { mutableIntStateOf(0) }
    var nextIndex by remember(incoming) { mutableIntStateOf(0) }
    val currentRequest = remember(context, covers, index) {
        ImageRequest.Builder(context).data(covers.getOrNull(index)).size(if (covers.size > 1) 1500 else 720).build()
    }
    val incomingRequest = remember(context, nextCovers, nextIndex) {
        ImageRequest.Builder(context).data(nextCovers.getOrNull(nextIndex)).size(if (nextCovers.size > 1) 1500 else 720).build()
    }
    val p = progress ?: 0f
    val glow = if (reduceMotion) 0f else sin(PI.toFloat() * p).coerceAtLeast(0f)
    val tint = lerp(outgoingColor, incomingColor, p)
    Box(modifier.shadow(24.dp + 12.dp * glow, shape, ambientColor = tint, spotColor = tint)) {
        Box(Modifier.matchParentSize().clip(shape).background(Color(0xFF1A1B22))) {
            AsyncImage(currentRequest, title, Modifier.fillMaxSize(), contentScale = ContentScale.Crop,
                onError = { if (index < covers.lastIndex) index++ })
            if (incoming != null && incoming != current) {
                AsyncImage(
                    incomingRequest,
                    onError = { if (nextIndex < nextCovers.lastIndex) nextIndex++ },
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
@OptIn(ExperimentalLayoutApi::class)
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
    var incomingPalette by remember(nextArt, state.settings.dynamicColor) { mutableStateOf<ArtworkPalette?>(null) }
    LaunchedEffect(nextArt, state.settings.dynamicColor) {
        if (state.settings.dynamicColor && nextArt != null) incomingPalette = extractArtworkPalette(context, nextArt)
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
    if (showStudio && state.queueIndex < state.queue.lastIndex) {
        StudioDialog(vm, state.queueIndex.coerceAtLeast(0), state.queue.lastIndex - 1, accent) { showStudio = false }
    }
    var showSmartQueue by remember(state.queueVersion) { mutableStateOf(false) }
    var queueLocks by remember(state.queueVersion) { mutableStateOf(emptySet<Int>()) }
    var journey by remember { mutableStateOf(EnergyJourney.BALANCED) }
    if (showSmartQueue) {
        val initial = (state.queueIndex + 1..minOf(state.queue.lastIndex, state.queueIndex + 16)).toList()
        val proposal = state.smartQueuePreview?.takeIf { state.smartQueueRevision == state.queueVersion }
        val close = { vm.dismissSmartPreview(); showSmartQueue = false }
        AlertDialog(
            onDismissRequest = close,
            containerColor = Color(0xFF14161F),
            titleContentColor = Color.White,
            textContentColor = Color.White,
            shape = RoundedCornerShape(20.dp),
            title = { Text("Xếp thứ tự theo nhạc", fontSize = 19.sp, fontWeight = FontWeight.SemiBold) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        if (proposal != null && proposal == initial) "Thứ tự hiện tại phù hợp với dữ liệu đo được."
                        else "Đánh dấu bài cần giữ vị trí. Ứng dụng phân tích các bài đã tải trên máy.",
                        color = Color.White.copy(alpha = 0.70f),
                        style = MaterialTheme.typography.bodySmall
                    )
                    Row(
                        Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        EnergyJourney.entries.forEach { profile ->
                            FilterChip(
                                selected = journey == profile,
                                enabled = !state.smartQueueBusy,
                                onClick = {
                                    vm.dismissSmartPreview()
                                    journey = profile
                                },
                                label = { Text(profile.label, maxLines = 1) },
                                colors = FilterChipDefaults.filterChipColors(
                                    labelColor = Color.White,
                                    selectedLabelColor = Color.White,
                                    selectedContainerColor = accent.copy(alpha = 0.25f)
                                )
                            )
                        }
                    }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.10f))
                    val shown = proposal ?: initial
                    LazyColumn(modifier = Modifier.heightIn(max = 248.dp)) {
                        items(shown.size) { i ->
                            val index = shown[i]
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Checkbox(checked = index in queueLocks || index == initial.first(),
                                    enabled = index != initial.first() && !state.smartQueueBusy,
                                    colors = CheckboxDefaults.colors(checkedColor = accent),
                                    onCheckedChange = { checked ->
                                        vm.dismissSmartPreview()
                                        queueLocks = if (checked) queueLocks + index else queueLocks - index
                                    })
                                Column(Modifier.weight(1f)) {
                                    val item = state.queue[index]
                                    Text(item.title, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(item.artist, color = Color.White.copy(alpha = 0.60f), fontSize = 11.sp,
                                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    }
                }
            }, dismissButton = { TextButton(onClick = close) { Text("Đóng", color = Color.White.copy(alpha = 0.72f)) } },
            confirmButton = {
                val buttonColors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = Color(0xFF14161F))
                if (proposal != null) Button(colors = buttonColors, enabled = proposal != initial && !state.isMixing, onClick = {
                    vm.applySmartQueue()
                    showSmartQueue = false
                }) { Text("Áp dụng") }
                else Button(colors = buttonColors, enabled = !state.smartQueueBusy, onClick = { vm.previewSmartQueue(queueLocks, journey) }) {
                    Text(if (state.smartQueueBusy) "Đang phân tích…" else "Xem trước")
                }
            })
    }
    var showFlowSound by remember { mutableStateOf(false) }
    if (showFlowSound) FlowSound(state.settings, track, vm) { showFlowSound = false }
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

    val density = LocalDensity.current
    val dismissThresholdPx = remember(density) { with(density) { 140.dp.toPx() } }
    val dismissOffsetY = remember { Animatable(0f) }
    val dragCornerRadius = remember(dismissOffsetY.value) {
        (dismissOffsetY.value / 10f).coerceIn(0f, 28f).dp
    }
    val swipeDismissModifier = Modifier.pointerInput(onDismiss, dismissThresholdPx) {
        var totalDrag = 0f
        var lastVelocity = 0f
        var lastTime = 0L
        detectVerticalDragGestures(
            onDragStart = {
                totalDrag = dismissOffsetY.value
                lastVelocity = 0f
                lastTime = System.nanoTime()
            },
            onDragEnd = {
                val shouldDismiss = dismissOffsetY.value >= dismissThresholdPx || lastVelocity > 1600f
                if (shouldDismiss) {
                    onDismiss()
                } else {
                    pagerScope.launch {
                        dismissOffsetY.animateTo(
                            targetValue = 0f,
                            animationSpec = spring(stiffness = Spring.StiffnessMediumLow, dampingRatio = 0.85f)
                        )
                    }
                }
            },
            onDragCancel = {
                pagerScope.launch {
                    dismissOffsetY.animateTo(
                        targetValue = 0f,
                        animationSpec = spring(stiffness = Spring.StiffnessMediumLow, dampingRatio = 0.85f)
                    )
                }
            },
            onVerticalDrag = { change, dragAmount ->
                val now = System.nanoTime()
                val dt = ((now - lastTime) / 1_000_000_000f).coerceAtLeast(0.001f)
                lastVelocity = dragAmount / dt
                lastTime = now
                totalDrag = (totalDrag + dragAmount).coerceAtLeast(0f)
                if (dragAmount > 0f || dismissOffsetY.value > 0f) {
                    change.consume()
                    pagerScope.launch { dismissOffsetY.snapTo(totalDrag) }
                }
            }
        )
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .graphicsLayer { translationY = dismissOffsetY.value }
            .clip(RoundedCornerShape(topStart = dragCornerRadius, topEnd = dragCornerRadius))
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
                    .then(swipeDismissModifier)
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
                        modifier = Modifier.clip(RoundedCornerShape(50)).clickable {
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
                            Icons.Rounded.MoreVert,
                            contentDescription = "Tùy chọn bài hát",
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
                        .clip(RoundedCornerShape(10.dp)).clickable {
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
                                .then(swipeDismissModifier)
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
                                IconButton(
                                    onClick = { vm.openAddTrackToPersonal(track) },
                                    modifier = Modifier.size(38.dp)
                                ) {
                                    Icon(
                                        imageVector = Icons.Rounded.PlaylistAdd,
                                        contentDescription = "Thêm vào playlist cá nhân",
                                        tint = Color.White.copy(alpha = 0.80f),
                                        modifier = Modifier.size(22.dp)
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
                                PlayerPlayPause(state, Color.White, Color.Black) { vm.togglePlayPause() }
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
                                    text = "Âm thanh",
                                    active = state.settings.eqEnabled || (state.settings.songStages[track.id] ?: state.settings.flowStage).enabled,
                                    accent = accent
                                ) {
                                    showFlowSound = true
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
                        val queueListState = rememberLazyListState()
                        LaunchedEffect(state.currentTrack?.id, tab) {
                            if (tab == NpTab.UP_NEXT && state.queueIndex in state.queue.indices) {
                                queueListState.animateScrollToItem((state.queueIndex - 1).coerceAtLeast(0))
                            }
                        }
                        val canStudio = state.queueIndex in 0 until state.queue.lastIndex &&
                            !state.shuffleEnabled &&
                            state.settings.transitionMode == TransitionMode.AUTOMIX
                        val canSmartQueue = !state.shuffleEnabled && state.queue.lastIndex - state.queueIndex >= 3
                        val canUndoSmart = canSmartQueue && state.smartUndoRevision == state.queueVersion

                        Column(modifier = Modifier.fillMaxSize()) {
                            Spacer(Modifier.height(6.dp))
                            FlowRow(
                                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalArrangement = Arrangement.spacedBy(4.dp)
                            ) {
                                Row(
                                    modifier = Modifier.heightIn(min = 40.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Text(
                                        text = "Tiếp theo",
                                        color = Color.White,
                                        fontSize = 16.sp,
                                        maxLines = 1,
                                        fontWeight = FontWeight.Bold
                                    )
                                    if (state.queue.isNotEmpty()) {
                                        Surface(
                                            shape = RoundedCornerShape(50),
                                            color = Color.White.copy(alpha = 0.10f)
                                        ) {
                                            Text(
                                                text = "${(state.queueIndex + 1).coerceAtLeast(1)}/${state.queue.size}",
                                                color = Color.White.copy(alpha = 0.80f),
                                                fontSize = 11.5.sp,
                                                fontWeight = FontWeight.Medium,
                                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp)
                                            )
                                        }
                                    }
                                }
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    IconButton(onClick = { vm.toggleShuffle() }, modifier = Modifier.size(36.dp)) {
                                        Icon(
                                            Icons.Rounded.Shuffle,
                                            contentDescription = "Trộn bài",
                                            tint = if (state.shuffleEnabled) accent else Color.White.copy(alpha = 0.78f),
                                            modifier = Modifier.size(20.dp)
                                        )
                                    }
                                    IconButton(onClick = { vm.cycleRepeat() }, modifier = Modifier.size(36.dp)) {
                                        Icon(
                                            if (state.repeatOne) Icons.Rounded.RepeatOne else Icons.Rounded.Repeat,
                                            contentDescription = state.repeat.label,
                                            tint = if (state.repeat != QueueRepeat.OFF) accent else Color.White.copy(alpha = 0.78f),
                                            modifier = Modifier.size(20.dp)
                                        )
                                    }
                                    val amOn = state.settings.transitionMode == TransitionMode.AUTOMIX
                                    Surface(
                                        shape = RoundedCornerShape(50),
                                        color = if (amOn) accent.copy(alpha = 0.28f) else Color.White.copy(alpha = 0.10f),
                                        border = BorderStroke(
                                            1.dp,
                                            if (amOn) accent.copy(alpha = 0.55f) else Color.White.copy(alpha = 0.14f)
                                        ),
                                        modifier = Modifier.clip(RoundedCornerShape(50)).clickable { vm.toggleAutoMixFromUpNext() }
                                    ) {
                                        Text(
                                            text = "AutoMix",
                                            color = Color.White,
                                            fontSize = 11.5.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            modifier = Modifier.padding(horizontal = 11.dp, vertical = 5.dp)
                                        )
                                    }
                                }
                            }

                            Spacer(Modifier.height(8.dp))
                            Surface(
                                shape = RoundedCornerShape(12.dp),
                                color = Color.White.copy(alpha = 0.07f),
                                border = BorderStroke(1.dp, Color.White.copy(alpha = 0.08f)),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp)
                            ) {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(start = 12.dp, end = 6.dp, top = 4.dp, bottom = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(
                                            text = "Tự động phát",
                                            color = Color.White,
                                            fontSize = 13.5.sp,
                                            fontWeight = FontWeight.SemiBold
                                        )
                                        Text(
                                            text = "Thêm bài tương tự khi hết hàng chờ",
                                            color = Color.White.copy(alpha = 0.60f),
                                            fontSize = 11.5.sp,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    }
                                    Switch(
                                        checked = state.settings.autoplay,
                                        onCheckedChange = { enabled ->
                                            vm.updateSettings { it.copy(autoplay = enabled) }
                                        },
                                        colors = SwitchDefaults.colors(
                                            checkedThumbColor = Color.White,
                                            checkedTrackColor = accent,
                                            uncheckedThumbColor = Color.White.copy(alpha = 0.85f),
                                            uncheckedTrackColor = Color.White.copy(alpha = 0.18f),
                                            uncheckedBorderColor = Color.Transparent
                                        ),
                                        modifier = Modifier.scale(0.84f)
                                    )
                                }
                            }

                            if (canStudio || canSmartQueue) {
                                Spacer(Modifier.height(8.dp))
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState())
                                        .padding(horizontal = 10.dp),
                                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    if (canStudio) {
                                        QueueActionChip(
                                            text = "Chỉnh chuyển tiếp",
                                            icon = Icons.Rounded.Tune,
                                            active = false,
                                            enabled = !state.isMixing,
                                            accent = accent
                                        ) { showStudio = true }
                                    }
                                    if (canSmartQueue) {
                                        QueueActionChip(
                                            text = "Xếp thứ tự theo nhạc",
                                            icon = Icons.Rounded.AutoAwesome,
                                            active = false,
                                            enabled = !state.isMixing,
                                            accent = accent
                                        ) { showSmartQueue = true }
                                    }
                                    if (canUndoSmart) {
                                        QueueActionChip(
                                            text = "Hoàn tác",
                                            icon = Icons.Rounded.Undo,
                                            active = true,
                                            enabled = !state.isMixing,
                                            accent = accent
                                        ) { vm.applySmartQueue(undo = true) }
                                    }
                                }
                            }

                            Spacer(Modifier.height(6.dp))
                            UpNextList(state, vm, queueListState, accent, reduceMotion, Modifier.weight(1f))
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
                                .padding(horizontal = 20.dp),
                            availableLyrics = state.availableLyrics,
                            onSelectLyricsSource = vm::selectLyricsSource,
                            onOpenLyricsSettings = {
                                onDismiss()
                                vm.selectTab(com.ytmrs.lossless.data.MainTab.SETTINGS)
                                vm.openSettingsSection("lyrics")
                            }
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
private fun QueueActionChip(
    text: String,
    icon: ImageVector,
    active: Boolean,
    enabled: Boolean,
    accent: Color,
    onClick: () -> Unit
) {
    TextButton(
        onClick = onClick,
        enabled = enabled,
        contentPadding = PaddingValues(horizontal = 8.dp),
        colors = ButtonDefaults.textButtonColors(
            contentColor = if (active) accent else Color.White.copy(alpha = 0.88f),
            disabledContentColor = Color.White.copy(alpha = 0.38f)
        )
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                modifier = Modifier.size(16.dp)
            )
            Text(
                text = text,
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1
            )
        }
    }
}

@Composable
private fun UpNextList(
    state: AppUiState,
    vm: PlayerViewModel,
    listState: LazyListState,
    accent: Color,
    reduceMotion: Boolean,
    modifier: Modifier
) {
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val haptic = LocalHapticFeedback.current
    val last = state.queue.lastIndex
    var drag by remember(state.queueVersion) { mutableStateOf<QueueDrag?>(null) }
    val active = drag
    LaunchedEffect(active) {
        if (active == null) return@LaunchedEffect
        while (true) {
            withFrameNanos { }
            val height = listState.layoutInfo.viewportSize.height
            val edge = active.rowHeight.toFloat()
            val up = (1f - active.pointerY / edge).coerceIn(0f, 1f)
            val down = (1f - (height - active.pointerY) / edge).coerceIn(0f, 1f)
            if (up != down) active.scroll += listState.scrollBy((down - up) * edge * 0.16f)
        }
    }
    Box(modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp))) {
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize().pointerInput(state.queueVersion, rtl) {
                if (last < 1) return@pointerInput
                val end = UpNextEndPadding.toPx()
                val handle = QueueHandleSize.toPx()
                val longPressMs = 350L
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    val x = if (rtl) down.position.x else size.width - down.position.x
                    val onHandle = x >= end && x <= end + handle
                    val info = listState.layoutInfo
                    val y = down.position.y + info.viewportStartOffset
                    val item = info.visibleItemsInfo.firstOrNull { y >= it.offset && y < it.offset + it.size }
                        ?: return@awaitEachGesture
                    if (item.index !in 0..last) return@awaitEachGesture

                    val moving = QueueDrag(item.index, down.position.y, item.offset - info.viewportStartOffset, item.size)
                    if (onHandle) {
                        down.consume()
                    } else {
                        // Long-press anywhere on the row (350ms) to reorder without blocking tap or scroll.
                        val cancelledBeforeLongPress = withTimeoutOrNull(longPressMs) {
                            while (true) {
                                val change = awaitPointerEvent(PointerEventPass.Initial).changes
                                    .firstOrNull { it.id == down.id } ?: return@withTimeoutOrNull true
                                if (!change.pressed || change.isConsumed) return@withTimeoutOrNull true
                                if (abs(change.position.y - moving.startY) >= viewConfiguration.touchSlop ||
                                    abs(change.position.x - down.position.x) >= viewConfiguration.touchSlop
                                ) {
                                    return@withTimeoutOrNull true
                                }
                                moving.pointerY = change.position.y
                            }
                        }
                        if (cancelledBeforeLongPress == true) return@awaitEachGesture
                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                        drag = moving
                    }
                    try {
                        while (true) {
                            val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
                                ?: break
                            if (!change.pressed) {
                                if (drag != null && !change.isConsumed) vm.moveQueueTrack(item.index, moving.target(last))
                                change.consume()
                                break
                            }
                            if (change.isConsumed) break
                            moving.pointerY = change.position.y
                            if (drag == null && abs(moving.pointerY - moving.startY) >= viewConfiguration.touchSlop) {
                                drag = moving
                            }
                            change.consume()
                        }
                    } finally {
                        drag = null
                    }
                }
            },
            contentPadding = PaddingValues(top = 2.dp, bottom = 12.dp)
        ) {
            itemsIndexed(state.queue) { idx, item ->
                val target = active?.target(last)
                val shift = when {
                    active == null || target == null -> 0f
                    idx > active.from && idx <= target -> -active.rowHeight.toFloat()
                    idx < active.from && idx >= target -> active.rowHeight.toFloat()
                    else -> 0f
                }
                val offset by animateFloatAsState(
                    shift,
                    if (reduceMotion || active == null) snap() else tween(140),
                    label = "Queue row offset"
                )
                QueueTrackRow(
                    track = item,
                    isCurrent = idx == state.queueIndex,
                    isPlaying = state.isPlaying,
                    accent = accent,
                    modifier = Modifier.graphicsLayer {
                        translationY = offset
                        alpha = if (active?.from == idx) 0.25f else 1f
                    },
                    trailingHandle = { QueueDragGrip(idx, last, vm::moveQueueTrack) },
                    onClick = { vm.playQueue(state.queue, idx) }
                )
            }
            if (state.loadingRecommendations) item {
                LinearProgressIndicator(
                    color = accent,
                    trackColor = Color.White.copy(alpha = 0.12f),
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp)
                )
                Text(
                    "Đang tìm bài tiếp theo…",
                    color = Color.White.copy(alpha = 0.72f),
                    fontSize = 12.sp,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp)
                )
            }
        }
        if (active != null) {
            QueueTrackRow(
                track = state.queue[active.from],
                isCurrent = active.from == state.queueIndex,
                isPlaying = state.isPlaying,
                accent = accent,
                modifier = Modifier.offset { IntOffset(0, (active.rowTop + active.pointerY - active.startY).roundToInt()) }
                    .padding(horizontal = 4.dp)
                    .shadow(8.dp, RoundedCornerShape(8.dp))
                    .background(Color(0xFF272932), RoundedCornerShape(8.dp))
                    .clearAndSetSemantics {},
                trailingHandle = {
                    Box(Modifier.size(QueueHandleSize), contentAlignment = Alignment.Center) {
                        Icon(Icons.Rounded.DragHandle, contentDescription = null, tint = Color.White, modifier = Modifier.size(22.dp))
                    }
                }
            )
        }
    }
}

@Composable
private fun QueueTrackRow(
    track: TrackItem,
    isCurrent: Boolean,
    isPlaying: Boolean,
    accent: Color,
    modifier: Modifier = Modifier,
    trailingHandle: @Composable () -> Unit,
    onClick: (() -> Unit)? = null
) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = UpNextRowHeight)
            .clip(RoundedCornerShape(8.dp))
            .background(if (isCurrent) Color.White.copy(alpha = 0.11f) else Color.Transparent)
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(start = 16.dp, end = UpNextEndPadding, top = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Box(
            modifier = Modifier
                .size(44.dp)
                .clip(RoundedCornerShape(6.dp))
                .background(Color(0xFF20222A)),
            contentAlignment = Alignment.Center
        ) {
            AsyncImage(
                model = YtmEngine.upscaleThumb(track.thumb, 160),
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
            if (isCurrent) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Color.Black.copy(alpha = 0.45f)),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = if (isPlaying) Icons.Rounded.GraphicEq else Icons.Rounded.PlayArrow,
                        contentDescription = null,
                        tint = Color.White,
                        modifier = Modifier.size(22.dp)
                    )
                }
            }
        }
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = track.title,
                color = if (isCurrent) accent else Color.White,
                fontSize = 14.sp,
                lineHeight = 18.sp,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Spacer(Modifier.height(1.dp))
            val subtitle = buildString {
                append(track.artist)
                if (track.effectiveDurationSec > 0) {
                    append(" · ")
                    append(fmtMs(track.effectiveDurationSec * 1000L))
                }
            }
            Text(
                text = subtitle,
                color = Color.White.copy(alpha = 0.64f),
                fontSize = 12.sp,
                lineHeight = 16.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        Spacer(Modifier.width(4.dp))
        trailingHandle()
    }
}

@Composable
private fun FeatureChip(text: String, active: Boolean, accent: Color, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(50),
        color = if (active) accent.copy(alpha = 0.30f) else Color.White.copy(alpha = 0.12f),
        modifier = Modifier.clip(RoundedCornerShape(50)).clickable(onClick = onClick)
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

@Composable
internal fun PlayerPlayPause(state: AppUiState, background: Color, foreground: Color, onClick: () -> Unit) {
    Box(
        modifier = Modifier.size(66.dp)
            .clip(CircleShape)
            .background(background)
            .clickable(role = androidx.compose.ui.semantics.Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        if (state.isResolving || state.isBuffering) {
            CircularProgressIndicator(color = foreground, strokeWidth = 3.dp, modifier = Modifier.size(28.dp))
        } else {
            Icon(
                imageVector = if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                contentDescription = if (state.isPlaying) "Tạm dừng" else "Phát",
                tint = foreground,
                modifier = Modifier.size(36.dp)
            )
        }
    }
}

package com.ytmrs.lossless.ui

import android.os.Build
import androidx.compose.animation.core.*
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.interaction.DragInteraction
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.scale
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.ytmrs.lossless.data.AppSettings
import com.ytmrs.lossless.data.LyricLine
import com.ytmrs.lossless.data.LyricWord
import com.ytmrs.lossless.data.LyricsResponse
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun KaraokeLyricsView(
    lyrics: LyricsResponse,
    positionMs: Long,
    durationMs: Long,
    isPlaying: Boolean,
    playbackSpeed: Float,
    palette: ArtworkPalette,
    settings: AppSettings,
    translating: Boolean,
    onSeekMs: (Long) -> Unit,
    onUpdateSettings: ((AppSettings) -> AppSettings) -> Unit,
    modifier: Modifier = Modifier
) {
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var userScrolledAway by remember { mutableStateOf(false) }

    // Drift-free 60-120fps Choreographer clock (continuous loop, phase-locked to ExoPlayer)
    var smoothPosMs by remember { mutableLongStateOf(positionMs) }
    val latestPositionMs by rememberUpdatedState(positionMs)
    val latestDurationMs by rememberUpdatedState(durationMs)

    LaunchedEffect(positionMs) {
        if (!isPlaying || abs(positionMs - smoothPosMs) > 260L) {
            smoothPosMs = positionMs
        }
    }

    LaunchedEffect(isPlaying, playbackSpeed) {
        if (!isPlaying) {
            smoothPosMs = latestPositionMs
            return@LaunchedEffect
        }
        smoothPosMs = latestPositionMs
        var lastFrameNano = 0L
        while (true) {
            withFrameNanos { frameNano ->
                if (lastFrameNano == 0L) {
                    lastFrameNano = frameNano
                    return@withFrameNanos
                }
                val dtMs = ((frameNano - lastFrameNano) / 1_000_000.0) * playbackSpeed
                lastFrameNano = frameNano
                if (dtMs <= 0.0 || dtMs > 250.0) return@withFrameNanos

                val target = latestPositionMs
                val dur = latestDurationMs
                var next = smoothPosMs.toDouble() + dtMs
                val drift = target.toDouble() - next
                if (abs(drift) > 260.0) {
                    next = target.toDouble()
                } else {
                    next += drift * 0.08
                }
                val rounded = next.toLong().coerceAtLeast(0L)
                smoothPosMs = if (dur > 0L) rounded.coerceAtMost(dur) else rounded
            }
        }
    }

    // PC Better Lyrics lookahead: +150ms for word-synced, +115ms for line-synced
    val lookaheadMs = if (lyrics.isWordSynced) 150L else 115L
    val currentEffectivePosMs = { smoothPosMs + settings.lyricsOffsetMs + lookaheadMs }

    // Recompose parent list ONLY when activeIdx switches lines (zero 120fps list recomposition)
    val activeIdx by remember(lyrics.lines, settings.lyricsOffsetMs, lookaheadMs) {
        derivedStateOf {
            if (lyrics.lines.isEmpty()) -1
            else {
                val eff = smoothPosMs + settings.lyricsOffsetMs + lookaheadMs
                lyrics.lines.indexOfLast { it.startMs <= eff }
            }
        }
    }

    // Detect only genuine user touch drags (never programmatic scroll)
    LaunchedEffect(listState.interactionSource) {
        listState.interactionSource.interactions.collect { interaction ->
            if (interaction is DragInteraction.Start) {
                userScrolledAway = true
            }
        }
    }

    LaunchedEffect(userScrolledAway) {
        if (userScrolledAway) {
            delay(8000L)
            userScrolledAway = false
        }
    }

    // Butter-smooth eased pixel scroll so line changes never stutter or snap
    LaunchedEffect(activeIdx, userScrolledAway) {
        if (activeIdx >= 0 && !userScrolledAway) {
            runCatching {
                val layoutInfo = listState.layoutInfo
                val targetTop = (layoutInfo.viewportSize.height * 0.24f).toInt().coerceAtLeast(120)
                val visible = layoutInfo.visibleItemsInfo.firstOrNull { it.index == activeIdx }
                if (visible != null) {
                    val delta = (visible.offset - targetTop).toFloat()
                    if (abs(delta) > 3f) {
                        listState.animateScrollBy(
                            value = delta,
                            animationSpec = tween(
                                durationMillis = 480,
                                easing = CubicBezierEasing(0.22f, 1f, 0.36f, 1f)
                            )
                        )
                    }
                } else {
                    listState.animateScrollToItem(
                        index = activeIdx,
                        scrollOffset = -targetTop
                    )
                }
            }
        }
    }

    Column(modifier = modifier.fillMaxSize()) {
        // Header row: provider + single-line recenter pill
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Row(
                modifier = Modifier.weight(1f),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = lyrics.source?.let { "Lời bài hát · $it" } ?: "Lời bài hát",
                    color = Color.White,
                    fontSize = 15.5.sp,
                    fontWeight = FontWeight.Bold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                if (translating) {
                    CircularProgressIndicator(color = palette.primary, strokeWidth = 2.dp, modifier = Modifier.size(14.dp))
                }
            }
            if (userScrolledAway && activeIdx >= 0) {
                Spacer(Modifier.width(8.dp))
                Surface(
                    shape = RoundedCornerShape(50),
                    color = palette.primary.copy(alpha = 0.28f),
                    modifier = Modifier.clickable {
                        userScrolledAway = false
                        scope.launch {
                            val layoutInfo = listState.layoutInfo
                            val targetTop = (layoutInfo.viewportSize.height * 0.24f).toInt().coerceAtLeast(120)
                            val visible = layoutInfo.visibleItemsInfo.firstOrNull { it.index == activeIdx }
                            if (visible != null) {
                                listState.animateScrollBy(
                                    value = (visible.offset - targetTop).toFloat(),
                                    animationSpec = tween(420, easing = CubicBezierEasing(0.22f, 1f, 0.36f, 1f))
                                )
                            } else {
                                listState.animateScrollToItem(activeIdx, -targetTop)
                            }
                        }
                    }
                ) {
                    Text(
                        text = "Đồng bộ lại",
                        color = Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        softWrap = false,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                    )
                }
            }
        }

        // Top & bottom vertical edge fade mask matching PC Better Lyrics edge_fade
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)
                .drawWithContent {
                    drawContent()
                    drawRect(
                        brush = Brush.verticalGradient(
                            0f to Color.Transparent,
                            0.09f to Color.Black,
                            0.88f to Color.Black,
                            1f to Color.Transparent
                        ),
                        blendMode = BlendMode.DstIn
                    )
                }
        ) {
            when {
                lyrics.lines.isNotEmpty() -> {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(top = 44.dp, bottom = 72.dp),
                        verticalArrangement = Arrangement.spacedBy(20.dp)
                    ) {
                        itemsIndexed(
                            items = lyrics.lines,
                            key = { idx, line -> "${idx}_${line.startMs}" }
                        ) { idx, line ->
                            if (line.instrumental) {
                                val isActiveGap = idx == activeIdx
                                if (isActiveGap) {
                                    InstrumentalDotsBar(
                                        startMs = line.startMs,
                                        endMs = line.endMs,
                                        posProvider = currentEffectivePosMs,
                                        glow = palette.glow
                                    )
                                } else {
                                    Spacer(Modifier.height(10.dp))
                                }
                            } else {
                                val isActive = idx == activeIdx
                                val isPrevLine = idx == activeIdx - 1
                                val dist = if (activeIdx < 0) idx else abs(idx - activeIdx)

                                // PC soften_neighbors distance ladder (clear when user scrolls manually)
                                val targetAlpha = when {
                                    isActive -> 1f
                                    userScrolledAway -> 0.80f
                                    !settings.lyricsDimDistant -> 0.60f
                                    dist == 1 -> 0.62f
                                    dist == 2 -> 0.40f
                                    else -> 0.22f
                                }
                                // Keep active & adjacent line crisp without per-frame RenderEffect blur thrashing
                                val staticBlurDp = when {
                                    isActive || userScrolledAway || !settings.lyricsBlurDistant || dist <= 1 -> 0f
                                    dist == 2 -> 1.5f
                                    else -> 2.4f
                                }

                                val lineEase = remember { CubicBezierEasing(0.22f, 1f, 0.36f, 1f) }
                                val animAlpha by animateFloatAsState(
                                    targetValue = targetAlpha,
                                    animationSpec = tween(260, easing = lineEase),
                                    label = "lAlpha"
                                )
                                val animScale by animateFloatAsState(
                                    targetValue = if (isActive) 1.0f else 0.90f,
                                    animationSpec = tween(260, easing = lineEase),
                                    label = "lScale"
                                )

                                val textAlign = if (settings.lyricsCentered) TextAlign.Center else TextAlign.Start
                                val colAlign = if (settings.lyricsCentered) Alignment.CenterHorizontally else Alignment.Start
                                val flowArrangement = if (settings.lyricsCentered) Arrangement.Center else Arrangement.Start
                                val scaleOrigin = remember(settings.lyricsCentered) {
                                    if (settings.lyricsCentered) TransformOrigin(0.5f, 0.5f) else TransformOrigin(0f, 0.5f)
                                }

                                val lineModifier = Modifier
                                    .fillMaxWidth()
                                    .graphicsLayer {
                                        alpha = animAlpha
                                        scaleX = animScale
                                        scaleY = animScale
                                        transformOrigin = scaleOrigin
                                    }
                                    .let { mod ->
                                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && staticBlurDp > 0.2f) {
                                            mod.blur(staticBlurDp.dp)
                                        } else mod
                                    }
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable {
                                        userScrolledAway = false
                                        onSeekMs(line.startMs)
                                    }
                                    .padding(vertical = 4.dp, horizontal = 4.dp)

                                Column(
                                    horizontalAlignment = colAlign,
                                    modifier = lineModifier
                                ) {
                                    if (isActive || isPrevLine) {
                                        ActiveKaraokeWordsRow(
                                            line = line,
                                            posProvider = currentEffectivePosMs,
                                            isActive = isActive,
                                            palette = palette,
                                            settings = settings,
                                            arrangement = flowArrangement
                                        )
                                    } else {
                                        val pastOrUpcomingAlpha = if (activeIdx > idx) 0.50f else 0.62f
                                        InactiveKaraokeWordsRow(
                                            line = line,
                                            mainAlpha = pastOrUpcomingAlpha,
                                            settings = settings,
                                            arrangement = flowArrangement
                                        )
                                    }

                                    if (!line.translation.isNullOrBlank()) {
                                        Spacer(Modifier.height(4.dp))
                                        Text(
                                            text = line.translation,
                                            color = if (isActive) palette.glow.copy(alpha = 0.9f) else Color.White.copy(alpha = 0.60f),
                                            fontSize = (13.5f * settings.lyricsTextScale).sp,
                                            fontWeight = FontWeight.Medium,
                                            textAlign = textAlign,
                                            modifier = Modifier.fillMaxWidth()
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                !lyrics.plain.isNullOrBlank() -> {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(top = 24.dp, bottom = 52.dp)
                    ) {
                        item {
                            Text(
                                text = lyrics.plain,
                                color = Color.White.copy(alpha = 0.9f),
                                fontSize = (17f * settings.lyricsTextScale).sp,
                                lineHeight = (28f * settings.lyricsTextScale).sp,
                                textAlign = if (settings.lyricsCentered) TextAlign.Center else TextAlign.Start,
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                    }
                }

                else -> {
                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(
                            text = "Chưa có lời cho bài hát này",
                            color = AppColors.TextSecondary,
                            fontSize = 15.sp
                        )
                    }
                }
            }
        }

        // Inline PC-style quick controls (Translate, Glow, Blur, Sync Offset)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            val nextLang = when (settings.lyricsTranslateLang) {
                "off" -> "vi"
                "vi" -> "en"
                else -> "off"
            }
            val langLabel = when (settings.lyricsTranslateLang) {
                "vi" -> "Dịch: Việt"
                "en" -> "Dịch: EN"
                else -> "Dịch"
            }
            QuickLyricsPill(langLabel, settings.lyricsTranslateLang != "off", palette.primary) {
                onUpdateSettings { it.copy(lyricsTranslateLang = nextLang) }
            }

            QuickLyricsPill("Glow", settings.lyricsGlow, palette.primary) {
                onUpdateSettings { it.copy(lyricsGlow = !it.lyricsGlow) }
            }

            QuickLyricsPill("Mờ sâu", settings.lyricsBlurDistant, palette.primary) {
                onUpdateSettings { it.copy(lyricsBlurDistant = !it.lyricsBlurDistant) }
            }

            Spacer(Modifier.weight(1f))

            Surface(
                shape = RoundedCornerShape(50),
                color = Color.White.copy(alpha = 0.1f)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(horizontal = 3.dp)
                ) {
                    Text(
                        text = "-",
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .clickable { onUpdateSettings { it.copy(lyricsOffsetMs = (it.lyricsOffsetMs - 200).coerceAtLeast(-2000)) } }
                            .padding(horizontal = 9.dp, vertical = 5.dp)
                    )
                    Text(
                        text = "${String.format(java.util.Locale.US, "%.1f", settings.lyricsOffsetMs / 1000f)}s",
                        color = AppColors.TextSecondary,
                        fontSize = 11.sp
                    )
                    Text(
                        text = "+",
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .clickable { onUpdateSettings { it.copy(lyricsOffsetMs = (it.lyricsOffsetMs + 200).coerceAtMost(2000)) } }
                            .padding(horizontal = 9.dp, vertical = 5.dp)
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ActiveKaraokeWordsRow(
    line: LyricLine,
    posProvider: () -> Long,
    isActive: Boolean,
    palette: ArtworkPalette,
    settings: AppSettings,
    arrangement: Arrangement.Horizontal
) {
    val effectivePosMs = posProvider()
    val allWords: List<LyricWord> = line.words.ifEmpty {
        listOf(LyricWord(startMs = line.startMs, durMs = (line.endMs - line.startMs).coerceAtLeast(1500L), text = line.text))
    }
    val mainWords = remember(allWords) { allWords.filter { !it.isBg }.ifEmpty { allWords } }
    val bgWords = remember(allWords, mainWords) {
        if (mainWords.size < allWords.size) allWords.filter { it.isBg } else emptyList()
    }
    val activeFontSize = (21.5f * settings.lyricsTextScale).sp
    val activeLineHeight = (30f * settings.lyricsTextScale).sp

    // Decay factor once the next line has started (PC fade-out 0.5s)
    val postFade = if (!isActive && effectivePosMs > line.endMs) {
        (1f - ((effectivePosMs - line.endMs).toFloat() / 500f)).coerceIn(0f, 1f)
    } else 1f

    @Composable
    fun RenderWordFlow(wordsToRender: List<LyricWord>, isBgRow: Boolean) {
        val hasExplicitSpaces = wordsToRender.any { it.text.endsWith(" ") || it.text.startsWith(" ") }
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = arrangement
        ) {
            wordsToRender.forEachIndexed { wIdx, word ->
                val rawDur = word.durMs.coerceAtLeast(180L).toFloat()
                val lead = rawDur * 0.10f
                val sweepDur = (rawDur * 1.60f).coerceAtLeast(240f)
                val rawP = (effectivePosMs - (word.startMs - lead)) / sweepDur
                val p = rawP.coerceIn(0f, 1f)

                val activeSinging = settings.lyricsWordWave && isActive && p in 0.02f..0.98f
                val liftWave = if (activeSinging) sin(p * PI.toFloat()) else 0f
                val floatYDp = -3.5f * liftWave
                val popScale = 1.0f + 0.045f * liftWave

                val glowDur = (rawDur * 1.2f).coerceAtLeast(1200f)
                val glowProgress = if (effectivePosMs >= word.startMs) {
                    (1f - ((effectivePosMs - word.startMs) / glowDur)).coerceIn(0f, 1f)
                } else 0f
                val heldBoost = if (rawDur >= 1500f && p > 0f && p < 1f) 0.92f else 0.72f
                val glowAlpha = if (settings.lyricsGlow) glowProgress * heldBoost * postFade else 0f

                val litColor = if (isBgRow) Color.White.copy(alpha = 0.85f) else Color.White
                val midColor = palette.glow.copy(alpha = 0.98f)
                val dimColor = Color.White.copy(alpha = 0.34f)
                val litAfterFade = litColor.copy(alpha = (0.36f + 0.64f * postFade).coerceIn(0.34f, 1f))

                // Use pure Color for unsung / fully-sung states, gradient only during active mid-word wipe
                val isSweeping = isActive && p > 0.01f && p < 0.95f
                val brush = if (isSweeping) {
                    val s0 = (p - 0.10f).coerceIn(0.01f, 0.96f)
                    val s1 = (p + 0.06f).coerceIn(s0 + 0.01f, 0.99f)
                    Brush.horizontalGradient(
                        0f to litColor,
                        s0 to midColor,
                        s1 to dimColor,
                        1f to dimColor
                    )
                } else {
                    null
                }
                val solidColor = when {
                    p <= 0.01f -> dimColor
                    else -> litAfterFade
                }

                val baseStyle = TextStyle(
                    color = solidColor,
                    fontSize = if (isBgRow) (16.5f * settings.lyricsTextScale).sp else activeFontSize,
                    lineHeight = if (isBgRow) (23f * settings.lyricsTextScale).sp else activeLineHeight,
                    fontWeight = when {
                        isBgRow -> FontWeight.Medium
                        settings.lyricsBold -> FontWeight.ExtraBold
                        else -> FontWeight.Bold
                    },
                    shadow = if (glowAlpha > 0.02f) {
                        Shadow(
                            color = palette.glow.copy(alpha = glowAlpha),
                            offset = Offset.Zero,
                            blurRadius = 26f
                        )
                    } else null
                )
                val wordStyle = if (brush != null) baseStyle.copy(brush = brush) else baseStyle
                val shown = if (!hasExplicitSpaces && wIdx < wordsToRender.lastIndex) "${word.text} " else word.text

                Text(
                    text = shown,
                    style = wordStyle,
                    modifier = Modifier.graphicsLayer {
                        translationY = floatYDp.dp.toPx()
                        scaleX = popScale
                        scaleY = popScale
                    }
                )
            }
        }
    }

    RenderWordFlow(mainWords, isBgRow = false)
    if (bgWords.isNotEmpty()) {
        Spacer(Modifier.height(2.dp))
        RenderWordFlow(bgWords, isBgRow = true)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun InactiveKaraokeWordsRow(
    line: LyricLine,
    mainAlpha: Float,
    settings: AppSettings,
    arrangement: Arrangement.Horizontal
) {
    val allWords: List<LyricWord> = remember(line) {
        line.words.ifEmpty {
            listOf(LyricWord(startMs = line.startMs, durMs = (line.endMs - line.startMs).coerceAtLeast(1500L), text = line.text))
        }
    }
    val mainWords = remember(allWords) { allWords.filter { !it.isBg }.ifEmpty { allWords } }
    val bgWords = remember(allWords, mainWords) {
        if (mainWords.size < allWords.size) allWords.filter { it.isBg } else emptyList()
    }
    val mainStyle = TextStyle(
        color = Color.White.copy(alpha = mainAlpha),
        fontSize = (21.5f * settings.lyricsTextScale).sp,
        lineHeight = (30f * settings.lyricsTextScale).sp,
        fontWeight = if (settings.lyricsBold) FontWeight.ExtraBold else FontWeight.Bold
    )
    val bgStyle = TextStyle(
        color = Color.White.copy(alpha = mainAlpha * 0.72f),
        fontSize = (16.5f * settings.lyricsTextScale).sp,
        lineHeight = (23f * settings.lyricsTextScale).sp,
        fontWeight = FontWeight.Medium
    )

    @Composable
    fun RenderStaticFlow(wordsToRender: List<LyricWord>, style: TextStyle) {
        val hasExplicitSpaces = wordsToRender.any { it.text.endsWith(" ") || it.text.startsWith(" ") }
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = arrangement
        ) {
            wordsToRender.forEachIndexed { wIdx, word ->
                val shown = if (!hasExplicitSpaces && wIdx < wordsToRender.lastIndex) "${word.text} " else word.text
                Text(text = shown, style = style)
            }
        }
    }

    RenderStaticFlow(mainWords, mainStyle)
    if (bgWords.isNotEmpty()) {
        Spacer(Modifier.height(2.dp))
        RenderStaticFlow(bgWords, bgStyle)
    }
}

@Composable
private fun InstrumentalDotsBar(
    startMs: Long,
    endMs: Long,
    posProvider: () -> Long,
    glow: Color
) {
    val posMs = posProvider()
    val inf = rememberInfiniteTransition(label = "instDots")
    val pulse by inf.animateFloat(
        initialValue = 0.86f,
        targetValue = 1.18f,
        animationSpec = infiniteRepeatable(
            animation = tween(900, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Reverse
        ),
        label = "instPulse"
    )
    val span = (endMs - startMs).coerceAtLeast(1000L).toFloat()
    val frac = ((posMs - startMs).toFloat() / span).coerceIn(0f, 1f)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically
    ) {
        for (i in 0..2) {
            val segStart = i / 3f
            val localFill = ((frac - segStart) * 3f).coerceIn(0f, 1f)
            val alpha = 0.25f + 0.75f * localFill
            val scale = if (localFill in 0.05f..0.95f) pulse else 1f
            Box(
                modifier = Modifier
                    .size(10.dp)
                    .scale(scale)
                    .clip(CircleShape)
                    .background(glow.copy(alpha = alpha))
            )
        }
    }
}

@Composable
private fun QuickLyricsPill(
    label: String,
    active: Boolean,
    accent: Color,
    onClick: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(50),
        color = if (active) accent.copy(alpha = 0.28f) else Color.White.copy(alpha = 0.1f),
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            color = Color.White,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp)
        )
    }
}

package com.ytmrs.lossless.ui

import android.os.Build
import androidx.compose.animation.core.*
import androidx.compose.foundation.BorderStroke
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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.Tune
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
import com.ytmrs.lossless.data.LyricSourceId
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
    modifier: Modifier = Modifier,
    availableLyrics: List<LyricsResponse> = emptyList(),
    onSelectLyricsSource: (LyricSourceId) -> Unit = {},
    onOpenLyricsSettings: () -> Unit = {}
) {
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var userScrolledAway by remember { mutableStateOf(false) }
    var showSourcePicker by remember { mutableStateOf(false) }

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
                Surface(
                    shape = RoundedCornerShape(50),
                    color = Color.White.copy(alpha = 0.08f),
                    border = BorderStroke(1.dp, Color.White.copy(alpha = 0.12f)),
                    modifier = Modifier.clip(RoundedCornerShape(50)).clickable { showSourcePicker = true }
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 11.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Text(
                            text = lyrics.source ?: "Nguồn lời bài hát",
                            color = Color.White,
                            fontSize = 12.5.sp,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false)
                        )
                        if (availableLyrics.size > 1) {
                            Text(
                                text = "(${availableLyrics.size})",
                                color = palette.glow,
                                fontSize = 11.5.sp,
                                fontWeight = FontWeight.Bold
                            )
                        }
                        Icon(
                            imageVector = Icons.Rounded.KeyboardArrowDown,
                            contentDescription = "Chọn nguồn lời bài hát",
                            tint = Color.White.copy(alpha = 0.8f),
                            modifier = Modifier.size(16.dp)
                        )
                    }
                }
                if (translating) {
                    CircularProgressIndicator(color = palette.primary, strokeWidth = 2.dp, modifier = Modifier.size(14.dp))
                }
            }
            if (userScrolledAway && activeIdx >= 0) {
                Spacer(Modifier.width(8.dp))
                Surface(
                    shape = RoundedCornerShape(50),
                    color = palette.primary.copy(alpha = 0.28f),
                    modifier = Modifier.clip(RoundedCornerShape(50)).clickable {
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
                                val effNow = currentEffectivePosMs()
                                val isJustPast = activeIdx > idx && (effNow - line.endMs) in 0L..500L
                                val focusIdx = if (activeIdx >= 0) activeIdx else 0
                                val dist = abs(idx - focusIdx)

                                // Continuous deep-blur & opacity ladder matching iOS KaraokeLyricsView across gaps
                                val targetAlpha = when {
                                    isActive -> 1f
                                    isJustPast -> 0.65f
                                    userScrolledAway -> 0.80f
                                    !settings.lyricsDimDistant -> 0.78f
                                    dist == 0 -> 0.78f
                                    dist == 1 -> 0.72f
                                    dist == 2 -> 0.56f
                                    dist == 3 -> 0.42f
                                    dist == 4 -> 0.30f
                                    else -> 0.22f
                                }
                                val staticBlurDp = when {
                                    isActive || isJustPast || userScrolledAway || !settings.lyricsBlurDistant || dist <= 1 -> 0f
                                    else -> ((dist - 1) * 0.9f).coerceAtMost(3.2f)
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
                    val plainLines = remember(lyrics.plain) { lyrics.plain.lines() }
                    val plainTrLines = remember(lyrics.plainTranslation) { lyrics.plainTranslation?.lines().orEmpty() }
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(top = 24.dp, bottom = 52.dp),
                        verticalArrangement = Arrangement.spacedBy(18.dp)
                    ) {
                        itemsIndexed(plainLines) { idx, rawLine ->
                            val trLine = plainTrLines.getOrNull(idx)?.takeIf { it.isNotBlank() }
                            Column(modifier = Modifier.fillMaxWidth()) {
                                Text(
                                    text = rawLine,
                                    color = Color.White.copy(alpha = 0.92f),
                                    fontSize = (17f * settings.lyricsTextScale).sp,
                                    lineHeight = (26f * settings.lyricsTextScale).sp,
                                    textAlign = if (settings.lyricsCentered) TextAlign.Center else TextAlign.Start,
                                    modifier = Modifier.fillMaxWidth()
                                )
                                if (trLine != null) {
                                    Spacer(Modifier.height(2.dp))
                                    Text(
                                        text = trLine,
                                        color = palette.glow.copy(alpha = 0.88f),
                                        fontSize = (13.5f * settings.lyricsTextScale).sp,
                                        fontWeight = FontWeight.Medium,
                                        textAlign = if (settings.lyricsCentered) TextAlign.Center else TextAlign.Start,
                                        modifier = Modifier.fillMaxWidth()
                                    )
                                }
                            }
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

    if (showSourcePicker) {
        AlertDialog(
            onDismissRequest = { showSourcePicker = false },
            containerColor = Color(0xFF14161F),
            titleContentColor = Color.White,
            textContentColor = Color.White,
            shape = RoundedCornerShape(20.dp),
            title = {
                Text("Nguồn lời bài hát", color = Color.White, fontWeight = FontWeight.Bold)
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (availableLyrics.isEmpty()) {
                        Text(
                            text = "Chưa có nguồn lời bài hát khả dụng cho bài này.",
                            color = AppColors.TextSecondary,
                            fontSize = 13.sp
                        )
                    } else {
                        availableLyrics.forEach { cand ->
                            val sid = cand.sourceId
                            val selected = (sid != null && sid == lyrics.sourceId) ||
                                (sid == null && cand.source == lyrics.source)
                            val syncTag = when {
                                cand.isWordSynced -> "Theo từ"
                                cand.lines.any { !it.instrumental && it.startMs > 0L } -> "Theo dòng"
                                else -> "Văn bản"
                            }
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = if (selected) palette.primary.copy(alpha = 0.18f) else Color.White.copy(alpha = 0.06f),
                                border = BorderStroke(
                                    1.dp,
                                    if (selected) palette.primary.copy(alpha = 0.55f) else Color.White.copy(alpha = 0.08f)
                                ),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clickable {
                                        if (sid != null) onSelectLyricsSource(sid)
                                        showSourcePicker = false
                                    }
                            ) {
                                Row(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(
                                            text = cand.source ?: sid?.label ?: "Nguồn lời",
                                            color = Color.White,
                                            fontSize = 14.sp,
                                            fontWeight = FontWeight.SemiBold
                                        )
                                        Text(
                                            text = syncTag,
                                            color = AppColors.TextSecondary,
                                            fontSize = 12.sp
                                        )
                                    }
                                    if (selected) {
                                        Icon(
                                            imageVector = Icons.Rounded.CheckCircle,
                                            contentDescription = null,
                                            tint = palette.primary,
                                            modifier = Modifier.size(20.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                    Surface(
                        shape = RoundedCornerShape(14.dp),
                        color = Color.White.copy(alpha = 0.06f),
                        border = BorderStroke(1.dp, Color.White.copy(alpha = 0.08f)),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp)).clickable {
                                showSourcePicker = false
                                onOpenLyricsSettings()
                            }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Icon(Icons.Rounded.Tune, contentDescription = null, tint = palette.glow, modifier = Modifier.size(18.dp))
                            Text(
                                text = "Sắp xếp & bật/tắt nguồn lời bài hát",
                                color = Color.White,
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Medium
                            )
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showSourcePicker = false }) {
                    Text("Đóng", color = palette.glow)
                }
            }
        )
    }
}

private fun buildInlineDisplayWords(line: LyricLine): List<Pair<LyricWord, String>> {
    val allWords = line.words.ifEmpty {
        listOf(LyricWord(startMs = line.startMs, durMs = (line.endMs - line.startMs).coerceAtLeast(1500L), text = line.text))
    }
    val mainWords = allWords.filter { !it.isBg }.ifEmpty { allWords }
    val bgWords = if (mainWords.size < allWords.size) allWords.filter { it.isBg } else emptyList()

    val out = ArrayList<Pair<LyricWord, String>>(mainWords.size + bgWords.size)
    val mainHasSpaces = mainWords.any { it.text.endsWith(" ") || it.text.startsWith(" ") }
    val refText = line.text
    var searchCursor = 0
    mainWords.forEachIndexed { idx, w ->
        var needsSpace = false
        if (idx < mainWords.lastIndex) {
            val endsWs = w.text.lastOrNull()?.isWhitespace() == true
            val nextStartsWs = mainWords[idx + 1].text.firstOrNull()?.isWhitespace() == true
            if (!endsWs && !nextStartsWs) {
                val tok = w.text.trim()
                val found = if (tok.isNotEmpty()) refText.indexOf(tok, searchCursor) else -1
                if (found >= 0) {
                    val end = found + tok.length
                    searchCursor = end
                    if (end < refText.length && refText[end].isWhitespace()) {
                        needsSpace = true
                    }
                } else if (!mainHasSpaces) {
                    needsSpace = true
                }
            }
        } else if (bgWords.isNotEmpty() && w.text.lastOrNull()?.isWhitespace() != true) {
            needsSpace = true
        }
        val shown = if (needsSpace) "${w.text} " else w.text
        out.add(w to shown)
    }

    if (bgWords.isNotEmpty()) {
        val bgHasSpaces = bgWords.any { it.text.endsWith(" ") || it.text.startsWith(" ") }
        val alreadyOpen = bgWords.first().text.trimStart().startsWith("(")
        val alreadyClose = bgWords.last().text.trimEnd().endsWith(")")
        bgWords.forEachIndexed { idx, w ->
            var tok = w.text
            if (idx == 0 && !alreadyOpen) tok = "($tok"
            if (idx == bgWords.lastIndex && !alreadyClose) {
                val trimmed = tok.trimEnd()
                val trailing = tok.substring(trimmed.length)
                tok = "$trimmed)$trailing"
            }
            if (!bgHasSpaces && idx < bgWords.lastIndex) {
                tok += " "
            }
            out.add(w to tok)
        }
    }
    return out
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
    val displayWords = remember(line) { buildInlineDisplayWords(line) }
    val activeFontSize = (21.5f * settings.lyricsTextScale).sp
    val activeLineHeight = (30f * settings.lyricsTextScale).sp

    // Decay factor once the next line has started (PC fade-out 0.5s)
    val postFade = if (!isActive && effectivePosMs > line.endMs) {
        (1f - ((effectivePosMs - line.endMs).toFloat() / 500f)).coerceIn(0f, 1f)
    } else 1f

    FlowRow(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = arrangement
    ) {
        displayWords.forEach { (word, shown) ->
            val isBg = word.isBg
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

            val litColor = if (isBg) Color.White.copy(alpha = 0.78f) else Color.White
            val midColor = palette.glow.copy(alpha = if (isBg) 0.84f else 0.98f)
            val dimColor = Color.White.copy(alpha = if (isBg) 0.28f else 0.34f)
            val litAfterFade = litColor.copy(alpha = ((if (isBg) 0.28f else 0.36f) + 0.64f * postFade).coerceIn(0.28f, 1f))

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
                fontSize = if (isBg) (18f * settings.lyricsTextScale).sp else activeFontSize,
                lineHeight = activeLineHeight,
                fontWeight = when {
                    isBg -> FontWeight.Medium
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

            Text(
                text = shown,
                style = wordStyle,
                modifier = Modifier
                    .align(Alignment.CenterVertically)
                    .graphicsLayer {
                        translationY = floatYDp.dp.toPx()
                        scaleX = popScale
                        scaleY = popScale
                    }
            )
        }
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
    val displayWords = remember(line) { buildInlineDisplayWords(line) }
    val activeLineHeight = (30f * settings.lyricsTextScale).sp
    val mainStyle = TextStyle(
        color = Color.White.copy(alpha = mainAlpha),
        fontSize = (21.5f * settings.lyricsTextScale).sp,
        lineHeight = activeLineHeight,
        fontWeight = if (settings.lyricsBold) FontWeight.ExtraBold else FontWeight.Bold
    )
    val bgStyle = TextStyle(
        color = Color.White.copy(alpha = mainAlpha * 0.72f),
        fontSize = (18f * settings.lyricsTextScale).sp,
        lineHeight = activeLineHeight,
        fontWeight = FontWeight.Medium
    )

    FlowRow(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = arrangement
    ) {
        displayWords.forEach { (word, shown) ->
            Text(
                text = shown,
                style = if (word.isBg) bgStyle else mainStyle,
                modifier = Modifier.align(Alignment.CenterVertically)
            )
        }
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
        modifier = Modifier.clip(RoundedCornerShape(50)).clickable(onClick = onClick)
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

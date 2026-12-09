package com.ytmrs.lossless.ui

import androidx.compose.animation.core.*
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.ytmrs.lossless.data.AppSettings
import com.ytmrs.lossless.data.LyricsResponse
import kotlinx.coroutines.launch
import kotlin.math.abs

@Composable
fun KaraokeLyricsView(
    lyrics: LyricsResponse,
    positionMs: Long,
    durationMs: Long,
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

    // Apply user timing offset + 120ms lookahead matching PC karaoke.rs
    val effectivePosMs = positionMs + settings.lyricsOffsetMs + 120L
    val activeIdx = remember(lyrics.lines, effectivePosMs) {
        if (lyrics.lines.isEmpty()) -1
        else lyrics.lines.indexOfLast { it.startMs <= effectivePosMs }
    }

    // Track user manual scrolling so auto-scroll doesn't fight the finger
    LaunchedEffect(listState.isScrollInProgress) {
        if (listState.isScrollInProgress) {
            userScrolledAway = true
        }
    }

    LaunchedEffect(activeIdx, userScrolledAway) {
        if (activeIdx >= 0 && !userScrolledAway) {
            runCatching {
                listState.animateScrollToItem(
                    index = activeIdx,
                    scrollOffset = -180
                )
            }
        }
    }

    // Check if there is an instrumental intro or gap > 4.5s
    val nextStartMs = lyrics.lines.getOrNull(activeIdx + 1)?.startMs
    val currentStartMs = lyrics.lines.getOrNull(activeIdx)?.startMs ?: 0L
    val isInstrumental = lyrics.lines.isNotEmpty() && (
        (activeIdx < 0 && (lyrics.lines.firstOrNull()?.startMs ?: 0L) > 3500L && positionMs > 400L) ||
            (activeIdx >= 0 && nextStartMs != null && (nextStartMs - currentStartMs) > 6500L && (effectivePosMs - currentStartMs) > 4000L && (nextStartMs - effectivePosMs) > 1500L)
        )

    Column(modifier = modifier.fillMaxSize()) {
        // Header row: source label + recenter pill
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = lyrics.source?.let { "Lời bài hát · $it" } ?: "Lời bài hát",
                    color = Color.White,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.Bold
                )
                if (translating) {
                    CircularProgressIndicator(color = palette.primary, strokeWidth = 2.dp, modifier = Modifier.size(14.dp))
                }
            }
            if (userScrolledAway && activeIdx >= 0) {
                Surface(
                    shape = RoundedCornerShape(50),
                    color = palette.primary.copy(alpha = 0.28f),
                    modifier = Modifier.clickable {
                        userScrolledAway = false
                        scope.launch {
                            listState.animateScrollToItem(activeIdx, -180)
                        }
                    }
                ) {
                    Text(
                        text = "Đồng bộ lại",
                        color = Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp)
                    )
                }
            }
        }

        if (isInstrumental) {
            InstrumentalDotsBar(palette.glow)
        }

        Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
            when {
                lyrics.lines.isNotEmpty() -> {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(top = 28.dp, bottom = 52.dp),
                        verticalArrangement = Arrangement.spacedBy(18.dp)
                    ) {
                        itemsIndexed(lyrics.lines) { idx, line ->
                            val isActive = idx == activeIdx
                            val dist = if (activeIdx < 0) idx else abs(idx - activeIdx)
                            val targetAlpha = when {
                                isActive -> 1f
                                !settings.lyricsDimDistant -> 0.58f
                                dist == 1 -> 0.56f
                                dist == 2 -> 0.38f
                                else -> 0.22f
                            }
                            val animAlpha by animateFloatAsState(
                                targetValue = targetAlpha,
                                animationSpec = tween(280),
                                label = "lAlpha"
                            )
                            val animScale by animateFloatAsState(
                                targetValue = if (isActive) 1.0f else 0.93f,
                                animationSpec = spring(stiffness = Spring.StiffnessMediumLow),
                                label = "lScale"
                            )

                            val nextStart = lyrics.lines.getOrNull(idx + 1)?.startMs
                                ?: durationMs.takeIf { it > line.startMs }
                                ?: (line.startMs + 4000L)
                            val lineSpan = (nextStart - line.startMs).coerceAtLeast(600L)
                            val lineProgress = if (isActive) {
                                ((effectivePosMs - line.startMs).toFloat() / lineSpan.toFloat()).coerceIn(0f, 1f)
                            } else {
                                0f
                            }

                            val baseFontSize = (22f * settings.lyricsTextScale).sp
                            val inactiveFontSize = (18.5f * settings.lyricsTextScale).sp
                            val align = if (settings.lyricsCentered) TextAlign.Center else TextAlign.Start

                            val activeBrush = if (isActive) {
                                val edge = (lineProgress + 0.08f).coerceAtMost(1f)
                                Brush.horizontalGradient(
                                    0f to Color.White,
                                    lineProgress.coerceIn(0f, 0.98f) to palette.glow.copy(alpha = 0.98f),
                                    edge.coerceIn(0.01f, 0.99f) to Color.White.copy(alpha = 0.72f),
                                    1f to Color.White.copy(alpha = 0.58f)
                                )
                            } else {
                                null
                            }

                            Column(
                                horizontalAlignment = if (settings.lyricsCentered) Alignment.CenterHorizontally else Alignment.Start,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .scale(animScale)
                                    .alpha(animAlpha)
                                    .clip(RoundedCornerShape(10.dp))
                                    .clickable {
                                        userScrolledAway = false
                                        onSeekMs(line.startMs)
                                    }
                                    .padding(vertical = 4.dp, horizontal = 4.dp)
                            ) {
                                val baseStyle = TextStyle(
                                    color = Color.White,
                                    fontSize = if (isActive) baseFontSize else inactiveFontSize,
                                    lineHeight = if (isActive) (30f * settings.lyricsTextScale).sp else (25f * settings.lyricsTextScale).sp,
                                    fontWeight = when {
                                        isActive && settings.lyricsBold -> FontWeight.ExtraBold
                                        isActive -> FontWeight.Bold
                                        settings.lyricsBold -> FontWeight.SemiBold
                                        else -> FontWeight.Medium
                                    },
                                    textAlign = align,
                                    shadow = if (isActive && settings.lyricsGlow) {
                                        Shadow(
                                            color = palette.glow.copy(alpha = 0.65f),
                                            offset = Offset(0f, 0f),
                                            blurRadius = 24f
                                        )
                                    } else {
                                        null
                                    }
                                )
                                val style = if (activeBrush != null) baseStyle.copy(brush = activeBrush) else baseStyle
                                Text(text = line.text, style = style, modifier = Modifier.fillMaxWidth())
                                if (!line.translation.isNullOrBlank()) {
                                    Spacer(Modifier.height(4.dp))
                                    Text(
                                        text = line.translation,
                                        color = if (isActive) palette.glow else Color.White.copy(alpha = 0.65f),
                                        fontSize = (14f * settings.lyricsTextScale).sp,
                                        fontWeight = FontWeight.Medium,
                                        textAlign = align,
                                        modifier = Modifier.fillMaxWidth()
                                    )
                                }
                            }
                        }
                    }
                }

                !lyrics.plain.isNullOrBlank() -> {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(vertical = 16.dp)
                    ) {
                        item {
                            Text(
                                text = lyrics.plain,
                                color = Color.White.copy(alpha = 0.9f),
                                fontSize = (17f * settings.lyricsTextScale).sp,
                                lineHeight = (27f * settings.lyricsTextScale).sp,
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

        // Inline PC-style quick controls for Lyrics (Translate, Sync Offset, Glow)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(top = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            // Translation language cycle pill
            val nextLang = when (settings.lyricsTranslateLang) {
                "off" -> "vi"
                "vi" -> "en"
                else -> "off"
            }
            val langLabel = when (settings.lyricsTranslateLang) {
                "vi" -> "Dịch: Việt"
                "en" -> "Dịch: EN"
                else -> "Dịch: Tắt"
            }
            QuickLyricsPill(
                label = langLabel,
                active = settings.lyricsTranslateLang != "off",
                accent = palette.primary
            ) {
                onUpdateSettings { it.copy(lyricsTranslateLang = nextLang) }
            }

            // Glow toggle
            QuickLyricsPill(
                label = "Glow",
                active = settings.lyricsGlow,
                accent = palette.primary
            ) {
                onUpdateSettings { it.copy(lyricsGlow = !it.lyricsGlow) }
            }

            Spacer(Modifier.weight(1f))

            // Timing offset stepper (-0.2s / +0.2s)
            Surface(
                shape = RoundedCornerShape(50),
                color = Color.White.copy(alpha = 0.1f)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(horizontal = 4.dp)
                ) {
                    Text(
                        text = "-",
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .clickable { onUpdateSettings { it.copy(lyricsOffsetMs = it.lyricsOffsetMs - 200) } }
                            .padding(horizontal = 10.dp, vertical = 5.dp)
                    )
                    Text(
                        text = "${"%.1f".format(settings.lyricsOffsetMs / 1000f)}s",
                        color = AppColors.TextSecondary,
                        fontSize = 11.5.sp
                    )
                    Text(
                        text = "+",
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .clickable { onUpdateSettings { it.copy(lyricsOffsetMs = it.lyricsOffsetMs + 200) } }
                            .padding(horizontal = 10.dp, vertical = 5.dp)
                    )
                }
            }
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
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
        )
    }
}

@Composable
private fun InstrumentalDotsBar(glow: Color) {
    val inf = rememberInfiniteTransition(label = "dots")
    val p by inf.animateFloat(
        initialValue = 0f,
        targetValue = 3f,
        animationSpec = infiniteRepeatable(
            animation = tween(1500, easing = LinearEasing),
            repeatMode = RepeatMode.Restart
        ),
        label = "dotsPhase"
    )
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically
    ) {
        for (i in 0..2) {
            val d = abs(p - i.toFloat()).coerceIn(0f, 1f)
            val a = 0.3f + 0.7f * (1f - d)
            Box(
                modifier = Modifier
                    .size((8f + 4f * (1f - d)).dp)
                    .clip(CircleShape)
                    .background(glow.copy(alpha = a))
            )
        }
    }
}

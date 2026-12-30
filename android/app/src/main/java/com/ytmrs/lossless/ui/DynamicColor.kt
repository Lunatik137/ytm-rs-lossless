package com.ytmrs.lossless.ui

import android.content.Context
import android.graphics.Bitmap
import android.graphics.drawable.BitmapDrawable
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.palette.graphics.Palette
import coil.imageLoader
import coil.request.ImageRequest
import coil.request.SuccessResult
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.data.ThemePreset
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlin.math.cos
import kotlin.math.sin

data class ArtworkPalette(
    val primary: Color = Color(0xFFFF2A4B),
    val secondary: Color = Color(0xFFFF9A1F),
    val deep: Color = Color(0xFF280D18),
    val glow: Color = Color(0xFFFF526F)
)

fun basePaletteFor(platform: PlatformMode, preset: ThemePreset): ArtworkPalette = when (preset) {
    ThemePreset.KAWARP -> if (platform == PlatformMode.SPOTIFY) {
        basePaletteFor(platform, ThemePreset.SPOTIFY_DARK)
    } else ArtworkPalette(
        primary = Color(0xFFFF2A4B),
        secondary = Color(0xFFFF8F24),
        deep = Color(0xFF2B0A18),
        glow = Color(0xFFFF4F6D)
    )
    ThemePreset.SPOTIFY_DARK -> ArtworkPalette(
        primary = Color(0xFF1DB954),
        secondary = Color(0xFF1ED760),
        deep = Color(0xFF0E2918),
        glow = Color(0xFF3CE677)
    )
    ThemePreset.AMOLED -> ArtworkPalette(
        primary = if (platform == PlatformMode.SPOTIFY) Color(0xFF1DB954) else Color(0xFFFF2A4B),
        secondary = Color(0xFF6B4FE0),
        deep = Color(0xFF000000),
        glow = if (platform == PlatformMode.SPOTIFY) Color(0xFF1DB954) else Color(0xFFFF4D6B)
    )
    ThemePreset.OCEAN -> ArtworkPalette(
        primary = Color(0xFF26A6FF),
        secondary = Color(0xFF6366F1),
        deep = Color(0xFF0A1D33),
        glow = Color(0xFF4CC3FF)
    )
    ThemePreset.SUNSET -> ArtworkPalette(
        primary = Color(0xFFFF6B35),
        secondary = Color(0xFFD9267B),
        deep = Color(0xFF2E120C),
        glow = Color(0xFFFF8C5A)
    )
    ThemePreset.DEFAULT -> if (platform == PlatformMode.SPOTIFY) {
        ArtworkPalette(
            primary = AppColors.SpotifyGreen,
            secondary = Color(0xFF4A32B8),
            deep = Color(0xFF11261B),
            glow = Color(0xFF2CE56B)
        )
    } else {
        ArtworkPalette(
            primary = AppColors.YtmAccent,
            secondary = Color(0xFFD63864),
            deep = Color(0xFF260D14),
            glow = Color(0xFFFF4D6B)
        )
    }
}

suspend fun extractArtworkPalette(context: Context, imageUrl: String?): ArtworkPalette? =
    withContext(Dispatchers.IO) {
        if (imageUrl.isNullOrBlank()) return@withContext null
        runCatching {
            val req = ImageRequest.Builder(context)
                .data(imageUrl)
                .allowHardware(false)
                .size(160)
                .build()
            val result = context.imageLoader.execute(req) as? SuccessResult ?: return@runCatching null
            val bmp: Bitmap = (result.drawable as? BitmapDrawable)?.bitmap ?: return@runCatching null
            val pal = Palette.from(bmp).maximumColorCount(16).generate()

            val rawPrimary = pal.getVibrantColor(
                pal.getLightVibrantColor(
                    pal.getDominantColor(0xFFFF2A4B.toInt())
                )
            )
            val rawSecondary = pal.getMutedColor(
                pal.getDarkVibrantColor(0xFF7D0D6A.toInt())
            )
            val rawDeep = pal.getDarkMutedColor(
                pal.getDarkVibrantColor(0xFF19121B.toInt())
            )

            var primary = Color(rawPrimary)
            // Avoid overly dark or washed-out white accents so text & highlights pop cleanly
            if (primary.luminance() < 0.12f) primary = primary.blendWith(Color(0xFFFF4F6D), 0.45f)
            if (primary.luminance() > 0.85f) primary = primary.blendWith(Color(0xFFB3123F), 0.35f)

            var secondary = Color(rawSecondary)
            if (secondary.luminance() < 0.08f) secondary = primary.blendWith(Color(0xFF6B4FE0), 0.5f)

            val deep = Color(rawDeep).blendWith(Color(0xFF0A0B0F), 0.55f)
            val glow = primary.blendWith(Color.White, 0.25f)
            ArtworkPalette(primary = primary, secondary = secondary, deep = deep, glow = glow)
        }.getOrNull()
    }

private fun Color.blendWith(other: Color, ratio: Float): Color {
    val t = ratio.coerceIn(0f, 1f)
    return Color(
        red = red * (1f - t) + other.red * t,
        green = green * (1f - t) + other.green * t,
        blue = blue * (1f - t) + other.blue * t,
        alpha = 1f
    )
}

@Composable
fun rememberAnimatedPalette(target: ArtworkPalette): ArtworkPalette {
    val spec = tween<Color>(durationMillis = 650, easing = FastOutSlowInEasing)
    val primary by animateColorAsState(target.primary, animationSpec = spec, label = "p")
    val secondary by animateColorAsState(target.secondary, animationSpec = spec, label = "s")
    val deep by animateColorAsState(target.deep, animationSpec = spec, label = "d")
    val glow by animateColorAsState(target.glow, animationSpec = spec, label = "g")
    return ArtworkPalette(primary, secondary, deep, glow)
}

/**
 * 100% opaque dynamic backdrop inspired by ytm-rs PC's Kawarp shader.
 * Renders a drifting multi-orb mesh over a solid opaque base so underlying screens never bleed through.
 */
@Composable
fun KawarpMeshBackground(
    palette: ArtworkPalette,
    animated: Boolean,
    amoled: Boolean,
    modifier: Modifier = Modifier
) {
    val baseColor = if (amoled) Color.Black else Color(0xFF09090E)
    val inf = rememberInfiniteTransition(label = "kawarp")
    val phase by inf.animateFloat(
        initialValue = 0f,
        targetValue = (Math.PI * 2.0).toFloat(),
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 16000, easing = LinearEasing),
            repeatMode = RepeatMode.Restart
        ),
        label = "kawarpPhase"
    )
    val t = if (animated) phase else 0.7f

    Box(modifier = modifier.background(baseColor)) {
        Canvas(modifier = Modifier.fillMaxSize()) {
            val w = size.width
            val h = size.height
            if (w <= 0f || h <= 0f) return@Canvas

            val alphaTop = if (amoled) 0.24f else 0.42f
            val alphaMid = if (amoled) 0.18f else 0.34f
            val alphaLow = if (amoled) 0.14f else 0.28f

            val c1 = Offset(
                x = w * (0.28f + 0.18f * cos(t)),
                y = h * (0.18f + 0.08f * sin(t * 1.2f))
            )
            drawCircle(
                brush = Brush.radialGradient(
                    colors = listOf(palette.primary.copy(alpha = alphaTop), Color.Transparent),
                    center = c1,
                    radius = w * 0.85f
                ),
                radius = w * 0.85f,
                center = c1
            )

            val c2 = Offset(
                x = w * (0.76f + 0.16f * sin(t + 1.4f)),
                y = h * (0.34f + 0.11f * cos(t * 0.9f))
            )
            drawCircle(
                brush = Brush.radialGradient(
                    colors = listOf(palette.secondary.copy(alpha = alphaMid), Color.Transparent),
                    center = c2,
                    radius = w * 0.75f
                ),
                radius = w * 0.75f,
                center = c2
            )

            val c3 = Offset(
                x = w * (0.45f + 0.20f * cos(t * 0.8f + 3.1f)),
                y = h * (0.72f + 0.10f * sin(t * 1.1f))
            )
            drawCircle(
                brush = Brush.radialGradient(
                    colors = listOf(palette.deep.copy(alpha = alphaLow), Color.Transparent),
                    center = c3,
                    radius = w * 0.9f
                ),
                radius = w * 0.9f,
                center = c3
            )
        }
    }
}

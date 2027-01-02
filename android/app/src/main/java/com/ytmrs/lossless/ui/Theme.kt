package com.ytmrs.lossless.ui

import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.luminance
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.data.ThemePreset

object AppColors {
    val YtmBg = Color(0xFF060609)
    val YtmSurface = Color(0xFF14141B)
    val YtmAccent = Color(0xFFFF2A4B)

    val SpotifyBg = Color(0xFF0A0B0E)
    val SpotifySurface = Color(0xFF181A1F)
    val SpotifyTile = Color(0xFF242428)
    val SpotifyGreen = Color(0xFF1DB954)

    val TextPrimary = Color(0xFFF5F5F7)
    val TextSecondary = Color(0xFFA4A8B4)
    val GlassBorder = Color(0x22FFFFFF)
    val SolidChrome = Color(0xFF0B0C10)
}

// Keep small labels legible on tinted cards even with very dark artwork.
internal fun readableTint(source: Color, surface: Color): Color {
    val minLuminance = 4.5f * (surface.luminance() + .05f) - .05f
    if (source.luminance() >= minLuminance) return source
    var lo = 0f
    var hi = 1f
    repeat(8) {
        val mid = (lo + hi) / 2f
        if (lerp(source, Color.White, mid).luminance() < minLuminance) lo = mid else hi = mid
    }
    return lerp(source, Color.White, hi)
}

internal val flowAccent: Color
    @Composable get() {
        val scheme = MaterialTheme.colorScheme
        return androidx.compose.runtime.remember(scheme.primary, scheme.surface) {
            readableTint(lerp(scheme.primary, Color.White, .17f), scheme.surface)
        }
    }

@Composable
fun YtmRsTheme(
    platform: PlatformMode,
    preset: ThemePreset = ThemePreset.KAWARP,
    dynamicPrimary: Color? = null,
    dynamicSecondary: Color? = null,
    content: @Composable () -> Unit
) {
    val isSp = platform == PlatformMode.SPOTIFY
    val base = basePaletteFor(platform, preset)
    val accent = dynamicPrimary ?: base.primary
    val bg = when (preset) {
        ThemePreset.AMOLED -> Color.Black
        ThemePreset.OCEAN -> Color(0xFF07131D)
        ThemePreset.SUNSET -> Color(0xFF170B0E)
        ThemePreset.SPOTIFY_DARK -> Color(0xFF121212)
        ThemePreset.DEFAULT -> Color(0xFF090A0D)
        ThemePreset.KAWARP -> if (isSp) AppColors.SpotifyBg else AppColors.YtmBg
    }
    val surface = when (preset) {
        ThemePreset.AMOLED -> Color(0xFF0C0D10)
        ThemePreset.OCEAN -> Color(0xFF0F2233)
        ThemePreset.SUNSET -> Color(0xFF241317)
        ThemePreset.SPOTIFY_DARK -> Color(0xFF1E1E1E)
        ThemePreset.DEFAULT -> Color(0xFF14161D)
        ThemePreset.KAWARP -> if (isSp) AppColors.SpotifySurface else AppColors.YtmSurface
    }
    val scheme = darkColorScheme(
        primary = accent,
        secondary = dynamicSecondary ?: base.secondary,
        onPrimary = Color.White,
        background = bg,
        surface = surface,
        onBackground = AppColors.TextPrimary,
        onSurface = AppColors.TextPrimary,
        onSurfaceVariant = AppColors.TextSecondary
    )
    MaterialTheme(
        colorScheme = scheme
    ) {
        CompositionLocalProvider(LocalContentColor provides AppColors.TextPrimary) {
            content()
        }
    }
}

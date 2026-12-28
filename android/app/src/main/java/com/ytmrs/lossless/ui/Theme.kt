package com.ytmrs.lossless.ui

import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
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

@Composable
fun YtmRsTheme(
    platform: PlatformMode,
    preset: ThemePreset = ThemePreset.KAWARP,
    dynamicPrimary: Color? = null,
    content: @Composable () -> Unit
) {
    val isSp = platform == PlatformMode.SPOTIFY
    val fallbackAccent = when (preset) {
        ThemePreset.OCEAN -> Color(0xFF38BDF8)
        ThemePreset.SUNSET -> Color(0xFFFF7A59)
        ThemePreset.SPOTIFY_DARK -> AppColors.SpotifyGreen
        ThemePreset.DEFAULT -> Color(0xFFFF5366)
        ThemePreset.AMOLED -> Color(0xFFCEB5FF)
        ThemePreset.KAWARP -> if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    }
    val accent = dynamicPrimary?.let { androidx.compose.ui.graphics.lerp(fallbackAccent, it, 0.45f) } ?: fallbackAccent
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

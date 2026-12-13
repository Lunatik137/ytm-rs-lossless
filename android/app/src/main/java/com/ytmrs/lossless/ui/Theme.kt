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
    val isAmoled = preset == ThemePreset.AMOLED
    val fallbackAccent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    val accent = dynamicPrimary ?: fallbackAccent
    val bg = when {
        isAmoled -> Color.Black
        isSp -> AppColors.SpotifyBg
        else -> AppColors.YtmBg
    }
    val surface = when {
        isAmoled -> Color(0xFF0C0D10)
        isSp -> AppColors.SpotifySurface
        else -> AppColors.YtmSurface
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

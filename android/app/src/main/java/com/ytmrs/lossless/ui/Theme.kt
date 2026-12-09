package com.ytmrs.lossless.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import com.ytmrs.lossless.data.PlatformMode

object AppColors {
    val YtmBg = Color(0xFF09090D)
    val YtmSurface = Color(0xFF15151C)
    val YtmAccent = Color(0xFFFF2A4B)

    val SpotifyBg = Color(0xFF0A0B0D)
    val SpotifySurface = Color(0xFF181A1E)
    val SpotifyGreen = Color(0xFF1DB954)

    val TextPrimary = Color(0xFFF5F5F7)
    val TextSecondary = Color(0xFFA0A4B0)
    val GlassBorder = Color(0x1FFFFFFF)
}

@Composable
fun YtmRsTheme(
    platform: PlatformMode,
    content: @Composable () -> Unit
) {
    val isSp = platform == PlatformMode.SPOTIFY
    val scheme = darkColorScheme(
        primary = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent,
        onPrimary = if (isSp) Color(0xFF07140B) else Color.White,
        background = if (isSp) AppColors.SpotifyBg else AppColors.YtmBg,
        surface = if (isSp) AppColors.SpotifySurface else AppColors.YtmSurface,
        onBackground = AppColors.TextPrimary,
        onSurface = AppColors.TextPrimary,
        onSurfaceVariant = AppColors.TextSecondary
    )
    MaterialTheme(
        colorScheme = scheme,
        content = content
    )
}

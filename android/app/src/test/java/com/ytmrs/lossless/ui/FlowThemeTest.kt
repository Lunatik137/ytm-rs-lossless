package com.ytmrs.lossless.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.data.ThemePreset
import org.junit.Assert.*
import org.junit.Test

class FlowThemeTest {
    @Test fun kawarpUsesTheCurrentSource() {
        assertEquals(AppColors.YtmAccent, basePaletteFor(PlatformMode.YOUTUBE, ThemePreset.KAWARP).primary)
        assertEquals(AppColors.SpotifyGreen, basePaletteFor(PlatformMode.SPOTIFY, ThemePreset.KAWARP).primary)
    }

    @Test fun artworkAndPresetsStayLegibleOnDarkCards() {
        val colors = PlatformMode.entries.flatMap { mode ->
            ThemePreset.entries.flatMap { preset ->
                val palette = basePaletteFor(mode, preset)
                listOf(palette.primary, palette.secondary)
            }
        } + listOf(Color.Black, Color(0xff10132b), Color.Blue, Color.White)
        for (card in listOf(Color.Black, AppColors.YtmSurface, AppColors.SpotifySurface, Color(0xff241317))) {
            for (source in colors) {
                val tint = readableTint(source, card)
                val ratio = (tint.luminance() + .05f) / (card.luminance() + .05f)
                assertTrue("$source on $card, ratio $ratio", ratio >= 4.499f)
            }
        }
    }

    @Test fun preserveLegibleColors() {
        assertEquals(AppColors.SpotifyGreen, readableTint(AppColors.SpotifyGreen, AppColors.SpotifySurface))
    }
}

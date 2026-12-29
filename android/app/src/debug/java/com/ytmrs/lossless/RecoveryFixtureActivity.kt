package com.ytmrs.lossless

import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.viewmodel.compose.viewModel
import com.ytmrs.lossless.player.PlayerViewModel
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout

/**
 * Debug-only offline queue launcher for reproducible AutoMix playback recovery tests.
 * Never included in release builds.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class RecoveryFixtureActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val rawNames = intent.getStringExtra("fixtureNames").orEmpty()
        val tapWavPath = intent.getStringExtra("tapWavPath")
        setContent {
            val vm: PlayerViewModel = viewModel()
            Text("Recovery fixture running")
            LaunchedEffect(rawNames, tapWavPath) {
                if (!tapWavPath.isNullOrBlank()) {
                    com.ytmrs.lossless.player.AutoMixDeckBridge.setDebugOutputTapPath(tapWavPath)
                }
                val selected = rawNames.split("|").filter { it.isNotBlank() }
                val tracks = withTimeout(120_000L) {
                    var found = selected.mapNotNull { name ->
                        vm.ui.value.downloadedTracks.firstOrNull { it.title == name }
                    }
                    while (found.size != selected.size) {
                        delay(100L)
                        found = selected.mapNotNull { name ->
                            vm.ui.value.downloadedTracks.firstOrNull { it.title == name }
                        }
                    }
                    found
                }
                Log.i("RecoveryFixture", "offline queue size=${tracks.size}")
                vm.playQueue(tracks, 0)
            }
        }
    }

    override fun onDestroy() {
        com.ytmrs.lossless.player.AutoMixDeckBridge.setDebugOutputTapPath(null)
        super.onDestroy()
    }
}

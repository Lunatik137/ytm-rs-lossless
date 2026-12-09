package com.ytmrs.lossless

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.lifecycle.viewmodel.compose.viewModel
import com.ytmrs.lossless.data.MainTab
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.ui.*

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val vm: PlayerViewModel = viewModel()
            val state by vm.ui.collectAsState()

            BackHandler(
                enabled = state.activeLogin != null || state.nowPlayingOpen || state.collectionDetail != null
            ) {
                when {
                    state.activeLogin != null -> vm.dismissLogin()
                    state.nowPlayingOpen -> vm.setNowPlayingOpen(false)
                    state.collectionDetail != null -> vm.closeCollection()
                }
            }

            YtmRsTheme(platform = state.platform) {
                val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(
                            Brush.verticalGradient(
                                colors = listOf(
                                    accent.copy(alpha = 0.14f),
                                    MaterialTheme.colorScheme.background,
                                    MaterialTheme.colorScheme.background
                                )
                            )
                        )
                ) {
                    Column(modifier = Modifier.fillMaxSize()) {
                        PlatformTopBar(state, vm)
                        Box(modifier = Modifier.weight(1f)) {
                            val detail = state.collectionDetail
                            if (detail != null) {
                                CollectionDetailScreen(detail, state, vm)
                            } else {
                                when (state.tab) {
                                    MainTab.HOME -> HomeScreen(state, vm)
                                    MainTab.SEARCH -> SearchScreen(state, vm)
                                    MainTab.LIBRARY -> LibraryScreen(state, vm)
                                    MainTab.SETTINGS -> SettingsScreen(state, vm)
                                }
                            }
                        }
                    }

                    // Bottom chrome: floating Mini-Player + Bottom Navigation Bar
                    Column(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .background(Color(0xE60B0C10))
                            .navigationBarsPadding()
                    ) {
                        MiniPlayerBar(state, vm) { vm.setNowPlayingOpen(true) }
                        NavigationBar(containerColor = Color.Transparent) {
                            val tabs = listOf(
                                Triple(MainTab.HOME, "Home", Icons.Rounded.Home),
                                Triple(MainTab.SEARCH, "Search", Icons.Rounded.Search),
                                Triple(MainTab.LIBRARY, "Library", Icons.Rounded.LibraryMusic),
                                Triple(MainTab.SETTINGS, "Settings", Icons.Rounded.Settings)
                            )
                            tabs.forEach { (tab, label, icon) ->
                                NavigationBarItem(
                                    selected = state.tab == tab && state.collectionDetail == null,
                                    onClick = { vm.selectTab(tab) },
                                    icon = { Icon(icon, contentDescription = label) },
                                    label = { Text(label) },
                                    colors = NavigationBarItemDefaults.colors(
                                        selectedIconColor = accent,
                                        selectedTextColor = accent,
                                        unselectedIconColor = AppColors.TextSecondary,
                                        unselectedTextColor = AppColors.TextSecondary,
                                        indicatorColor = accent.copy(alpha = 0.16f)
                                    )
                                )
                            }
                        }
                    }

                    if (state.nowPlayingOpen) {
                        NowPlayingSheet(state, vm) { vm.setNowPlayingOpen(false) }
                    }

                    state.activeLogin?.let { loginPlatform ->
                        LoginSheet(
                            platform = loginPlatform,
                            onGoogleCookie = { vm.onGoogleSignedIn(it) },
                            onSpotifySpDc = { vm.onSpotifySignedIn(it) },
                            onDismiss = { vm.dismissLogin() }
                        )
                    }
                }
            }
        }
    }
}

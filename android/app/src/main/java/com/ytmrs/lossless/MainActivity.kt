package com.ytmrs.lossless

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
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
import com.ytmrs.lossless.data.ThemePreset
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.ui.*

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val vm: PlayerViewModel = viewModel()
            val state by vm.ui.collectAsState()
            val animPalette = rememberAnimatedPalette(state.artworkPalette)
            val isAmoled = state.settings.themePreset == ThemePreset.AMOLED

            BackHandler(
                enabled = state.activeLogin != null ||
                    state.sourceSheetOpen ||
                    state.detailTrack != null ||
                    state.nowPlayingOpen ||
                    state.collectionDetail != null ||
                    (state.tab == MainTab.SETTINGS && state.settingsSection != null)
            ) {
                when {
                    state.activeLogin != null -> vm.dismissLogin()
                    state.sourceSheetOpen -> vm.openSourceSwitcher(false)
                    state.detailTrack != null -> vm.openTrackDetail(null)
                    state.nowPlayingOpen -> vm.setNowPlayingOpen(false)
                    state.collectionDetail != null -> vm.closeCollection()
                    state.tab == MainTab.SETTINGS && state.settingsSection != null -> vm.openSettingsSection(null)
                }
            }

            YtmRsTheme(
                platform = state.platform,
                preset = state.settings.themePreset,
                dynamicPrimary = animPalette.primary
            ) {
                val accent = animPalette.primary
                val solidBottom = if (isAmoled) Color.Black else AppColors.SolidChrome

                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(MaterialTheme.colorScheme.background)
                        .background(
                            Brush.verticalGradient(
                                colors = listOf(
                                    accent.copy(alpha = if (isAmoled) 0.12f else 0.20f),
                                    MaterialTheme.colorScheme.background,
                                    MaterialTheme.colorScheme.background
                                )
                            )
                        )
                ) {
                    Column(modifier = Modifier.fillMaxSize()) {
                        PlatformTopBar(state, vm)
                        Box(modifier = Modifier.weight(1f)) {
                            when (state.tab) {
                                MainTab.HOME -> HomeScreen(state, vm)
                                MainTab.SEARCH -> SearchScreen(state, vm)
                                MainTab.LIBRARY -> LibraryScreen(state, vm)
                                MainTab.SETTINGS -> SettingsScreen(state, vm)
                            }
                            androidx.compose.animation.AnimatedVisibility(
                                visible = state.collectionDetail != null,
                                enter = fadeIn(tween(200)) + slideInVertically(tween(240)) { it / 6 },
                                exit = fadeOut(tween(180)) + slideOutVertically(tween(200)) { it / 6 }
                            ) {
                                state.collectionDetail?.let { detail ->
                                    CollectionDetailScreen(detail, state, vm)
                                }
                            }
                        }
                    }

                    // Bottom chrome: 100% solid opaque bar + Mini-Player
                    Column(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .background(solidBottom)
                            .navigationBarsPadding()
                    ) {
                        MiniPlayerBar(state, vm) { vm.setNowPlayingOpen(true) }
                        NavigationBar(containerColor = solidBottom) {
                            val tabs = listOf(
                                Triple(MainTab.HOME, "Trang chủ", Icons.Rounded.Home),
                                Triple(MainTab.SEARCH, "Tìm kiếm", Icons.Rounded.Search),
                                Triple(MainTab.LIBRARY, "Thư viện", Icons.Rounded.LibraryMusic),
                                Triple(MainTab.SETTINGS, "Cài đặt", Icons.Rounded.Settings)
                            )
                            tabs.forEach { (tab, label, icon) ->
                                NavigationBarItem(
                                    selected = state.tab == tab && state.collectionDetail == null,
                                    onClick = { vm.selectTab(tab) },
                                    icon = { Icon(icon, contentDescription = label) },
                                    label = { Text(label, maxLines = 1) },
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

                    AnimatedVisibility(
                        visible = state.nowPlayingOpen,
                        enter = slideInVertically(tween(260)) { it } + fadeIn(tween(200)),
                        exit = slideOutVertically(tween(240)) { it } + fadeOut(tween(180))
                    ) {
                        NowPlayingSheet(state, vm) { vm.setNowPlayingOpen(false) }
                    }

                    AnimatedVisibility(
                        visible = state.detailTrack != null,
                        enter = slideInVertically(tween(240)) { it / 2 } + fadeIn(tween(180)),
                        exit = slideOutVertically(tween(220)) { it / 2 } + fadeOut(tween(160))
                    ) {
                        state.detailTrack?.let { dt ->
                            TrackDetailSheet(
                                track = dt,
                                state = state,
                                vm = vm,
                                onDismiss = { vm.openTrackDetail(null) }
                            )
                        }
                    }

                    AnimatedVisibility(
                        visible = state.activeLogin != null,
                        enter = slideInVertically(tween(240)) { it / 2 } + fadeIn(tween(180)),
                        exit = slideOutVertically(tween(220)) { it / 2 } + fadeOut(tween(160))
                    ) {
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
}

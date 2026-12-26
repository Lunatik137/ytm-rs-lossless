package com.ytmrs.lossless

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.ytmrs.lossless.update.AppUpdater
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.activity.viewModels
import com.ytmrs.lossless.data.MainTab
import com.ytmrs.lossless.data.PlatformMode
import com.ytmrs.lossless.data.ThemePreset
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.ui.*

class MainActivity : ComponentActivity() {
    companion object {
        const val ACTION_NOW_PLAYING = "com.ytmrs.lossless.action.NOW_PLAYING"
    }

    private val vm: PlayerViewModel by viewModels()

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleMediaTap(intent)
    }

    private fun handleMediaTap(intent: Intent) {
        if (intent.action == ACTION_NOW_PLAYING &&
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0
        ) {
            vm.openFromMediaSession()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) handleMediaTap(intent)
        enableEdgeToEdge()
        setContent {
            val state by vm.ui.collectAsState()
            val screenState = rememberSaveableStateHolder()
            val pendingInstallIntent by vm.pendingInstallConfirmIntent.collectAsState()
            val context = LocalContext.current
            val lifecycleOwner = LocalLifecycleOwner.current
            val focusManager = LocalFocusManager.current
            val keyboardController = LocalSoftwareKeyboardController.current
            val animPalette = rememberAnimatedPalette(state.artworkPalette)
            val isAmoled = state.settings.themePreset == ThemePreset.AMOLED

            DisposableEffect(lifecycleOwner) {
                val obs = LifecycleEventObserver { _, event ->
                    if (event == Lifecycle.Event.ON_RESUME) {
                        vm.onReturnFromInstallPermissionSettings()
                    }
                }
                lifecycleOwner.lifecycle.addObserver(obs)
                onDispose { lifecycleOwner.lifecycle.removeObserver(obs) }
            }

            LaunchedEffect(pendingInstallIntent) {
                val intent = pendingInstallIntent ?: return@LaunchedEffect
                vm.consumePendingInstallConfirmIntent()
                runCatching { context.startActivity(intent) }
            }

            val loginLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.StartActivityForResult()
            ) { result ->
                if (result.resultCode == Activity.RESULT_OK && result.data != null) {
                    val token = result.data?.getStringExtra(LoginActivity.EXTRA_TOKEN).orEmpty()
                    val platName = result.data?.getStringExtra(LoginActivity.EXTRA_PLATFORM)
                    val plat = platName?.let { runCatching { PlatformMode.valueOf(it) }.getOrNull() }
                    if (token.isNotBlank()) {
                        when (plat) {
                            PlatformMode.SPOTIFY -> vm.onSpotifySignedIn(token)
                            else -> vm.onGoogleSignedIn(token)
                        }
                    } else {
                        vm.dismissLogin()
                    }
                } else {
                    vm.dismissLogin()
                }
            }

            LaunchedEffect(state.activeLogin) {
                val target = state.activeLogin ?: return@LaunchedEffect
                loginLauncher.launch(LoginActivity.createIntent(context, target))
            }

            BackHandler(
                enabled = state.activeLogin != null ||
                    state.sourceSheetOpen ||
                    state.detailTrack != null ||
                    state.nowPlayingOpen ||
                    state.downloadsOpen ||
                    state.collectionDetail != null ||
                    (state.tab == MainTab.SETTINGS && state.settingsSection != null)
            ) {
                when {
                    state.activeLogin != null -> vm.dismissLogin()
                    state.sourceSheetOpen -> vm.openSourceSwitcher(false)
                    state.detailTrack != null -> vm.openTrackDetail(null)
                    state.nowPlayingOpen -> vm.setNowPlayingOpen(false)
                    state.downloadsOpen -> vm.closeDownloads()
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
                            if (state.downloadsOpen) {
                                screenState.SaveableStateProvider("downloads") {
                                    DownloadsScreen(state, vm)
                                }
                            } else {
                                screenState.SaveableStateProvider("browse") {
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
                        NavigationBar(modifier = Modifier.height(60.dp), windowInsets = WindowInsets(0, 0, 0, 0), containerColor = solidBottom) {
                            val tabs = listOf(
                                Triple(MainTab.HOME, "Trang chủ", Icons.Rounded.Home),
                                Triple(MainTab.SEARCH, "Tìm kiếm", Icons.Rounded.Search),
                                Triple(MainTab.LIBRARY, "Thư viện", Icons.Rounded.LibraryMusic),
                                Triple(MainTab.SETTINGS, "Cài đặt", Icons.Rounded.Settings)
                            )
                            tabs.forEach { (tab, label, icon) ->
                                NavigationBarItem(
                                    selected = state.tab == tab && state.collectionDetail == null && !state.downloadsOpen,
                                    onClick = {
                                        focusManager.clearFocus(force = true)
                                        keyboardController?.hide()
                                        vm.selectTab(tab)
                                    },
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

                    state.cancelDownloadCandidate?.let { candidate ->
                        CancelDownloadDialog(
                            track = candidate,
                            progress = state.downloadProgress[candidate.id],
                            accent = accent,
                            onKeepDownloading = { vm.dismissCancelDownload() },
                            onConfirmCancel = { vm.confirmCancelDownload() }
                        )
                    }

                    AppUpdateDialog(
                        state = state.updateState,
                        accent = accent,
                        onStartUpdate = { rel -> vm.startUpdateDownload(rel) },
                        onDismiss = { vm.dismissUpdateDialog() },
                        onCancelDownload = { vm.cancelUpdateDownload() },
                        onRetry = { vm.retryUpdate() },
                        onOpenPermissionSettings = {
                            runCatching {
                                context.startActivity(AppUpdater.createInstallPermissionIntent(context))
                            }
                        }
                    )

                    if (!state.nowPlayingOpen && state.statusMessage != null) {
                        Surface(
                            shape = RoundedCornerShape(50),
                            color = Color(0xFF1A2220),
                            tonalElevation = 6.dp,
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .statusBarsPadding()
                                .padding(top = 56.dp, start = 20.dp, end = 20.dp)
                                .clickable { vm.dismissStatusMessage() }
                        ) {
                            Text(
                                text = state.statusMessage.orEmpty(),
                                color = Color.White,
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.Medium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 9.dp)
                            )
                        }
                    }
                }
            }
        }
    }
}

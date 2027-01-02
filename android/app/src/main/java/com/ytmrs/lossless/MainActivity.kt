package com.ytmrs.lossless

import android.app.Activity
import android.content.Intent
import android.graphics.BitmapFactory
import android.os.Bundle
import androidx.core.content.FileProvider
import java.io.File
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
import com.ytmrs.lossless.data.PersonalLibrary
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
        handleSpotubePlaylistIntent(intent)
    }

    private fun handleSpotubePlaylistIntent(intent: Intent?) {
        val uri = intent?.data ?: return
        if (intent.action != Intent.ACTION_VIEW) return
        val name = uri.lastPathSegment.orEmpty()
        if (!name.endsWith(".spotubeplaylist", ignoreCase = true) && intent.type != "application/json") return
        runCatching {
            contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }.getOrNull()?.let { bytes -> vm.importSpotubePlaylistBytes(bytes) }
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
        if (savedInstanceState == null) {
            handleMediaTap(intent)
            handleSpotubePlaylistIntent(intent)
        }
        enableEdgeToEdge(statusBarStyle = androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT))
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

            val pendingExportPlaylist = androidx.compose.runtime.remember { androidx.compose.runtime.mutableStateOf<com.ytmrs.lossless.data.PersonalPlaylist?>(null) }

            val exportPlaylistLauncher = rememberLauncherForActivityResult(
                ActivityResultContracts.CreateDocument("application/json")
            ) { uri ->
                val pl = pendingExportPlaylist.value ?: return@rememberLauncherForActivityResult
                pendingExportPlaylist.value = null
                if (uri != null) {
                    runCatching {
                        context.contentResolver.openOutputStream(uri)?.use { it.write(pl.exportBytes()) }
                        vm.showToast("Đã xuất .spotubeplaylist")
                    }.onFailure { vm.showToast("Xuất thất bại: ${it.message}") }
                }
            }

            val pickCoverLauncher = rememberLauncherForActivityResult(
                ActivityResultContracts.GetContent()
            ) { uri ->
                if (uri != null) {
                    runCatching {
                        val bmp = context.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it) }
                        if (bmp != null) {
                            PersonalLibrary.encodeCoverBitmap(bmp)?.let { vm.setPersonalDraftCoverBase64(it) }
                        }
                    }
                }
            }

            val shareCardPng: (com.ytmrs.lossless.data.PersonalPlaylist, Boolean) -> Unit = { pl, story ->
                runCatching {
                    val png = PersonalLibrary.renderShareCardPng(pl, story)
                    val outFile = File(context.cacheDir, "share-${pl.id}.png").apply { writeBytes(png) }
                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", outFile)
                    val send = Intent(Intent.ACTION_SEND).apply {
                        type = "image/png"
                        putExtra(Intent.EXTRA_STREAM, uri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    context.startActivity(Intent.createChooser(send, "Chia sẻ playlist"))
                }.onFailure { vm.showToast("Không thể tạo thẻ ảnh: ${it.message}") }
            }

            BackHandler(
                enabled = state.activeLogin != null ||
                    state.podcastShorts != null ||
                    state.podcastPlayerOpen ||
                    state.podcastShow != null ||
                    state.openPersonalPlaylistId != null ||
                    state.sourceSheetOpen ||
                    state.detailTrack != null ||
                    state.nowPlayingOpen ||
                    state.downloadsOpen ||
                    state.collectionDetail != null ||
                    (state.tab == MainTab.SETTINGS && state.settingsSection != null)
            ) {
                when {
                    state.activeLogin != null -> vm.dismissLogin()
                    state.podcastShorts != null -> vm.closePodcastShorts()
                    state.podcastPlayerOpen -> vm.setPodcastPlayerOpen(false)
                    state.podcastShow != null -> vm.closePodcastShow()
                    state.openPersonalPlaylistId != null -> vm.closePersonalPlaylist()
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
                dynamicPrimary = animPalette.primary.takeIf { state.settings.dynamicColor },
                dynamicSecondary = animPalette.secondary.takeIf { state.settings.dynamicColor }
            ) {
                val accent = animPalette.primary
                val bottomChromeBg = MaterialTheme.colorScheme.background
                val dynamicBottomPadding = if (state.currentTrack != null || state.podcastActiveEpisode != null) 156.dp else 88.dp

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
                                    DownloadsScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                }
                            } else {
                                screenState.SaveableStateProvider("browse") {
                                    when (state.tab) {
                                        MainTab.HOME -> HomeScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                        MainTab.GENRES -> GenresScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                        MainTab.SEARCH -> SearchScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                        MainTab.LIBRARY -> LibraryScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                        MainTab.SETTINGS -> SettingsScreen(state, vm, bottomPadding = dynamicBottomPadding)
                                    }
                                    androidx.compose.animation.AnimatedVisibility(
                                        visible = state.collectionDetail != null,
                                        enter = fadeIn(tween(200)) + slideInVertically(tween(240)) { it / 6 },
                                        exit = fadeOut(tween(180)) + slideOutVertically(tween(200)) { it / 6 }
                                    ) {
                                        state.collectionDetail?.let { detail ->
                                            CollectionDetailScreen(detail, state, vm, bottomPadding = dynamicBottomPadding)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Bottom chrome: smooth translucent gradient fade behind floating pill Mini-Player + M3 NavigationBar
                    Column(
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .background(
                                Brush.verticalGradient(
                                    colorStops = arrayOf(
                                        0.0f to Color.Transparent,
                                        0.28f to bottomChromeBg.copy(alpha = 0.86f),
                                        0.62f to bottomChromeBg.copy(alpha = 0.96f),
                                        1.0f to bottomChromeBg
                                    )
                                )
                            )
                            .navigationBarsPadding()
                    ) {
                        MiniPlayerBar(state, vm) { vm.setNowPlayingOpen(true) }
                        NavigationBar(
                            modifier = Modifier.height(74.dp),
                            windowInsets = WindowInsets(0, 0, 0, 0),
                            containerColor = Color.Transparent,
                            tonalElevation = 0.dp
                        ) {
                            val tabs = listOf(
                                Triple(MainTab.HOME, "Trang chủ", Icons.Rounded.Home),
                                Triple(MainTab.GENRES, "Thể loại", Icons.Rounded.GridView),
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
                                    icon = { Icon(icon, contentDescription = label, modifier = Modifier.size(22.dp)) },
                                    label = { Text(label, maxLines = 1, fontSize = 10.5.sp) },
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

                    // Spotify Podcast overlays (Ground-up Material 3 + iOS Liquid Glass redesign)
                    state.podcastShow?.let { show ->
                        SpotifyPodcastShowScreen(show, state, vm) { vm.closePodcastShow() }
                    }
                    AnimatedVisibility(
                        visible = state.podcastPlayerOpen && state.podcastActiveEpisode != null,
                        enter = slideInVertically(tween(260)) { it } + fadeIn(tween(200)),
                        exit = slideOutVertically(tween(240)) { it } + fadeOut(tween(180))
                    ) {
                        state.podcastActiveEpisode?.let { ep ->
                            SpotifyPodcastPlayerSheet(ep, state, vm) { vm.setPodcastPlayerOpen(false) }
                        }
                    }
                    state.podcastShorts?.let { shorts ->
                        SpotifyPodcastShortsScreen(shorts, state.podcastShortsIndex, state, vm) { vm.closePodcastShorts() }
                    }

                    // Personal Playlist (.spotubeplaylist) overlays
                    state.openPersonalPlaylistId?.let { pid ->
                        state.personalPlaylists.firstOrNull { it.id == pid }?.let { pl ->
                            PersonalPlaylistScreen(
                                playlist = pl,
                                state = state,
                                vm = vm,
                                onExportFile = { target ->
                                    pendingExportPlaylist.value = target
                                    exportPlaylistLauncher.launch(target.exportFilename())
                                },
                                onShareCardPng = shareCardPng
                            )
                        }
                    }
                    PersonalPlaylistEditorDialog(state, vm) {
                        pickCoverLauncher.launch("image/*")
                    }
                    AddToPersonalPlaylistDialog(state, vm)
                    state.sharePersonalPlaylistId?.let { sid ->
                        state.personalPlaylists.firstOrNull { it.id == sid }?.let { pl ->
                            PlaylistShareDialog(
                                playlist = pl,
                                onDismiss = { vm.closeSharePersonalPlaylist() },
                                onExportFile = { target ->
                                    pendingExportPlaylist.value = target
                                    exportPlaylistLauncher.launch(target.exportFilename())
                                },
                                onShareCard = shareCardPng
                            )
                        }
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

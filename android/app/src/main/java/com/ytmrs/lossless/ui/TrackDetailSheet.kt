package com.ytmrs.lossless.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel

@Composable
fun SourceSwitcherSheet(
    state: AppUiState,
    vm: PlayerViewModel,
    onOpenTrackDetail: () -> Unit,
    onDismiss: () -> Unit
) {
    val track = state.currentTrack ?: return
    val palette = rememberAnimatedPalette(state.artworkPalette)
    val accent = palette.primary
    val bg = if (state.settings.themePreset == ThemePreset.AMOLED) Color.Black else Color(0xFF0E1016)
    val byId = remember(state.availableSources) {
        state.availableSources.associateBy { it.sourceId }
    }
    val traceById = remember(state.resolveTrace) {
        state.resolveTrace.associateBy { it.sourceId }
    }
    val isDownloaded = remember(state.downloadedTracks, track.id) {
        state.downloadedTracks.any { it.id == track.id }
    }

    val isYtmOnly = state.settings.qualityMode == AudioQualityMode.YTM_ONLY
    val pinnedSource = if (isYtmOnly) null else state.settings.pinnedSource
    val isOfflineOverride = state.activeSourceOverride == AudioSourceId.OFFLINE

    LaunchedEffect(track.id) {
        if (!isYtmOnly) {
            vm.probeCurrentTrackSources()
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.78f))
            .clickable(indication = null, interactionSource = remember { MutableInteractionSource() }) { onDismiss() },
        contentAlignment = Alignment.BottomCenter
    ) {
        Surface(
            shape = RoundedCornerShape(topStart = 22.dp, topEnd = 22.dp),
            color = bg,
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.78f)
                .clickable(indication = null, interactionSource = remember { MutableInteractionSource() }) {}
        ) {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding()
                    .padding(horizontal = 18.dp, vertical = 14.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Chuyển nguồn phát", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold)
                        Text(track.title, color = AppColors.TextSecondary, fontSize = 12.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    IconButton(onClick = { vm.probeCurrentTrackSources(force = true) }) {
                        if (state.probingSources) {
                            CircularProgressIndicator(color = accent, strokeWidth = 2.dp, modifier = Modifier.size(18.dp))
                        } else {
                            Icon(Icons.Rounded.Refresh, contentDescription = "Dò lại nguồn", tint = Color.White)
                        }
                    }
                    IconButton(onClick = onDismiss) {
                        Icon(Icons.Rounded.Close, contentDescription = "Đóng", tint = Color.White)
                    }
                }

                Spacer(Modifier.height(10.dp))

                LazyColumn(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    val orderedSources = buildList {
                        add(AudioSourceId.AUTO)
                        add(AudioSourceId.NCT)
                        add(AudioSourceId.QOBUZ_HIRES)
                        add(AudioSourceId.MONOCHROME)
                        add(AudioSourceId.NETEASE)
                        add(AudioSourceId.QQ_MUSIC)
                        add(AudioSourceId.JIOSAAVN)
                        add(AudioSourceId.YOUTUBE)
                        if (isDownloaded) add(AudioSourceId.OFFLINE)
                    }

                    items(orderedSources) { src ->
                        val active = when (src) {
                            AudioSourceId.AUTO -> !isYtmOnly && pinnedSource == null && !isOfflineOverride
                            AudioSourceId.YOUTUBE -> isYtmOnly && !isOfflineOverride
                            AudioSourceId.OFFLINE -> isOfflineOverride || state.activeAudio?.sourceId == AudioSourceId.OFFLINE
                            else -> !isYtmOnly && pinnedSource == src && !isOfflineOverride
                        }
                        val currentlyPlayingThis = state.activeAudio?.sourceId == src
                        val probed = byId[src]
                        val trace = traceById[src]

                        val subtitle = when {
                            src == AudioSourceId.AUTO -> if (!isYtmOnly && pinnedSource == null) {
                                state.activeAudio?.let { "Đang dùng: ${it.sourceLabel} · ${it.qualityBadge()}" }
                                    ?: "Tự động chọn Qobuz 24-bit → Monochrome → NetEase → YTM"
                            } else {
                                "Tự động ưu tiên Qobuz 24-bit → Monochrome → NetEase → YTM"
                            }
                            src == AudioSourceId.YOUTUBE -> buildString {
                                append("Phát trực tiếp từ YouTube Music, bỏ qua toàn bộ nguồn lossless")
                                probed?.let { append(" · ${it.qualityBadge()}") }
                            }
                            probed != null -> buildString {
                                append(probed.qualityBadge())
                                probed.sizeBytes?.let { append(" · ${fmtSizeMb(it)}") }
                                trace?.elapsedMs?.let { append(" · ${it}ms") }
                            }
                            src == AudioSourceId.NCT && !vm.nctConnected -> "Đăng nhập NCT Flow trong Cài đặt → Tài khoản & Nguồn nhạc"
                            state.probingSources && trace == null -> "Đang kiểm tra chất lượng..."
                            trace != null -> trace.outcome
                            else -> "Chạm để chuyển ngay sang nguồn này"
                        }

                        Column {
                            if (src == AudioSourceId.YOUTUBE) {
                                HorizontalDivider(
                                    color = Color.White.copy(alpha = 0.10f),
                                    modifier = Modifier.padding(vertical = 4.dp)
                                )
                            }
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = if (active) accent.copy(alpha = 0.16f) else Color.White.copy(alpha = 0.06f),
                                border = BorderStroke(
                                    1.dp,
                                    if (active) accent.copy(alpha = 0.55f) else Color.White.copy(alpha = 0.08f)
                                ),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(14.dp)).clickable {
                                        vm.switchActiveSource(src)
                                        onDismiss()
                                    }
                            ) {
                                Row(
                                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(modifier = Modifier.weight(1f)) {
                                        Row(
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                                        ) {
                                            Text(src.label, color = Color.White, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold)
                                            if (probed?.lossless == true) {
                                                Surface(
                                                    shape = RoundedCornerShape(6.dp),
                                                    color = accent.copy(alpha = 0.24f)
                                                ) {
                                                    Text(
                                                        text = if (probed.sourceId == AudioSourceId.NCT) probed.bitDepth?.let { "FLAC $it-bit" } ?: "FLAC" else if ((probed.bitDepth ?: 16) >= 24) "HI-RES 24b" else "FLAC",
                                                        color = palette.glow,
                                                        fontSize = 10.sp,
                                                        fontWeight = FontWeight.Bold,
                                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp)
                                                    )
                                                }
                                            }
                                            if (currentlyPlayingThis && !active) {
                                                Surface(
                                                    shape = RoundedCornerShape(6.dp),
                                                    color = Color.White.copy(alpha = 0.12f)
                                                ) {
                                                    Text(
                                                        text = "ĐANG PHÁT",
                                                        color = Color.White.copy(alpha = 0.85f),
                                                        fontSize = 9.5.sp,
                                                        fontWeight = FontWeight.Bold,
                                                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp)
                                                    )
                                                }
                                            }
                                        }
                                        Spacer(Modifier.height(2.dp))
                                        Text(
                                            text = subtitle,
                                            color = if (probed != null || src == AudioSourceId.AUTO || src == AudioSourceId.YOUTUBE) AppColors.TextSecondary else AppColors.TextSecondary.copy(alpha = 0.7f),
                                            fontSize = 12.sp,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    }
                                    if (active) {
                                        Icon(
                                            Icons.Rounded.CheckCircle,
                                            contentDescription = null,
                                            tint = accent,
                                            modifier = Modifier.size(20.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                Spacer(Modifier.height(10.dp))
                Button(
                    onClick = {
                        onDismiss()
                        onOpenTrackDetail()
                    },
                    shape = RoundedCornerShape(50),
                    colors = ButtonDefaults.buttonColors(containerColor = Color.White.copy(alpha = 0.12f)),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Icon(Icons.Rounded.Info, contentDescription = null, tint = Color.White, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Xem chi tiết bài hát & thông số luồng", color = Color.White, fontWeight = FontWeight.SemiBold)
                }
            }
        }
    }
}

private data class PlaylistDestination(
    val id: String,
    val title: String,
    val subtitle: String,
    val cover: String?,
    val save: () -> Unit
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SavePlaylistSheet(
    track: TrackItem,
    state: AppUiState,
    vm: PlayerViewModel,
    accountName: String,
    accountSignedIn: Boolean,
    onDismiss: () -> Unit,
    onCreate: () -> Unit
) {
    val platform = if (track.isSpotify) PlatformMode.SPOTIFY else PlatformMode.YOUTUBE
    val account = when {
        !accountSignedIn -> emptyList()
        track.isSpotify -> state.spotifyLibrary.playlists
        else -> state.ytmLibrary.playlists
    }
    val destinations = account.map { list ->
        val subtitle = list.subtitle.ifBlank { accountName }
        PlaylistDestination(list.id, list.title, subtitle, list.thumb) { vm.addToAccountPlaylist(track, list) }
    } + state.devicePlaylists.filter { it.platform == platform }.map { list ->
        PlaylistDestination(list.id, list.title, "${list.tracks.size} bài · Trên thiết bị", list.thumb) {
            vm.addToDevicePlaylist(track, list.id)
        }
    }
    val byId = destinations.associateBy { it.id }
    val recent = state.recentPlaylistIds.mapNotNull(byId::get).take(6)
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val background = Color(0xFF15161E)
    val muted = Color.White.copy(alpha = 0.66f)
    val save = { list: PlaylistDestination ->
        list.save()
        onDismiss()
    }
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = background,
        contentColor = Color.White,
        shape = RoundedCornerShape(topStart = 24.dp, topEnd = 24.dp)
    ) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            Column(Modifier.heightIn(max = maxHeight * 0.92f)) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, bottom = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        "Lưu bài vào danh sách phát",
                        modifier = Modifier.weight(1f),
                        fontSize = 18.sp,
                        fontWeight = FontWeight.SemiBold
                    )
                    IconButton(onClick = onDismiss) {
                        Icon(Icons.Rounded.Close, contentDescription = "Đóng")
                    }
                }
                HorizontalDivider(color = Color.White.copy(alpha = 0.12f))
                LazyColumn(Modifier.weight(1f, fill = false), contentPadding = PaddingValues(vertical = 8.dp)) {
                    if (recent.isNotEmpty()) item {
                        Text("Gần đây", Modifier.padding(start = 20.dp, top = 8.dp, bottom = 10.dp), fontWeight = FontWeight.SemiBold)
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 20.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp)
                        ) {
                            items(recent) { list ->
                                Column(
                                    Modifier.width(88.dp)
                                        .clip(RoundedCornerShape(8.dp))
                                        .clickable { save(list) }
                                        .padding(bottom = 8.dp)
                                ) {
                                    PlaylistArtwork(list.cover, 88)
                                    Spacer(Modifier.height(6.dp))
                                    Text(list.title, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(list.subtitle, color = muted, fontSize = 11.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                        HorizontalDivider(Modifier.padding(top = 6.dp, bottom = 4.dp), color = Color.White.copy(alpha = 0.12f))
                    }
                    item {
                        Text(
                            "Tất cả danh sách phát",
                            Modifier.padding(horizontal = 20.dp, vertical = 10.dp),
                            fontWeight = FontWeight.SemiBold
                        )
                    }
                    if (destinations.isEmpty()) item {
                        Text("Chưa có danh sách phát", Modifier.padding(horizontal = 20.dp, vertical = 12.dp), color = muted)
                    }
                    items(destinations) { list ->
                        Row(
                            Modifier.fillMaxWidth().clickable { save(list) }.padding(horizontal = 20.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            PlaylistArtwork(list.cover, 44)
                            Spacer(Modifier.width(12.dp))
                            Column(Modifier.weight(1f)) {
                                Text(list.title, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(list.subtitle, color = muted, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }
                HorizontalDivider(color = Color.White.copy(alpha = 0.12f))
                Button(
                    onClick = onCreate,
                    modifier = Modifier.align(Alignment.End).padding(horizontal = 20.dp, vertical = 12.dp),
                    colors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = background)
                ) {
                    Icon(Icons.Rounded.Add, contentDescription = null, modifier = Modifier.size(20.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Danh sách phát mới")
                }
            }
        }
    }
}

@Composable
private fun PlaylistArtwork(cover: String?, size: Int) {
    Box(
        Modifier.size(size.dp).clip(RoundedCornerShape(6.dp)).background(Color(0xFF292B37)),
        contentAlignment = Alignment.Center
    ) {
        Icon(Icons.Rounded.QueueMusic, contentDescription = null, tint = Color.White.copy(alpha = 0.66f))
        if (!cover.isNullOrBlank()) {
            AsyncImage(model = cover, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun TrackDetailSheet(
    track: TrackItem,
    state: AppUiState,
    vm: PlayerViewModel,
    onDismiss: () -> Unit
) {
    val palette = rememberAnimatedPalette(state.artworkPalette)
    val accent = palette.primary
    val bg = if (state.settings.themePreset == ThemePreset.AMOLED) Color.Black else Color(0xFF0A0B10)
    val clipboard = LocalClipboardManager.current
    val isCurrent = state.currentTrack?.id == track.id
    val streamInfo = if (isCurrent) state.activeAudio else null
    val trace = if (isCurrent) state.resolveTrace else emptyList()
    val dlProg = state.downloadProgress[track.id]
    val isDownloaded = remember(state.downloadedTracks, track.id) {
        state.downloadedTracks.any { it.id == track.id }
    }
    var pickingPlaylist by rememberSaveable(track.id) { mutableStateOf(false) }
    var creatingPlaylist by rememberSaveable(track.id) { mutableStateOf(false) }
    var saveOnAccount by rememberSaveable(track.id) { mutableStateOf(true) }
    var accountPlaylistName by rememberSaveable(track.id) { mutableStateOf("") }
    val accountName = if (track.isSpotify) "Spotify" else "YouTube Music"
    val accountSignedIn = if (track.isSpotify) state.spotifySignedIn else state.ytmSignedIn
    val creation = state.accountPlaylistCreation?.takeIf { it.trackId == track.id }
    LaunchedEffect(creation?.completed) {
        if (creation?.completed == true) {
            creatingPlaylist = false
            pickingPlaylist = false
            vm.dismissAccountPlaylistCreation()
        }
    }
    DisposableEffect(track.id) {
        onDispose { vm.dismissAccountPlaylistCreation() }
    }
    if (pickingPlaylist && creatingPlaylist) {
        val saving = creation?.saving == true
        val created = creation?.created
        fun backToPlaylists() {
            if (saving) return
            vm.dismissAccountPlaylistCreation()
            creatingPlaylist = false
        }
        AlertDialog(
            onDismissRequest = ::backToPlaylists,
            containerColor = Color(0xFF14161F),
            titleContentColor = Color.White,
            textContentColor = Color.White,
            shape = RoundedCornerShape(20.dp),
            title = { Text("Danh sách phát mới", color = Color.White, fontWeight = FontWeight.Bold) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    OutlinedTextField(
                        value = created?.title ?: accountPlaylistName,
                        onValueChange = { accountPlaylistName = it },
                        label = { Text("Tên danh sách phát", color = AppColors.TextSecondary) },
                        singleLine = true,
                        enabled = !saving && created == null,
                        colors = OutlinedTextFieldDefaults.colors(
                            focusedTextColor = Color.White,
                            unfocusedTextColor = Color.White,
                            focusedBorderColor = accent,
                            unfocusedBorderColor = Color.White.copy(alpha = 0.22f),
                            cursorColor = accent
                        ),
                        shape = RoundedCornerShape(12.dp),
                        modifier = Modifier.fillMaxWidth()
                    )
                    if (accountSignedIn && created == null) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            FilterChip(
                                selected = saveOnAccount,
                                onClick = { saveOnAccount = true },
                                label = { Text(accountName) },
                                enabled = !saving
                            )
                            Spacer(Modifier.width(8.dp))
                            FilterChip(
                                selected = !saveOnAccount,
                                onClick = { saveOnAccount = false },
                                label = { Text("Trên thiết bị") },
                                enabled = !saving
                            )
                        }
                    }
                    if (saving) LinearProgressIndicator(color = accent, modifier = Modifier.fillMaxWidth())
                    creation?.error?.let { error ->
                        Text(
                            if (created == null) error else "Playlist đã được tạo. Chưa xác nhận thêm bài. $error",
                            color = Color(0xFFFF8A80),
                            fontSize = 12.5.sp
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = (!saveOnAccount || accountSignedIn) && !saving && accountPlaylistName.isNotBlank(),
                    onClick = {
                        if (saveOnAccount) {
                            vm.createAccountPlaylist(track, accountPlaylistName)
                        } else {
                            vm.createDevicePlaylist(track, accountPlaylistName)
                            creatingPlaylist = false
                            pickingPlaylist = false
                        }
                    }
                ) {
                    Text(
                        if (created == null) "Tạo và thêm bài" else "Thử thêm bài lại",
                        color = if ((!saveOnAccount || accountSignedIn) && !saving && accountPlaylistName.isNotBlank()) accent else AppColors.TextSecondary,
                        fontWeight = FontWeight.Bold
                    )
                }
            },
            dismissButton = {
                TextButton(enabled = !saving, onClick = ::backToPlaylists) {
                    Text("Quay lại", color = AppColors.TextSecondary)
                }
            }
        )
    } else if (pickingPlaylist) {
        SavePlaylistSheet(
            track, state, vm, accountName, accountSignedIn,
            onDismiss = { pickingPlaylist = false },
            onCreate = {
                vm.dismissAccountPlaylistCreation()
                accountPlaylistName = ""
                saveOnAccount = accountSignedIn
                creatingPlaylist = true
            }
        )
    }

    var showTrace by remember { mutableStateOf(false) }

    LaunchedEffect(track.id, isCurrent) {
        if (isCurrent && state.availableSources.size <= 1 && !state.probingSources &&
            state.settings.qualityMode != AudioQualityMode.YTM_ONLY
        ) {
            vm.probeCurrentTrackSources()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(bg)
            .clickable(indication = null, interactionSource = remember { MutableInteractionSource() }) {}
            .statusBarsPadding()
            .navigationBarsPadding()
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = onDismiss) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White)
            }
            Text("Chi tiết bài hát", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
            CircularDownloadButton(
                progress = dlProg,
                isDownloaded = isDownloaded,
                accent = accent
            ) {
                if (isDownloaded) vm.deleteDownload(track.id) else vm.downloadTrack(track)
            }
        }

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp, 8.dp, 16.dp, 36.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            // Hero card: artwork + title + artist + album
            item {
                Surface(
                    shape = RoundedCornerShape(16.dp),
                    color = Color.White.copy(alpha = 0.06f),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Row(modifier = Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                        AsyncImage(
                            model = YtmEngine.upscaleThumb(track.thumb, 544),
                            contentDescription = track.title,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier
                                .size(76.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(Color(0xFF1F212A))
                        )
                        Spacer(Modifier.width(14.dp))
                        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                            Text(track.title, color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                            Text(track.artist, color = AppColors.TextSecondary, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (!track.album.isNullOrBlank()) {
                                Text("Album: ${track.album}", color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Surface(
                                    shape = RoundedCornerShape(50),
                                    color = (if (track.isSpotify) AppColors.SpotifyGreen else AppColors.YtmAccent).copy(alpha = 0.2f)
                                ) {
                                    Text(
                                        text = if (track.isSpotify) "Spotify" else "YouTube Music",
                                        color = if (track.isSpotify) AppColors.SpotifyGreen else AppColors.YtmAccent,
                                        fontSize = 10.5.sp,
                                        fontWeight = FontWeight.Bold,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp)
                                    )
                                }
                                if (track.effectiveDurationSec > 0) {
                                    Surface(shape = RoundedCornerShape(50), color = Color.White.copy(alpha = 0.08f)) {
                                        Text(
                                            text = fmtMs(track.effectiveDurationSec * 1000L),
                                            color = Color.White,
                                            fontSize = 10.5.sp,
                                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            item {
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = Color.White.copy(alpha = 0.06f),
                    border = BorderStroke(1.dp, Color.White.copy(alpha = 0.08f)),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp)).clickable {
                            accountPlaylistName = ""
                            pickingPlaylist = true
                        }
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.PlaylistAdd,
                            contentDescription = null,
                            tint = accent,
                            modifier = Modifier.size(20.dp)
                        )
                        Spacer(Modifier.width(10.dp))
                        Text(
                            text = "Thêm vào playlist",
                            color = Color.White,
                            fontSize = 14.5.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.weight(1f)
                        )
                        Icon(
                            imageVector = Icons.Rounded.ChevronRight,
                            contentDescription = null,
                            tint = AppColors.TextSecondary,
                            modifier = Modifier.size(20.dp)
                        )
                    }
                }
            }

            if (!isCurrent && state.queueIndex in state.queue.indices && state.podcastActiveEpisode == null &&
                !state.shuffleEnabled && !state.isMixing) {
                item {
                    TextButton(onClick = { vm.enqueueNext(track); onDismiss() }, modifier = Modifier.fillMaxWidth()) {
                        Icon(Icons.Rounded.QueuePlayNext, contentDescription = null, tint = accent)
                        Spacer(Modifier.width(10.dp))
                        Text("Phát tiếp theo", color = accent)
                    }
                }
            }

            // PC-parity Audio Stream Spec Card
            item {
                Surface(
                    shape = RoundedCornerShape(16.dp),
                    color = Color.White.copy(alpha = 0.06f),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text("Luồng âm thanh", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Bold)
                            if (streamInfo != null) {
                                val (badge, fg) = when {
                                    streamInfo.lossless -> "LOSSLESS" to accent
                                    streamInfo.sourceId != AudioSourceId.YOUTUBE -> "HQ" to Color(0xFFF0B955)
                                    else -> "STANDARD" to AppColors.TextSecondary
                                }
                                Surface(
                                    shape = RoundedCornerShape(8.dp),
                                    color = fg.copy(alpha = 0.16f),
                                    border = BorderStroke(1.dp, fg.copy(alpha = 0.45f))
                                ) {
                                    Text(badge, color = fg, fontSize = 11.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp))
                                }
                            }
                        }

                        if (streamInfo != null) {
                            SpecRow("Nguồn phát", streamInfo.sourceLabel)
                            val formatLine = buildList {
                                add(streamInfo.codec.ifBlank { "AUDIO" })
                                streamInfo.bitDepth?.let { add("${it}-bit") }
                                streamInfo.sampleRate?.let { add("${"%.1f".format(it / 1000.0)} kHz") }
                                streamInfo.channels?.let { add(if (it == 2) "Stereo" else "${it}ch") }
                                streamInfo.bitrateKbps?.let { add("$it kbps") }
                            }.joinToString(" · ")
                            SpecRow("Định dạng", formatLine)
                            val isYtmOnly = state.settings.qualityMode == AudioQualityMode.YTM_ONLY
                            val pinnedSource = if (isYtmOnly) null else state.settings.pinnedSource
                            val isOfflineOverride = state.activeSourceOverride == AudioSourceId.OFFLINE
                            val routingLabel = when {
                                isOfflineOverride -> AudioSourceId.OFFLINE.label
                                isYtmOnly -> AudioSourceId.YOUTUBE.label
                                pinnedSource != null -> "Cố định · ${pinnedSource.label}"
                                else -> AudioSourceId.AUTO.label
                            }
                            SpecRow("Định tuyến", routingLabel)
                            streamInfo.sizeBytes?.let { SpecRow("Dung lượng", fmtSizeMb(it)) }
                            streamInfo.streamHost?.let { SpecRow("Máy chủ CDN", it) }
                            val rMs = streamInfo.resolveMs.takeIf { it > 0L } ?: state.resolveMs
                            if (rMs > 0L) SpecRow("Thời gian dò", "$rMs ms")
                        } else {
                            Text(
                                text = if (isCurrent) "Đang chờ luồng âm thanh..." else "Nhấn phát bài hát để xem thông số luồng chi tiết.",
                                color = AppColors.TextSecondary,
                                fontSize = 13.sp
                            )
                        }

                        val idSummary = buildString {
                            append(track.id)
                            if (!track.isrc.isNullOrBlank()) append(" · ISRC ${track.isrc}")
                        }
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    clipboard.setText(AnnotatedString(idSummary))
                                },
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            SpecRow("Mã định danh", idSummary, modifier = Modifier.weight(1f))
                            Icon(Icons.Rounded.ContentCopy, contentDescription = "Sao chép ID", tint = AppColors.TextSecondary, modifier = Modifier.size(16.dp))
                        }
                    }
                }
            }

            // Quick Stream Switcher Chips inside Track Details (matches PC dialogs.rs lines 819-847)
            if (isCurrent) {
                item {
                    Surface(
                        shape = RoundedCornerShape(16.dp),
                        color = Color.White.copy(alpha = 0.06f),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Text("Đổi nguồn phát nhanh", color = Color.White, fontSize = 14.5.sp, fontWeight = FontWeight.Bold)
                                if (state.probingSources) {
                                    CircularProgressIndicator(color = accent, strokeWidth = 2.dp, modifier = Modifier.size(15.dp))
                                } else {
                                    Text(
                                        text = "Dò lại",
                                        color = accent,
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        modifier = Modifier.clickable { vm.probeCurrentTrackSources(force = true) }
                                    )
                                }
                            }
                            val chips = listOf(
                                AudioSourceId.AUTO to "Tự động",
                                AudioSourceId.NCT to "NCT Flow",
                                AudioSourceId.QOBUZ_HIRES to "Qobuz 24b",
                                AudioSourceId.MONOCHROME to "Monochrome",
                                AudioSourceId.NETEASE to "NetEase",
                                AudioSourceId.QQ_MUSIC to "QQ Music",
                                AudioSourceId.JIOSAAVN to "JioSaavn",
                                AudioSourceId.YOUTUBE to "Chỉ dùng YT Music"
                            )
                            val isYtmOnly = state.settings.qualityMode == AudioQualityMode.YTM_ONLY
                            val pinnedSource = if (isYtmOnly) null else state.settings.pinnedSource
                            val isOfflineOverride = state.activeSourceOverride == AudioSourceId.OFFLINE
                            val probedMap = state.availableSources.associateBy { it.sourceId }
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                chips.forEach { (sid, shortName) ->
                                    val selected = when (sid) {
                                        AudioSourceId.AUTO -> !isYtmOnly && pinnedSource == null && !isOfflineOverride
                                        AudioSourceId.YOUTUBE -> isYtmOnly && !isOfflineOverride
                                        else -> !isYtmOnly && pinnedSource == sid && !isOfflineOverride
                                    }
                                    val badge = probedMap[sid]?.qualityBadge()?.let { " · $it" }.orEmpty()
                                    Surface(
                                        shape = RoundedCornerShape(50),
                                        color = if (selected) accent.copy(alpha = 0.22f) else Color.White.copy(alpha = 0.08f),
                                        border = BorderStroke(1.dp, if (selected) accent.copy(alpha = 0.6f) else Color.White.copy(alpha = 0.12f)),
                                        modifier = Modifier.clip(RoundedCornerShape(50)).clickable { vm.switchActiveSource(sid) }
                                    ) {
                                        Text(
                                            text = "$shortName$badge",
                                            color = if (selected) palette.glow else Color.White,
                                            fontSize = 12.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Expandable Resolve Trace (matches PC song-info-trace)
            if (trace.isNotEmpty()) {
                item {
                    Surface(
                        shape = RoundedCornerShape(16.dp),
                        color = Color.White.copy(alpha = 0.06f),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp)).clickable { showTrace = !showTrace }
                    ) {
                        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Text("Nhật ký dò nguồn (${trace.size})", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.Bold)
                                Icon(
                                    imageVector = if (showTrace) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,
                                    contentDescription = null,
                                    tint = AppColors.TextSecondary
                                )
                            }
                            if (showTrace) {
                                trace.forEach { step ->
                                    val mark = if (step.matched) "+" else "-"
                                    val color = if (step.matched) palette.glow else AppColors.TextSecondary
                                    Text(
                                        text = "[$mark] ${step.sourceName} (${step.elapsedMs}ms): ${step.outcome}",
                                        color = color,
                                        fontSize = 12.sp
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SpecRow(label: String, value: String, modifier: Modifier = Modifier) {
    Row(modifier = modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
        Text(
            text = label,
            color = AppColors.TextSecondary,
            fontSize = 12.5.sp,
            modifier = Modifier.width(108.dp)
        )
        Text(
            text = value,
            color = Color.White,
            fontSize = 12.5.sp,
            fontWeight = FontWeight.Medium,
            modifier = Modifier.weight(1f)
        )
    }
}

private fun fmtSizeMb(bytes: Long): String = "%.1f MB".format(bytes / (1024.0 * 1024.0))

@Composable
fun CancelDownloadDialog(
    track: TrackItem,
    progress: Float?,
    accent: Color,
    onKeepDownloading: () -> Unit,
    onConfirmCancel: () -> Unit
) {
    Dialog(
        onDismissRequest = onKeepDownloading,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Surface(
            shape = RoundedCornerShape(22.dp),
            color = Color(0xFF161820),
            border = BorderStroke(1.dp, Color.White.copy(alpha = 0.12f)),
            tonalElevation = 10.dp,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp)
                .widthIn(max = 380.dp)
        ) {
            Column(
                modifier = Modifier.padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    AsyncImage(
                        model = YtmEngine.upscaleThumb(track.thumb, 544),
                        contentDescription = track.title,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier
                            .size(48.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .background(Color(0xFF232632))
                    )
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            text = "Huỷ tải xuống?",
                            color = Color.White,
                            fontSize = 17.5.sp,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1
                        )
                        Text(
                            text = track.title,
                            color = Color.White.copy(alpha = 0.85f),
                            fontSize = 13.5.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Text(
                            text = if (progress != null && progress >= 0f) {
                                "Đang tải ${(progress.coerceIn(0f, 1f) * 100f).toInt()}%"
                            } else {
                                "Đang tìm nguồn tải..."
                            },
                            color = accent,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1
                        )
                    }
                }

                Text(
                    text = "Tiến trình tải bài hát này sẽ dừng ngay lập tức và tệp tạm sẽ được xoá khỏi máy.",
                    color = AppColors.TextSecondary,
                    fontSize = 13.5.sp,
                    lineHeight = 19.sp
                )

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    OutlinedButton(
                        onClick = onKeepDownloading,
                        shape = RoundedCornerShape(50),
                        border = BorderStroke(1.dp, Color.White.copy(alpha = 0.22f)),
                        contentPadding = PaddingValues(horizontal = 10.dp),
                        modifier = Modifier
                            .weight(1f)
                            .height(44.dp)
                    ) {
                        Text(
                            text = "Tiếp tục tải",
                            color = Color.White,
                            fontSize = 13.5.sp,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                            softWrap = false
                        )
                    }
                    Button(
                        onClick = onConfirmCancel,
                        shape = RoundedCornerShape(50),
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFFE53935)),
                        contentPadding = PaddingValues(horizontal = 10.dp),
                        modifier = Modifier
                            .weight(1f)
                            .height(44.dp)
                    ) {
                        Text(
                            text = "Huỷ tải",
                            color = Color.White,
                            fontSize = 13.5.sp,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1,
                            softWrap = false
                        )
                    }
                }
            }
        }
    }
}

package com.ytmrs.lossless.ui

import android.graphics.BitmapFactory
import android.util.Base64
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel

@Composable
fun PersonalCoverImage(coverBase64: String?, modifier: Modifier = Modifier) {
    val bmp = remember(coverBase64) {
        coverBase64?.let {
            runCatching {
                val bytes = Base64.decode(it, Base64.DEFAULT)
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
            }.getOrNull()
        }
    }
    if (bmp != null) {
        Image(bitmap = bmp, contentDescription = null, contentScale = ContentScale.Crop, modifier = modifier)
    } else {
        Box(
            modifier = modifier.background(
                Brush.linearGradient(listOf(Color(0xFF1F3647), Color(0xFF15202B)))
            ),
            contentAlignment = Alignment.Center
        ) {
            Icon(Icons.Rounded.LibraryMusic, contentDescription = null, tint = AppColors.SpotifyGreen)
        }
    }
}

@Composable
fun PersonalPlaylistScreen(
    playlist: PersonalPlaylist,
    state: AppUiState,
    vm: PlayerViewModel,
    onExportFile: (PersonalPlaylist) -> Unit,
    onShareCardPng: (PersonalPlaylist, Boolean) -> Unit
) {
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    val isAmoled = state.settings.themePreset == ThemePreset.AMOLED
    val pinned = playlist.id in state.personalPinnedIds
    var suggestionOffset by remember(playlist.id) { mutableStateOf(0) }
    var menuOpen by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    val pool = remember(state.spotifyLibrary, state.spotifyHome, state.ytmLibrary, state.platform) {
        if (state.platform == PlatformMode.SPOTIFY) {
            (state.spotifyLibrary.likedTracks + state.spotifyHome.recommendedTracks + state.spotifyHome.recentlyPlayed).distinctBy { it.id }
        } else {
            state.ytmLibrary.liked.distinctBy { it.id }
        }
    }
    val suggestions = remember(pool, playlist.tracks, state.platform, suggestionOffset) {
        PlaylistSuggestions.page(pool, playlist.tracks, state.platform, suggestionOffset)
    }

    val bgBase = if (isAmoled) Color.Black else MaterialTheme.colorScheme.background
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(bgBase)
            .background(
                Brush.verticalGradient(
                    colors = listOf(
                        accent.copy(alpha = if (isAmoled) 0.22f else 0.34f),
                        bgBase,
                        bgBase
                    )
                )
            )
            .statusBarsPadding()
    ) {
        Column(Modifier.fillMaxSize()) {
            // Top bar with clean MoreVert overflow
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Surface(shape = CircleShape, color = Color.White.copy(alpha = 0.12f), modifier = Modifier.size(38.dp)) {
                    IconButton(onClick = { vm.closePersonalPlaylist() }) {
                        Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White, modifier = Modifier.size(20.dp))
                    }
                }
                Spacer(Modifier.weight(1f))
                IconButton(onClick = { vm.togglePinPersonalPlaylist(playlist.id) }) {
                    Icon(
                        Icons.Rounded.PushPin,
                        contentDescription = "Ghim",
                        tint = if (pinned) accent else Color.White.copy(alpha = 0.85f)
                    )
                }
                IconButton(onClick = { vm.openSharePersonalPlaylist(playlist.id) }) {
                    Icon(Icons.Rounded.Share, contentDescription = "Chia sẻ", tint = Color.White)
                }
                Box {
                    IconButton(onClick = { menuOpen = true }) {
                        Icon(Icons.Rounded.MoreVert, contentDescription = "Thêm", tint = Color.White)
                    }
                    DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                        DropdownMenuItem(
                            text = { Text("Chỉnh sửa thông tin") },
                            leadingIcon = { Icon(Icons.Rounded.Edit, null) },
                            onClick = { menuOpen = false; vm.openEditPersonalPlaylist(playlist) }
                        )
                        DropdownMenuItem(
                            text = { Text("Xuất .spotubeplaylist") },
                            leadingIcon = { Icon(Icons.Rounded.FileDownload, null) },
                            onClick = { menuOpen = false; onExportFile(playlist) }
                        )
                        HorizontalDivider()
                        DropdownMenuItem(
                            text = { Text("Xóa playlist", color = Color(0xFFFF6B6B)) },
                            leadingIcon = { Icon(Icons.Rounded.DeleteOutline, null, tint = Color(0xFFFF6B6B)) },
                            onClick = { menuOpen = false; confirmDelete = true }
                        )
                    }
                }
            }

            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(start = 16.dp, top = 4.dp, end = 16.dp, bottom = 156.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                item {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(bottom = 12.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        PersonalCoverImage(
                            playlist.cover,
                            Modifier
                                .size(172.dp)
                                .shadow(20.dp, RoundedCornerShape(18.dp))
                                .clip(RoundedCornerShape(18.dp))
                        )
                        Spacer(Modifier.height(4.dp))
                        Text(
                            playlist.title,
                            color = Color.White,
                            fontWeight = FontWeight.Bold,
                            fontSize = 23.sp,
                            textAlign = TextAlign.Center,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (playlist.description.isNotBlank()) {
                            Text(
                                playlist.description,
                                color = AppColors.TextSecondary,
                                fontSize = 13.sp,
                                textAlign = TextAlign.Center,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        Text(playlist.itemSummary, color = AppColors.TextSecondary, fontSize = 12.sp)
                        Spacer(Modifier.height(4.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            Button(
                                enabled = playlist.tracks.isNotEmpty(),
                                onClick = { vm.playPersonalPlaylist(playlist, 0, shuffle = false) },
                                colors = ButtonDefaults.buttonColors(containerColor = accent),
                                shape = RoundedCornerShape(50),
                                contentPadding = PaddingValues(horizontal = 24.dp, vertical = 10.dp)
                            ) {
                                Icon(Icons.Rounded.PlayArrow, null, tint = Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text("Phát", color = Color.White, fontWeight = FontWeight.Bold)
                            }
                            OutlinedButton(
                                enabled = playlist.tracks.isNotEmpty(),
                                onClick = { vm.playPersonalPlaylist(playlist, 0, shuffle = true) },
                                shape = RoundedCornerShape(50),
                                border = BorderStroke(1.dp, Color.White.copy(alpha = 0.25f)),
                                contentPadding = PaddingValues(horizontal = 20.dp, vertical = 10.dp)
                            ) {
                                Icon(Icons.Rounded.Shuffle, null, tint = Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text("Trộn bài", color = Color.White)
                            }
                        }
                    }
                }

                item {
                    Text(
                        "Bài hát (${playlist.tracks.size})",
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        fontSize = 16.sp,
                        modifier = Modifier.padding(vertical = 4.dp)
                    )
                }

                if (playlist.tracks.isEmpty()) {
                    item {
                        Surface(
                            shape = RoundedCornerShape(14.dp),
                            color = Color.White.copy(alpha = 0.05f),
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text(
                                "Chưa có bài hát. Thêm từ danh sách gợi ý bên dưới hoặc menu của bất kỳ bài hát nào.",
                                color = AppColors.TextSecondary,
                                fontSize = 13.sp,
                                modifier = Modifier.padding(16.dp)
                            )
                        }
                    }
                }

                itemsIndexed(playlist.tracks) { i, t ->
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp))
                            .clickable { vm.playPersonalPlaylist(playlist, i, shuffle = false) }
                            .padding(horizontal = 4.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        AsyncImage(
                            model = YtmEngine.upscaleThumb(t.thumb, 320),
                            contentDescription = t.title,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier
                                .size(48.dp)
                                .clip(RoundedCornerShape(8.dp))
                                .background(Color(0xFF20222A))
                        )
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(
                                t.title,
                                color = if (state.currentTrack?.id == t.id) accent else Color.White,
                                fontWeight = FontWeight.SemiBold,
                                fontSize = 14.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                buildString {
                                    append(t.artist)
                                    if (t.effectiveDurationSec > 0) append(" · ${fmtMs(t.effectiveDurationSec * 1000L)}")
                                },
                                color = AppColors.TextSecondary,
                                fontSize = 12.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        if (i > 0) {
                            IconButton(onClick = { vm.moveTrackInPersonalPlaylist(playlist.id, i, i - 1) }, modifier = Modifier.size(30.dp)) {
                                Icon(Icons.Rounded.KeyboardArrowUp, contentDescription = "Lên", tint = AppColors.TextSecondary, modifier = Modifier.size(18.dp))
                            }
                        }
                        if (i + 1 < playlist.tracks.size) {
                            IconButton(onClick = { vm.moveTrackInPersonalPlaylist(playlist.id, i, i + 1) }, modifier = Modifier.size(30.dp)) {
                                Icon(Icons.Rounded.KeyboardArrowDown, contentDescription = "Xuống", tint = AppColors.TextSecondary, modifier = Modifier.size(18.dp))
                            }
                        }
                        IconButton(onClick = { vm.removeTrackFromPersonalPlaylist(playlist.id, i) }, modifier = Modifier.size(30.dp)) {
                            Icon(Icons.Rounded.Close, contentDescription = "Xóa", tint = Color(0xFFFF7A7A), modifier = Modifier.size(17.dp))
                        }
                    }
                }

                if (suggestions.isNotEmpty()) {
                    item {
                        Row(
                            Modifier.fillMaxWidth().padding(top = 12.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text("Gợi ý thêm bài", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.weight(1f))
                            TextButton(onClick = { suggestionOffset += 5 }) {
                                Text("Đổi gợi ý", color = accent)
                            }
                        }
                    }
                    items(suggestions, key = { it.id }) { t ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(10.dp))
                                .background(Color.White.copy(alpha = 0.04f))
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            AsyncImage(
                                model = YtmEngine.upscaleThumb(t.thumb, 256),
                                contentDescription = t.title,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(42.dp).clip(RoundedCornerShape(6.dp)).background(Color(0xFF20222A))
                            )
                            Spacer(Modifier.width(10.dp))
                            Column(Modifier.weight(1f)) {
                                Text(t.title, color = Color.White, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(t.artist, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            FilledTonalIconButton(
                                onClick = { vm.addTrackToPersonalPlaylist(playlist.id, t) },
                                modifier = Modifier.size(34.dp)
                            ) {
                                Icon(Icons.Rounded.Add, contentDescription = "Thêm", modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                }
            }
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text("Xóa playlist?") },
            text = { Text("Bạn muốn xóa “${playlist.title}”? Thao tác này không thể hoàn tác.") },
            dismissButton = { TextButton(onClick = { confirmDelete = false }) { Text("Giữ lại") } },
            confirmButton = {
                TextButton(onClick = { confirmDelete = false; vm.deletePersonalPlaylist(playlist.id) }) {
                    Text("Xóa", color = MaterialTheme.colorScheme.error)
                }
            }
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PersonalPlaylistEditorDialog(
    state: AppUiState,
    vm: PlayerViewModel,
    onPickCoverImage: () -> Unit
) {
    val editing = state.personalPlaylistEditing
    if (!state.personalPlaylistCreating && editing == null) return
    var title by remember(editing?.id, state.personalPlaylistCreating) { mutableStateOf(editing?.title ?: vm.nextPersonalPlaylistTitle()) }
    var desc by remember(editing?.id, state.personalPlaylistCreating) { mutableStateOf(editing?.description.orEmpty()) }
    val cover = state.personalDraftCover ?: editing?.cover
    val accent = rememberAnimatedPalette(state.artworkPalette).primary

    ModalBottomSheet(
        onDismissRequest = { vm.closePersonalPlaylistEditor() },
        containerColor = Color(0xFF151821)
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Text(
                if (editing != null) "Chỉnh sửa playlist" else "Tạo playlist cá nhân",
                color = Color.White,
                fontSize = 19.sp,
                fontWeight = FontWeight.Bold
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                PersonalCoverImage(cover, Modifier.size(76.dp).clip(RoundedCornerShape(12.dp)))
                Column {
                    OutlinedButton(onClick = onPickCoverImage, shape = RoundedCornerShape(50)) {
                        Icon(Icons.Rounded.Image, null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Chọn ảnh bìa")
                    }
                    if (cover != null) {
                        TextButton(onClick = { vm.clearPersonalDraftCover() }) {
                            Text("Xóa ảnh bìa", color = Color(0xFFFF6B6B), fontSize = 12.sp)
                        }
                    }
                }
            }
            OutlinedTextField(
                value = title,
                onValueChange = { title = it },
                label = { Text("Tên playlist") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
            OutlinedTextField(
                value = desc,
                onValueChange = { desc = it },
                label = { Text("Mô tả") },
                maxLines = 3,
                modifier = Modifier.fillMaxWidth()
            )
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedButton(onClick = { vm.closePersonalPlaylistEditor() }, modifier = Modifier.weight(1f), shape = RoundedCornerShape(50)) {
                    Text("Hủy")
                }
                Button(
                    onClick = {
                        if (editing != null) vm.saveEditedPersonalPlaylist(editing.id, title, desc, cover)
                        else vm.createPersonalPlaylist(title, desc, cover)
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = accent),
                    modifier = Modifier.weight(1f),
                    shape = RoundedCornerShape(50)
                ) {
                    Text(if (editing != null) "Lưu" else "Tạo", color = Color.White, fontWeight = FontWeight.Bold)
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddToPersonalPlaylistDialog(state: AppUiState, vm: PlayerViewModel) {
    val track = state.addToPersonalTrack ?: return
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    ModalBottomSheet(
        onDismissRequest = { vm.closeAddToPersonal() },
        containerColor = Color(0xFF151821)
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Text("Lưu vào playlist cá nhân", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(track.thumb, 256),
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.size(40.dp).clip(RoundedCornerShape(6.dp))
                )
                Column(Modifier.weight(1f)) {
                    Text(track.title, color = Color.White, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(track.artist, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1)
                }
            }
            HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
            if (state.personalPlaylists.isEmpty()) {
                Text("Chưa có playlist cá nhân nào.", color = AppColors.TextSecondary, fontSize = 13.sp)
            }
            state.personalPlaylists.forEach { pl ->
                Surface(
                    shape = RoundedCornerShape(12.dp),
                    color = Color.White.copy(alpha = 0.07f),
                    modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable {
                        vm.addTrackToPersonalPlaylist(pl.id, track)
                        vm.closeAddToPersonal()
                    }
                ) {
                    Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        PersonalCoverImage(pl.cover, Modifier.size(42.dp).clip(RoundedCornerShape(8.dp)))
                        Column(Modifier.weight(1f)) {
                            Text(pl.title, color = Color.White, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(pl.itemSummary, fontSize = 11.5.sp, color = AppColors.TextSecondary)
                        }
                        Icon(Icons.Rounded.Add, contentDescription = null, tint = accent)
                    }
                }
            }
            Button(
                onClick = {
                    vm.closeAddToPersonal()
                    vm.openCreatePersonalPlaylist()
                },
                colors = ButtonDefaults.buttonColors(containerColor = accent),
                shape = RoundedCornerShape(50),
                modifier = Modifier.fillMaxWidth()
            ) {
                Icon(Icons.Rounded.Add, null, tint = Color.White)
                Spacer(Modifier.width(6.dp))
                Text("Tạo playlist mới", color = Color.White, fontWeight = FontWeight.Bold)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PlaylistShareDialog(
    playlist: PersonalPlaylist,
    onDismiss: () -> Unit,
    onExportFile: (PersonalPlaylist) -> Unit,
    onShareCard: (PersonalPlaylist, Boolean) -> Unit
) {
    var storyMode by remember { mutableStateOf(false) }
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = Color(0xFF151821)
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Text("Chia sẻ playlist", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = !storyMode, onClick = { storyMode = false }, label = { Text("Vuông 1:1") })
                FilterChip(selected = storyMode, onClick = { storyMode = true }, label = { Text("Story 9:16") })
            }
            // Live share card preview
            val previewBmp = remember(playlist.id, playlist.tracks.size, storyMode) {
                runCatching {
                    val bytes = PersonalLibrary.renderShareCardPng(playlist, storyMode)
                    BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
                }.getOrNull()
            }
            if (previewBmp != null) {
                Image(
                    bitmap = previewBmp,
                    contentDescription = "Xem trước thẻ chia sẻ",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .height(if (storyMode) 220.dp else 180.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .shadow(12.dp, RoundedCornerShape(14.dp))
                )
            }
            Button(
                onClick = { onShareCard(playlist, storyMode); onDismiss() },
                shape = RoundedCornerShape(50),
                modifier = Modifier.fillMaxWidth()
            ) {
                Icon(Icons.Rounded.Share, null)
                Spacer(Modifier.width(6.dp))
                Text(if (storyMode) "Chia sẻ ảnh Story (1080×1920)" else "Chia sẻ ảnh Vuông (1080×1080)")
            }
            OutlinedButton(
                onClick = { onExportFile(playlist); onDismiss() },
                shape = RoundedCornerShape(50),
                modifier = Modifier.fillMaxWidth()
            ) {
                Icon(Icons.Rounded.FileDownload, null)
                Spacer(Modifier.width(6.dp))
                Text("Xuất tệp .spotubeplaylist")
            }
        }
    }
}

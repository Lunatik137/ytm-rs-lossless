package com.ytmrs.lossless.ui

import android.graphics.BitmapFactory
import android.util.Base64
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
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
        Box(modifier = modifier.background(Color(0xFF1F232E)), contentAlignment = Alignment.Center) {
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
    val pinned = playlist.id in state.personalPinnedIds
    var suggestionOffset by remember(playlist.id) { mutableStateOf(0) }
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

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color(0xFF0E1015))
            .statusBarsPadding()
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = { vm.closePersonalPlaylist() }) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White)
            }
            Text(playlist.title, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
            IconButton(onClick = { vm.togglePinPersonalPlaylist(playlist.id) }) {
                Icon(Icons.Rounded.PushPin, contentDescription = "Ghim", tint = if (pinned) AppColors.SpotifyGreen else Color.White)
            }
            IconButton(onClick = { vm.openEditPersonalPlaylist(playlist) }) {
                Icon(Icons.Rounded.Edit, contentDescription = "Chỉnh sửa", tint = Color.White)
            }
            IconButton(onClick = { vm.openSharePersonalPlaylist(playlist.id) }) {
                Icon(Icons.Rounded.Share, contentDescription = "Chia sẻ", tint = Color.White)
            }
        }

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp, 8.dp, 16.dp, 132.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            item {
                Row(horizontalArrangement = Arrangement.spacedBy(14.dp), verticalAlignment = Alignment.CenterVertically) {
                    PersonalCoverImage(playlist.cover, Modifier.size(104.dp).clip(RoundedCornerShape(14.dp)))
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(playlist.title, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 20.sp)
                        if (playlist.description.isNotBlank()) {
                            Text(playlist.description, color = AppColors.TextSecondary, fontSize = 12.5.sp, maxLines = 2)
                        }
                        Text(playlist.itemSummary, color = AppColors.TextSecondary, fontSize = 12.sp)
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(
                                enabled = playlist.tracks.isNotEmpty(),
                                onClick = { vm.playPersonalPlaylist(playlist, 0, shuffle = false) },
                                colors = ButtonDefaults.buttonColors(containerColor = AppColors.SpotifyGreen)
                            ) { Text("Phát", color = Color.Black, fontWeight = FontWeight.Bold) }
                            OutlinedButton(
                                enabled = playlist.tracks.isNotEmpty(),
                                onClick = { vm.playPersonalPlaylist(playlist, 0, shuffle = true) }
                            ) { Text("Trộn", color = Color.White) }
                        }
                    }
                }
                Spacer(Modifier.height(6.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = { onExportFile(playlist) }) {
                        Text("Xuất .spotubeplaylist", color = Color.White, fontSize = 12.sp)
                    }
                    TextButton(onClick = { vm.deletePersonalPlaylist(playlist.id) }) {
                        Text("Xóa playlist", color = Color(0xFFFF6B6B), fontSize = 12.sp)
                    }
                }
            }

            item { Text("Bài hát (${playlist.tracks.size})", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp) }
            itemsIndexed(playlist.tracks) { i, t ->
                Surface(
                    shape = RoundedCornerShape(12.dp),
                    color = Color.White.copy(alpha = 0.06f),
                    modifier = Modifier.fillMaxWidth().clickable { vm.playPersonalPlaylist(playlist, i, shuffle = false) }
                ) {
                    Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(t.title, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(t.artist, color = AppColors.TextSecondary, fontSize = 11.5.sp, maxLines = 1)
                        }
                        if (i > 0) {
                            IconButton(onClick = { vm.moveTrackInPersonalPlaylist(playlist.id, i, i - 1) }, modifier = Modifier.size(28.dp)) {
                                Icon(Icons.Rounded.ArrowUpward, contentDescription = "Lên", tint = Color.White, modifier = Modifier.size(16.dp))
                            }
                        }
                        if (i + 1 < playlist.tracks.size) {
                            IconButton(onClick = { vm.moveTrackInPersonalPlaylist(playlist.id, i, i + 1) }, modifier = Modifier.size(28.dp)) {
                                Icon(Icons.Rounded.ArrowDownward, contentDescription = "Xuống", tint = Color.White, modifier = Modifier.size(16.dp))
                            }
                        }
                        IconButton(onClick = { vm.removeTrackFromPersonalPlaylist(playlist.id, i) }, modifier = Modifier.size(28.dp)) {
                            Icon(Icons.Rounded.Close, contentDescription = "Xóa", tint = Color(0xFFFF6B6B), modifier = Modifier.size(16.dp))
                        }
                    }
                }
            }

            if (suggestions.isNotEmpty()) {
                item {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("Gợi ý thêm bài", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp, modifier = Modifier.weight(1f))
                        TextButton(onClick = { suggestionOffset += 5 }) {
                            Text("Đổi gợi ý", color = AppColors.SpotifyGreen)
                        }
                    }
                }
                items(suggestions, key = { it.id }) { t ->
                    Surface(
                        shape = RoundedCornerShape(10.dp),
                        color = Color.White.copy(alpha = 0.04f),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text(t.title, color = Color.White, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(t.artist, color = AppColors.TextSecondary, fontSize = 11.5.sp, maxLines = 1)
                            }
                            TextButton(onClick = { vm.addTrackToPersonalPlaylist(playlist.id, t) }) {
                                Text("+ Thêm", color = AppColors.SpotifyGreen)
                            }
                        }
                    }
                }
            }
        }
    }
}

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

    AlertDialog(
        onDismissRequest = { vm.closePersonalPlaylistEditor() },
        title = { Text(if (editing != null) "Chỉnh sửa playlist" else "Tạo playlist cá nhân") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    PersonalCoverImage(cover, Modifier.size(64.dp).clip(RoundedCornerShape(10.dp)))
                    Column {
                        TextButton(onClick = onPickCoverImage) { Text("Chọn ảnh bìa 512×512") }
                        if (cover != null) {
                            TextButton(onClick = { vm.clearPersonalDraftCover() }) { Text("Xóa ảnh bìa", color = Color(0xFFFF6B6B)) }
                        }
                    }
                }
                OutlinedTextField(value = title, onValueChange = { title = it }, label = { Text("Tên playlist") }, singleLine = true)
                OutlinedTextField(value = desc, onValueChange = { desc = it }, label = { Text("Mô tả") }, maxLines = 3)
            }
        },
        confirmButton = {
            Button(onClick = {
                if (editing != null) vm.saveEditedPersonalPlaylist(editing.id, title, desc, cover)
                else vm.createPersonalPlaylist(title, desc, cover)
            }) { Text(if (editing != null) "Lưu" else "Tạo") }
        },
        dismissButton = {
            TextButton(onClick = { vm.closePersonalPlaylistEditor() }) { Text("Hủy") }
        }
    )
}

@Composable
fun AddToPersonalPlaylistDialog(state: AppUiState, vm: PlayerViewModel) {
    val track = state.addToPersonalTrack ?: return
    AlertDialog(
        onDismissRequest = { vm.closeAddToPersonal() },
        title = { Text("Lưu vào playlist cá nhân") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (state.personalPlaylists.isEmpty()) {
                    Text("Chưa có playlist cá nhân nào.", color = AppColors.TextSecondary)
                }
                state.personalPlaylists.forEach { pl ->
                    Surface(
                        shape = RoundedCornerShape(10.dp),
                        color = Color.White.copy(alpha = 0.08f),
                        modifier = Modifier.fillMaxWidth().clickable {
                            vm.addTrackToPersonalPlaylist(pl.id, track)
                            vm.closeAddToPersonal()
                        }
                    ) {
                        Column(Modifier.padding(12.dp)) {
                            Text(pl.title, fontWeight = FontWeight.SemiBold)
                            Text(pl.itemSummary, fontSize = 11.5.sp, color = AppColors.TextSecondary)
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                vm.closeAddToPersonal()
                vm.openCreatePersonalPlaylist()
            }) { Text("+ Tạo mới") }
        },
        dismissButton = {
            TextButton(onClick = { vm.closeAddToPersonal() }) { Text("Đóng") }
        }
    )
}

@Composable
fun PlaylistShareDialog(
    playlist: PersonalPlaylist,
    onDismiss: () -> Unit,
    onExportFile: (PersonalPlaylist) -> Unit,
    onShareCard: (PersonalPlaylist, Boolean) -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Chia sẻ \"${playlist.title}\"") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("Chọn cách chia sẻ playlist này:", fontSize = 13.sp)
                Button(onClick = { onShareCard(playlist, false); onDismiss() }, modifier = Modifier.fillMaxWidth()) {
                    Text("Thẻ ảnh vuông (1080×1080)")
                }
                Button(onClick = { onShareCard(playlist, true); onDismiss() }, modifier = Modifier.fillMaxWidth()) {
                    Text("Thẻ ảnh Story (1080×1920)")
                }
                OutlinedButton(onClick = { onExportFile(playlist); onDismiss() }, modifier = Modifier.fillMaxWidth()) {
                    Text("Xuất tệp .spotubeplaylist (iOS / Win)")
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text("Đóng") } }
    )
}

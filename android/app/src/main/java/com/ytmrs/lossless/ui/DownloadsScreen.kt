package com.ytmrs.lossless.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.TrackItem
import com.ytmrs.lossless.data.YtmEngine
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.CollectionTrackStatus
import com.ytmrs.lossless.player.PlayerViewModel

@Composable
fun DownloadsScreen(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: Dp = 156.dp
) {
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    var expanded by rememberSaveable(state.focusedDownload) { mutableStateOf(state.focusedDownload) }
    var deleteCandidate by remember { mutableStateOf<TrackItem?>(null) }
    val active = state.collectionDownloads.filter { it.active }
    val recent = state.collectionDownloads.filterNot { it.active }

    Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = vm::closeDownloads) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White)
            }
            Text("Bản tải xuống", color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
            if (state.downloadedTracks.isNotEmpty()) {
                Surface(shape = RoundedCornerShape(50), color = accent.copy(alpha = 0.18f)) {
                    Text(
                        "${state.downloadedTracks.size} bài",
                        color = accent,
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp)
                    )
                }
            }
        }

        LazyColumn(
            contentPadding = PaddingValues(start = 16.dp, top = 6.dp, end = 16.dp, bottom = bottomPadding),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            item {
                val limit = state.settings.parallelDownloads
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = MaterialTheme.colorScheme.surface,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(Modifier.padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("Tải đồng thời", color = Color.White, fontSize = 14.sp, modifier = Modifier.weight(1f))
                            FilledTonalIconButton(
                                enabled = limit > 2,
                                onClick = { vm.setDownloadOptions(limit - 1, state.settings.strictFlac) },
                                modifier = Modifier.size(30.dp)
                            ) { Text("−", fontWeight = FontWeight.Bold) }
                            Text("$limit bài", color = Color.White, fontSize = 13.5.sp, modifier = Modifier.padding(horizontal = 10.dp))
                            FilledTonalIconButton(
                                enabled = limit < 6,
                                onClick = { vm.setDownloadOptions(limit + 1, state.settings.strictFlac) },
                                modifier = Modifier.size(30.dp)
                            ) { Text("+", fontWeight = FontWeight.Bold) }
                        }
                        HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Column(Modifier.weight(1f)) {
                                Text("Chỉ tải FLAC Lossless", color = Color.White, fontSize = 14.sp)
                                Text("Bỏ qua bản nén khi nguồn chưa có FLAC", color = AppColors.TextSecondary, fontSize = 11.5.sp)
                            }
                            Switch(checked = state.settings.strictFlac, onCheckedChange = { vm.setDownloadOptions(limit, it) })
                        }
                    }
                }
            }

            for ((heading, batches) in listOf("Đang tải" to active, "Gần đây" to recent)) {
                if (batches.isEmpty()) continue
                item {
                    Text(heading, color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 6.dp))
                }
                for (batch in batches) {
                    val open = expanded == batch.key
                    val saved = batch.statuses.count { it == CollectionTrackStatus.SAVED }
                    val failed = batch.statuses.count { it == CollectionTrackStatus.FAILED }
                    val completed = saved + failed
                    item(key = batch.key) {
                        Surface(
                            shape = RoundedCornerShape(14.dp),
                            color = MaterialTheme.colorScheme.surface,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Row(
                                    Modifier.fillMaxWidth().clickable { expanded = if (open) null else batch.key },
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(batch.title, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 15.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                        val summary = when {
                                            batch.paused -> "Đã tạm dừng"
                                            batch.stopping && batch.active -> "Đang dừng"
                                            batch.stopping -> "Đã hủy"
                                            failed > 0 -> "$failed bài lỗi"
                                            !batch.active -> "Hoàn tất"
                                            CollectionTrackStatus.DOWNLOADING in batch.statuses -> "Đang tải"
                                            else -> "Đang chờ"
                                        }
                                        Text("$summary · $saved/${batch.tracks.size} bài đã lưu", color = AppColors.TextSecondary, fontSize = 12.sp)
                                    }
                                    Icon(
                                        if (open) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,
                                        contentDescription = if (open) "Thu gọn" else "Mở rộng",
                                        tint = AppColors.TextSecondary
                                    )
                                }
                                if (batch.active) {
                                    LinearProgressIndicator(
                                        progress = { if (batch.tracks.isEmpty()) 0f else completed.toFloat() / batch.tracks.size },
                                        color = accent,
                                        trackColor = Color.White.copy(alpha = 0.12f),
                                        modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(4.dp))
                                    )
                                    if (!batch.stopping) {
                                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                            TextButton(onClick = { vm.pauseCollection(batch.key, !batch.paused) }) {
                                                Text(if (batch.paused) "Tiếp tục" else "Tạm dừng", color = Color.White)
                                            }
                                            TextButton(onClick = { vm.requestCancelCollectionDownload(batch.key) }) {
                                                Text("Hủy tải", color = MaterialTheme.colorScheme.error)
                                            }
                                        }
                                    }
                                } else if (batch.stopping || failed > 0) {
                                    TextButton(onClick = { vm.retryCollectionDownload(batch.key) }) {
                                        Text("Tải lại bài còn thiếu", color = accent)
                                    }
                                }
                            }
                        }
                    }
                    if (open) {
                        items(batch.tracks.size, key = { "${batch.key}/$it" }) { index ->
                            val track = batch.tracks[index]
                            val status = batch.statuses[index]
                            val progress = state.downloadProgress[track.id]
                            val label = when (status) {
                                CollectionTrackStatus.WAITING -> "Đang chờ"
                                CollectionTrackStatus.DOWNLOADING -> if (progress != null && progress >= 0f) "Đang tải ${(progress * 100).toInt()}%" else "Đang tải"
                                CollectionTrackStatus.SAVED -> "Đã lưu"
                                CollectionTrackStatus.FAILED -> "Lỗi"
                                CollectionTrackStatus.CANCELLED -> "Đã hủy"
                            }
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 8.dp, vertical = 4.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                AsyncImage(
                                    model = YtmEngine.upscaleThumb(track.thumb, 256),
                                    contentDescription = track.title,
                                    contentScale = ContentScale.Crop,
                                    modifier = Modifier.size(38.dp).clip(RoundedCornerShape(6.dp)).background(Color(0xFF1F222C))
                                )
                                Spacer(Modifier.width(10.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(track.title, color = Color.White, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    val detail = state.transferDetails[track.id]
                                    Text(
                                        if (detail.isNullOrBlank()) label else "$label · $detail",
                                        color = if (status == CollectionTrackStatus.FAILED) Color(0xFFFF8A8A) else AppColors.TextSecondary,
                                        fontSize = 11.5.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                            }
                        }
                    }
                }
            }

            if (state.downloadedTracks.isNotEmpty()) {
                item {
                    Text("Đã lưu trên thiết bị", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 8.dp))
                }
                items(state.downloadedTracks, key = { "offline/${it.id}" }) { track ->
                    val ext = track.localPath?.substringAfterLast('.')?.uppercase()?.takeIf { it.length <= 5 } ?: "OFFLINE"
                    Surface(
                        shape = RoundedCornerShape(12.dp),
                        color = MaterialTheme.colorScheme.surface,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp)).clickable { vm.playQueue(state.downloadedTracks, state.downloadedTracks.indexOf(track)) }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            AsyncImage(
                                model = YtmEngine.upscaleThumb(track.thumb, 320),
                                contentDescription = track.title,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(48.dp).clip(RoundedCornerShape(8.dp)).background(Color(0xFF20222A))
                            )
                            Spacer(Modifier.width(12.dp))
                            Column(Modifier.weight(1f)) {
                                Text(track.title, color = Color.White, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Surface(shape = RoundedCornerShape(4.dp), color = AppColors.SpotifyGreen.copy(alpha = 0.20f)) {
                                        Text(
                                            ext,
                                            color = AppColors.SpotifyGreen,
                                            fontSize = 9.5.sp,
                                            fontWeight = FontWeight.Bold,
                                            modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.5.dp)
                                        )
                                    }
                                    Text(track.artist, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                            IconButton(onClick = { deleteCandidate = track }) {
                                Icon(Icons.Rounded.DeleteOutline, contentDescription = "Xóa bản tải", tint = AppColors.TextSecondary)
                            }
                        }
                    }
                }
            } else if (active.isEmpty() && recent.isEmpty()) {
                item {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(vertical = 48.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Icon(Icons.Rounded.CloudDownload, contentDescription = null, tint = AppColors.TextSecondary, modifier = Modifier.size(40.dp))
                        Text("Chưa có bản tải xuống", color = Color.White, fontWeight = FontWeight.SemiBold)
                        Text("Mở một playlist hoặc bài hát và chọn tải offline.", color = AppColors.TextSecondary, fontSize = 12.5.sp)
                    }
                }
            }
        }
    }

    val candidate = active.firstOrNull { it.key == state.cancelCollectionDownload }
    if (candidate != null) {
        AlertDialog(
            onDismissRequest = { vm.requestCancelCollectionDownload(null) },
            title = { Text("Hủy tải xuống?") },
            text = { Text("Dừng cả bài đang chờ và đang tải của “${candidate.title}”. Giữ bài đã lưu và bài playlist khác vẫn cần.") },
            dismissButton = {
                TextButton(onClick = { vm.requestCancelCollectionDownload(null) }) { Text("Tiếp tục tải") }
            },
            confirmButton = {
                TextButton(onClick = vm::confirmCancelCollectionDownload) { Text("Hủy tải xuống", color = MaterialTheme.colorScheme.error) }
            }
        )
    }

    deleteCandidate?.let { tr ->
        AlertDialog(
            onDismissRequest = { deleteCandidate = null },
            title = { Text("Xóa bản tải offline?") },
            text = { Text("Xóa tệp nhạc “${tr.title}” khỏi thiết bị?") },
            dismissButton = {
                TextButton(onClick = { deleteCandidate = null }) { Text("Giữ lại") }
            },
            confirmButton = {
                TextButton(onClick = {
                    vm.deleteDownload(tr.id)
                    deleteCandidate = null
                }) { Text("Xóa", color = MaterialTheme.colorScheme.error) }
            }
        )
    }
}

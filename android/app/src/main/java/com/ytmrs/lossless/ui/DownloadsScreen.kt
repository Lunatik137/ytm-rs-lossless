package com.ytmrs.lossless.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.CollectionTrackStatus
import com.ytmrs.lossless.player.PlayerViewModel

@Composable
fun DownloadsScreen(state: AppUiState, vm: PlayerViewModel) {
    var expanded by rememberSaveable(state.focusedDownload) { mutableStateOf(state.focusedDownload) }
    val active = state.collectionDownloads.filter { it.active }
    val recent = state.collectionDownloads.filterNot { it.active }

    Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = vm::closeDownloads) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại")
            }
            Text("Bản tải xuống", style = MaterialTheme.typography.titleLarge)
        }
        LazyColumn(
            contentPadding = PaddingValues(start = 16.dp, top = 8.dp, end = 16.dp, bottom = 148.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            item {
                val limit = state.settings.parallelDownloads
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Tải đồng thời", Modifier.weight(1f))
                    TextButton(enabled = limit > 2, onClick = { vm.setDownloadOptions(limit - 1, state.settings.strictFlac) }) { Text("−") }
                    Text("$limit bài")
                    TextButton(enabled = limit < 6, onClick = { vm.setDownloadOptions(limit + 1, state.settings.strictFlac) }) { Text("+") }
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Chỉ tải FLAC", Modifier.weight(1f))
                    Switch(checked = state.settings.strictFlac, onCheckedChange = { vm.setDownloadOptions(limit, it) })
                }
            }
            for ((heading, batches) in listOf("Đang tải" to active, "Gần đây" to recent)) {
                if (batches.isEmpty()) continue
                item { Text(heading, style = MaterialTheme.typography.titleMedium) }
                for (batch in batches) {
                    val open = expanded == batch.key
                    val saved = batch.statuses.count { it == CollectionTrackStatus.SAVED }
                    val failed = batch.statuses.count { it == CollectionTrackStatus.FAILED }
                    val completed = saved + failed
                    item(key = batch.key) {
                        Card {
                            Column(Modifier.fillMaxWidth().padding(12.dp)) {
                                Row(
                                    Modifier.fillMaxWidth().clickable { expanded = if (open) null else batch.key },
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(batch.title, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                        val summary = when {
                                            batch.paused -> "Đã tạm dừng"
                                            batch.stopping && batch.active -> "Đang dừng"
                                            batch.stopping -> "Đã hủy"
                                            failed > 0 -> "$failed bài lỗi"
                                            !batch.active -> "Hoàn tất"
                                            CollectionTrackStatus.DOWNLOADING in batch.statuses -> "Đang tải"
                                            else -> "Đang chờ"
                                        }
                                        Text("$summary · $saved/${batch.tracks.size} bài đã lưu", style = MaterialTheme.typography.bodySmall)
                                    }
                                    Icon(if (open) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore, contentDescription = if (open) "Thu gọn" else "Xem danh sách bài")
                                }
                                Text("Nhận từ nguồn: ${batch.tracks.size + batch.duplicates} · Trùng ID: ${batch.duplicates} · Đã có trên máy: ${batch.existing}",
                                    style = MaterialTheme.typography.bodySmall)
                                if (batch.active) {
                                    Spacer(Modifier.height(8.dp))
                                    LinearProgressIndicator(progress = { completed.toFloat() / batch.tracks.size }, modifier = Modifier.fillMaxWidth())
                                    if (!batch.stopping) {
                                        Row {
                                            TextButton(onClick = { vm.pauseCollection(batch.key, !batch.paused) }) {
                                                Text(if (batch.paused) "Tiếp tục" else "Tạm dừng")
                                            }
                                            TextButton(onClick = { vm.requestCancelCollectionDownload(batch.key) }) { Text("Hủy tải xuống") }
                                        }
                                    }
                                } else if (batch.stopping || failed > 0) {
                                    TextButton(onClick = { vm.retryCollectionDownload(batch.key) }) { Text("Tải lại bài còn thiếu") }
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
                                CollectionTrackStatus.FAILED -> "Tải thất bại"
                                CollectionTrackStatus.CANCELLED -> "Đã hủy"
                            }
                            ListItem(
                                headlineContent = { Text(track.title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                                supportingContent = {
                                    val details = state.transferDetails[track.id]?.takeIf {
                                        status == CollectionTrackStatus.DOWNLOADING || status == CollectionTrackStatus.SAVED || status == CollectionTrackStatus.FAILED
                                    }
                                    Text(if (details == null) label else "$label · $details")
                                }
                            )
                        }
                    }
                }
            }
            if (state.downloadedTracks.isNotEmpty()) {
                item { Text("Đã lưu trên thiết bị", style = MaterialTheme.typography.titleMedium) }
                items(state.downloadedTracks, key = { "offline/${it.id}" }) { track ->
                    ListItem(
                        modifier = Modifier.clickable { vm.playQueue(state.downloadedTracks, state.downloadedTracks.indexOf(track)) },
                        headlineContent = { Text(track.title, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                    )
                }
            } else if (active.isEmpty() && recent.isEmpty()) {
                item { Text("Chưa có bản tải xuống. Mở một playlist và chọn Tải playlist.") }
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
}

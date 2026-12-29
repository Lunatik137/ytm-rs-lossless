package com.ytmrs.lossless.ui

import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.VerticalPager
import androidx.compose.foundation.pager.rememberPagerState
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
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel
import kotlinx.coroutines.launch
import kotlin.math.roundToLong

@Composable
private fun VideoPreview(url: String, modifier: Modifier) {
    val context = androidx.compose.ui.platform.LocalContext.current
    val owner = androidx.lifecycle.compose.LocalLifecycleOwner.current
    val player = remember(url, owner) {
        androidx.media3.exoplayer.ExoPlayer.Builder(context).build().apply {
            volume = 0f
            repeatMode = androidx.media3.common.Player.REPEAT_MODE_ONE
            setMediaItem(androidx.media3.common.MediaItem.fromUri(url))
            prepare()
        }
    }
    DisposableEffect(player, owner) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, _ ->
            player.playWhenReady = owner.lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)
        }
        owner.lifecycle.addObserver(observer)
        onDispose { owner.lifecycle.removeObserver(observer); player.release() }
    }
    key(url, owner) {
        androidx.compose.ui.viewinterop.AndroidView(
            factory = { ctx -> android.view.TextureView(ctx).also { player.setVideoTextureView(it) } },
            modifier = modifier
        )
    }
}

private enum class PodcastFeedTab(val label: String) {
    DISCOVERY("Khám phá"),
    FOLLOWING("Đang theo dõi"),
    DOWNLOADED("Đã tải")
}

private enum class PodcastPlayerTab(val label: String) {
    PLAYER("Phát"),
    TRANSCRIPT("Lời thoại"),
    QUEUE("Hàng đợi")
}

private enum class PodcastShowTab(val label: String) {
    EPISODES("Tập"),
    ABOUT("Giới thiệu"),
    SIMILAR("Tương tự")
}

/**
 * Clean, virtualized Spotify Podcast Feed embedded cleanly inside Spotify Home's LazyColumn
 * (or rendered standalone). Zero nested forEach loops, single compact filter bar,
 * artwork-tinted glass episode cards, 16:9 video cards, and Shorts teaser strip.
 */
@Composable
fun SpotifyPodcastFeedContent(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: Dp = 156.dp
) {
    var feedTab by remember { mutableStateOf(PodcastFeedTab.DISCOVERY) }
    val feed = state.podcastFeed
    val accent = AppColors.SpotifyGreen

    LaunchedEffect(feedTab) {
        if (feedTab == PodcastFeedTab.DISCOVERY && feed.episodes.isEmpty() && feed.shows.isEmpty()) {
            vm.loadPodcastFeed()
        } else if (feedTab == PodcastFeedTab.FOLLOWING && state.podcastFollowing.isEmpty()) {
            vm.loadPodcastFollowing()
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(top = 4.dp, bottom = bottomPadding),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Single clean filter row (no 4 stacked bars, no exposed dev Audit button)
        item {
            LazyRow(
                contentPadding = PaddingValues(horizontal = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                items(PodcastFeedTab.entries) { tab ->
                    val active = feedTab == tab
                    Surface(
                        shape = RoundedCornerShape(50),
                        color = if (active) accent else Color.White.copy(alpha = 0.09f),
                        modifier = Modifier.clickable { feedTab = tab }
                    ) {
                        val text = if (tab == PodcastFeedTab.DOWNLOADED && state.podcastDownloadedEntries.isNotEmpty()) {
                            "${tab.label} (${state.podcastDownloadedEntries.size})"
                        } else tab.label
                        Text(
                            text = text,
                            color = if (active) Color(0xFF07140B) else Color.White,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp)
                        )
                    }
                }
            }
        }

        if (state.podcastLoading && feed.episodes.isEmpty() && feedTab == PodcastFeedTab.DISCOVERY) {
            item {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(top = 64.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp)
                    Text("Đang tải podcast…", color = AppColors.TextSecondary, fontSize = 13.5.sp)
                }
            }
        }

        when (feedTab) {
            PodcastFeedTab.DISCOVERY -> {
                if (state.podcastRecent.isNotEmpty()) {
                    item { Text("Nghe gần đây", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold,
                        modifier = Modifier.padding(horizontal = 16.dp)) }
                    item {
                        LazyRow(contentPadding = PaddingValues(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            items(state.podcastRecent, key = { it.id }) { ep ->
                                Row(Modifier.width(226.dp).clip(RoundedCornerShape(12.dp)).background(Color.White.copy(alpha = 0.08f))
                                    .clickable { vm.playPodcastEpisode(ep) }.padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                    AsyncImage(model = ep.artwork ?: ep.show?.artwork, contentDescription = null,
                                        contentScale = ContentScale.Crop, modifier = Modifier.size(48.dp).clip(RoundedCornerShape(8.dp)))
                                    Text(ep.title, color = Color.White, maxLines = 2, overflow = TextOverflow.Ellipsis,
                                        fontSize = 13.sp, modifier = Modifier.padding(start = 10.dp))
                                }
                            }
                        }
                    }
                }
                if (feed.shows.isNotEmpty()) {
                    item {
                        Text(
                            "Chương trình nổi bật",
                            color = Color.White,
                            fontSize = 19.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 2.dp)
                        )
                    }
                    item {
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp)
                        ) {
                            items(feed.shows.take(14), key = { it.id }) { show ->
                                PodcastShowChipCard(show) { vm.openPodcastShow(show) }
                            }
                        }
                    }
                }

                // Shorts teaser strip (opens real VerticalPager Shorts screen)
                val shortsPool = feed.episodes.filter { it.hasVideo }.ifEmpty { feed.episodes.take(10) }
                if (shortsPool.isNotEmpty()) {
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Text("Podcast Shorts", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold)
                            Text(
                                "Xem tất cả",
                                color = accent,
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.clickable { vm.openPodcastShorts(shortsPool, 0) }
                            )
                        }
                    }
                    item {
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            itemsIndexed(shortsPool.take(10), key = { _, e -> "short-${e.id}" }) { idx, ep ->
                                Box(
                                    modifier = Modifier
                                        .width(122.dp)
                                        .height(190.dp)
                                        .clip(RoundedCornerShape(14.dp))
                                        .background(Color(0xFF1A1D26))
                                        .clickable { vm.openPodcastShorts(shortsPool, idx) }
                                ) {
                                    AsyncImage(
                                        model = YtmEngine.upscaleThumb(ep.videoArtwork ?: ep.artwork ?: ep.show?.artwork, 544),
                                        contentDescription = ep.title,
                                        contentScale = ContentScale.Crop,
                                        modifier = Modifier.fillMaxSize()
                                    )
                                    Box(
                                        modifier = Modifier
                                            .fillMaxSize()
                                            .background(
                                                Brush.verticalGradient(
                                                    listOf(Color.Transparent, Color.Black.copy(alpha = 0.80f))
                                                )
                                            )
                                    )
                                    Surface(
                                        shape = CircleShape,
                                        color = Color.Black.copy(alpha = 0.45f),
                                        modifier = Modifier.align(Alignment.TopEnd).padding(8.dp).size(26.dp)
                                    ) {
                                        Box(contentAlignment = Alignment.Center) {
                                            Icon(Icons.Rounded.PlayArrow, null, tint = Color.White, modifier = Modifier.size(16.dp))
                                        }
                                    }
                                    Text(
                                        ep.title,
                                        color = Color.White,
                                        fontSize = 11.5.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.align(Alignment.BottomStart).padding(9.dp)
                                    )
                                }
                            }
                        }
                    }
                }

                if (feed.episodes.isNotEmpty()) {
                    item {
                        Text(
                            "Tập mới nhất & đề xuất",
                            color = Color.White,
                            fontSize = 19.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 2.dp)
                        )
                    }
                    items(feed.episodes, key = { it.id }) { ep ->
                        if (ep.hasVideo) {
                            VideoPodcastEpisodeCard(
                                episode = ep,
                                isActive = state.podcastActiveEpisode?.id == ep.id,
                                isPlaying = state.podcastActiveEpisode?.id == ep.id && state.isPlaying,
                                isDownloaded = ep.id in state.podcastDownloadedIds,
                                downloadProgress = state.podcastDownloadProgress[ep.id],
                                onPlay = { vm.playPodcastEpisode(ep) },
                                onOpenShow = { ep.show?.let { vm.openPodcastShow(it) } },
                                onDownload = { vm.downloadPodcastEpisode(ep) },
                                onDeleteDownload = { vm.deletePodcastDownload(ep.id) },
                                onEnqueue = { vm.enqueuePodcastEpisode(ep) }
                            )
                        } else {
                            GlassPodcastEpisodeCard(
                                episode = ep,
                                isActive = state.podcastActiveEpisode?.id == ep.id,
                                isPlaying = state.podcastActiveEpisode?.id == ep.id && state.isPlaying,
                                isDownloaded = ep.id in state.podcastDownloadedIds,
                                downloadProgress = state.podcastDownloadProgress[ep.id],
                                onPlay = { vm.playPodcastEpisode(ep) },
                                onOpenShow = { ep.show?.let { vm.openPodcastShow(it) } },
                                onDownload = { vm.downloadPodcastEpisode(ep) },
                                onDeleteDownload = { vm.deletePodcastDownload(ep.id) },
                                onEnqueue = { vm.enqueuePodcastEpisode(ep) }
                            )
                        }
                    }
                }
            }

            PodcastFeedTab.FOLLOWING -> {
                if (state.podcastFollowing.isEmpty()) {
                    item {
                        EmptyPodcastState(
                            icon = Icons.Rounded.Podcasts,
                            title = if (state.spotifySignedIn) "Chưa theo dõi chương trình nào" else "Đăng nhập Spotify để đồng bộ Podcast",
                            subtitle = "Khám phá các podcast nổi bật và nhấn Theo dõi để cập nhật tập mới."
                        )
                    }
                } else {
                    items(state.podcastFollowing, key = { "fol-${it.id}" }) { show ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 16.dp)
                                .clip(RoundedCornerShape(14.dp))
                                .background(Color.White.copy(alpha = 0.06f))
                                .clickable { vm.openPodcastShow(show) }
                                .padding(10.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            AsyncImage(
                                model = YtmEngine.upscaleThumb(show.artwork, 320),
                                contentDescription = show.title,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(64.dp).clip(RoundedCornerShape(10.dp)).background(Color(0xFF1F232E))
                            )
                            Spacer(Modifier.width(12.dp))
                            Column(Modifier.weight(1f)) {
                                Text(show.title, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Text(show.publisher.ifBlank { "Podcast" }, color = AppColors.TextSecondary, fontSize = 12.5.sp, maxLines = 1)
                            }
                            Icon(Icons.Rounded.ChevronRight, null, tint = AppColors.TextSecondary)
                        }
                    }
                }
            }

            PodcastFeedTab.DOWNLOADED -> {
                if (state.podcastDownloadedEntries.isEmpty()) {
                    item {
                        EmptyPodcastState(
                            icon = Icons.Rounded.CloudDownload,
                            title = "Chưa có tập podcast offline",
                            subtitle = "Nhấn biểu tượng tải xuống trên bất kỳ tập nào để nghe không cần mạng."
                        )
                    }
                } else {
                    items(state.podcastDownloadedEntries, key = { "dl-${it.episode.id}" }) { entry ->
                        GlassPodcastEpisodeCard(
                            episode = entry.episode,
                            isActive = state.podcastActiveEpisode?.id == entry.episode.id,
                            isPlaying = state.podcastActiveEpisode?.id == entry.episode.id && state.isPlaying,
                            isDownloaded = true,
                            downloadProgress = null,
                            sizeLabel = formatBytesCompact(entry.sizeBytes),
                            onPlay = { vm.playPodcastEpisode(entry.episode) },
                            onOpenShow = { entry.episode.show?.let { vm.openPodcastShow(it) } },
                            onDownload = {},
                            onDeleteDownload = { vm.deletePodcastDownload(entry.episode.id) },
                            onEnqueue = { vm.enqueuePodcastEpisode(entry.episode) }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun PodcastShowChipCard(show: SpotifyPodcastShow, onClick: () -> Unit) {
    Column(
        modifier = Modifier
            .width(136.dp)
            .clickable(onClick = onClick)
    ) {
        AsyncImage(
            model = YtmEngine.upscaleThumb(show.artwork, 420),
            contentDescription = show.title,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(136.dp)
                .shadow(8.dp, RoundedCornerShape(14.dp))
                .clip(RoundedCornerShape(14.dp))
                .background(Color(0xFF1F222C))
        )
        Spacer(Modifier.height(6.dp))
        Text(show.title, color = Color.White, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(show.publisher.ifBlank { "Podcast" }, color = AppColors.TextSecondary, fontSize = 11.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun GlassPodcastEpisodeCard(
    episode: SpotifyPodcastEpisode,
    isActive: Boolean,
    isPlaying: Boolean,
    isDownloaded: Boolean,
    downloadProgress: Float?,
    sizeLabel: String? = null,
    onPlay: () -> Unit,
    onOpenShow: () -> Unit,
    onDownload: () -> Unit,
    onDeleteDownload: () -> Unit,
    onEnqueue: () -> Unit
) {
    var menuOpen by remember { mutableStateOf(false) }
    val accent = AppColors.SpotifyGreen
    Surface(
        shape = RoundedCornerShape(18.dp),
        color = if (isActive) accent.copy(alpha = 0.14f) else Color.White.copy(alpha = 0.06f),
        border = BorderStroke(1.dp, if (isActive) accent.copy(alpha = 0.35f) else Color.White.copy(alpha = 0.09f)),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
            .animateContentSize()
            .clickable(onClick = onPlay)
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(episode.artwork ?: episode.show?.artwork, 420),
                    contentDescription = episode.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .size(76.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(Color(0xFF1F222C))
                )
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Text(
                        episode.show?.title ?: "Podcast",
                        color = accent,
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.clickable(onClick = onOpenShow)
                    )
                    Text(
                        episode.title,
                        color = Color.White,
                        fontSize = 14.5.sp,
                        fontWeight = FontWeight.Bold,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        buildString {
                            if (episode.releaseDate.isNotBlank()) append(episode.releaseDate)
                            if (episode.durationMs > 0L) {
                                if (isNotEmpty()) append(" · ")
                                append(fmtPodcastDur(episode.durationMs))
                            }
                            if (!sizeLabel.isNullOrBlank()) append(" · $sizeLabel")
                        },
                        color = AppColors.TextSecondary,
                        fontSize = 11.5.sp,
                        maxLines = 1
                    )
                }
            }
            if (episode.description.isNotBlank()) {
                Text(
                    episode.description,
                    color = AppColors.TextSecondary,
                    fontSize = 12.sp,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    CircularDownloadButton(
                        progress = downloadProgress,
                        isDownloaded = isDownloaded,
                        accent = accent
                    ) {
                        if (isDownloaded) onDeleteDownload() else onDownload()
                    }
                    Box {
                        IconButton(onClick = { menuOpen = true }, modifier = Modifier.size(34.dp)) {
                            Icon(Icons.Rounded.MoreVert, contentDescription = "Thêm", tint = AppColors.TextSecondary, modifier = Modifier.size(19.dp))
                        }
                        DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                            DropdownMenuItem(
                                text = { Text("Thêm vào hàng đợi") },
                                leadingIcon = { Icon(Icons.Rounded.QueuePlayNext, null) },
                                onClick = { menuOpen = false; onEnqueue() }
                            )
                            if (episode.show != null) {
                                DropdownMenuItem(
                                    text = { Text("Xem chương trình") },
                                    leadingIcon = { Icon(Icons.Rounded.Podcasts, null) },
                                    onClick = { menuOpen = false; onOpenShow() }
                                )
                            }
                            DropdownMenuItem(
                                text = { Text(if (isDownloaded) "Xóa bản tải offline" else "Tải offline") },
                                leadingIcon = { Icon(if (isDownloaded) Icons.Rounded.DeleteOutline else Icons.Rounded.Download, null) },
                                onClick = { menuOpen = false; if (isDownloaded) onDeleteDownload() else onDownload() }
                            )
                        }
                    }
                }
                Surface(
                    shape = CircleShape,
                    color = accent,
                    modifier = Modifier.size(40.dp).clickable(onClick = onPlay)
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            if (isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                            contentDescription = "Phát",
                            tint = Color(0xFF07140B),
                            modifier = Modifier.size(24.dp)
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun VideoPodcastEpisodeCard(
    episode: SpotifyPodcastEpisode,
    isActive: Boolean,
    isPlaying: Boolean,
    isDownloaded: Boolean,
    downloadProgress: Float?,
    onPlay: () -> Unit,
    onOpenShow: () -> Unit,
    onDownload: () -> Unit,
    onDeleteDownload: () -> Unit,
    onEnqueue: () -> Unit
) {
    val accent = AppColors.SpotifyGreen
    Surface(
        shape = RoundedCornerShape(18.dp),
        color = Color.White.copy(alpha = 0.06f),
        border = BorderStroke(1.dp, if (isActive) accent.copy(alpha = 0.4f) else Color.White.copy(alpha = 0.1f)),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
            .clickable(onClick = onPlay)
    ) {
        Column {
            Box(modifier = Modifier.fillMaxWidth().aspectRatio(16f / 9f).background(Color(0xFF14161E))) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(episode.videoArtwork ?: episode.artwork ?: episode.show?.artwork, 720),
                    contentDescription = episode.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
                Box(
                    modifier = Modifier.fillMaxSize().background(
                        Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.65f)))
                    )
                )
                Surface(
                    shape = RoundedCornerShape(6.dp),
                    color = Color.Black.copy(alpha = 0.68f),
                    modifier = Modifier.align(Alignment.TopStart).padding(10.dp)
                ) {
                    Text("VIDEO", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(horizontal = 7.dp, vertical = 3.dp))
                }
                Surface(
                    shape = CircleShape,
                    color = accent,
                    modifier = Modifier.align(Alignment.Center).size(50.dp)
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(if (isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow, null, tint = Color(0xFF07140B), modifier = Modifier.size(30.dp))
                    }
                }
                if (episode.durationMs > 0L) {
                    Surface(
                        shape = RoundedCornerShape(6.dp),
                        color = Color.Black.copy(alpha = 0.68f),
                        modifier = Modifier.align(Alignment.BottomEnd).padding(10.dp)
                    ) {
                        Text(fmtPodcastDur(episode.durationMs), color = Color.White, fontSize = 11.sp, modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp))
                    }
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth().padding(12.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(Modifier.weight(1f)) {
                    Text(
                        episode.show?.title ?: "Video Podcast",
                        color = accent,
                        fontSize = 11.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.clickable(onClick = onOpenShow)
                    )
                    Text(episode.title, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 14.5.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                CircularDownloadButton(downloadProgress, isDownloaded, accent) {
                    if (isDownloaded) onDeleteDownload() else onDownload()
                }
                IconButton(onClick = onEnqueue, modifier = Modifier.size(34.dp)) {
                    Icon(Icons.Rounded.QueuePlayNext, contentDescription = "Thêm vào hàng đợi", tint = AppColors.TextSecondary, modifier = Modifier.size(20.dp))
                }
            }
        }
    }
}

/** Dynamic artwork-tinted Show Detail Screen with 3 tabs (Tập / Giới thiệu / Tương tự). */
@Composable
fun SpotifyPodcastShowScreen(
    show: SpotifyPodcastShow,
    state: AppUiState,
    vm: PlayerViewModel,
    onBack: () -> Unit
) {
    var tab by remember { mutableStateOf(PodcastShowTab.EPISODES) }
    val accent = AppColors.SpotifyGreen
    val bgBase = MaterialTheme.colorScheme.background

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(bgBase)
            .background(Brush.verticalGradient(listOf(accent.copy(alpha = 0.25f), bgBase, bgBase)))
            .statusBarsPadding()
    ) {
        Column(Modifier.fillMaxSize()) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Surface(shape = CircleShape, color = Color.White.copy(alpha = 0.12f), modifier = Modifier.size(38.dp)) {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White, modifier = Modifier.size(20.dp))
                    }
                }
                Spacer(Modifier.weight(1f))
                Button(
                    onClick = { vm.toggleFollowPodcastShow(show) },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (state.podcastShowFollowing) Color.White.copy(alpha = 0.15f) else accent
                    ),
                    shape = RoundedCornerShape(50),
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)
                ) {
                    Text(
                        if (state.podcastShowFollowing) "Đang theo dõi" else "Theo dõi",
                        color = if (state.podcastShowFollowing) Color.White else Color(0xFF07140B),
                        fontWeight = FontWeight.Bold,
                        fontSize = 13.sp
                    )
                }
            }

            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(bottom = 156.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                item {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        AsyncImage(
                            model = YtmEngine.upscaleThumb(show.artwork, 640),
                            contentDescription = show.title,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier
                                .size(172.dp)
                                .shadow(18.dp, RoundedCornerShape(18.dp))
                                .clip(RoundedCornerShape(18.dp))
                                .background(Color(0xFF1F222C))
                        )
                        Text(show.title, color = Color.White, fontSize = 22.sp, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
                        Text(show.publisher.ifBlank { "Podcast" }, color = AppColors.TextSecondary, fontSize = 13.5.sp)
                    }
                }
                item {
                    TabRow(
                        selectedTabIndex = tab.ordinal,
                        containerColor = Color.Transparent,
                        contentColor = accent
                    ) {
                        PodcastShowTab.entries.forEach { t ->
                            Tab(
                                selected = tab == t,
                                onClick = { tab = t },
                                text = { Text(t.label, fontWeight = FontWeight.SemiBold, fontSize = 13.5.sp) }
                            )
                        }
                    }
                }
                when (tab) {
                    PodcastShowTab.EPISODES -> {
                        if (state.podcastShowLoading && state.podcastShowEpisodes.isEmpty()) {
                            item {
                                Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                                    CircularProgressIndicator(color = accent)
                                }
                            }
                        } else {
                            items(state.podcastShowEpisodes, key = { it.id }) { ep ->
                                GlassPodcastEpisodeCard(
                                    episode = ep,
                                    isActive = state.podcastActiveEpisode?.id == ep.id,
                                    isPlaying = state.podcastActiveEpisode?.id == ep.id && state.isPlaying,
                                    isDownloaded = ep.id in state.podcastDownloadedIds,
                                    downloadProgress = state.podcastDownloadProgress[ep.id],
                                    onPlay = { vm.playPodcastEpisode(ep) },
                                    onOpenShow = {},
                                    onDownload = { vm.downloadPodcastEpisode(ep) },
                                    onDeleteDownload = { vm.deletePodcastDownload(ep.id) },
                                    onEnqueue = { vm.enqueuePodcastEpisode(ep) }
                                )
                            }
                        }
                    }
                    PodcastShowTab.ABOUT -> {
                        item {
                            Text(
                                show.description.ifBlank { "Chưa có mô tả chi tiết cho chương trình này." },
                                color = Color.White.copy(alpha = 0.88f),
                                fontSize = 14.sp,
                                lineHeight = 22.sp,
                                modifier = Modifier.padding(horizontal = 20.dp, vertical = 8.dp)
                            )
                        }
                    }
                    PodcastShowTab.SIMILAR -> {
                        val similar = state.podcastFeed.shows.filter { it.id != show.id }.take(10)
                        items(similar, key = { "sim-${it.id}" }) { s ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp)
                                    .clip(RoundedCornerShape(12.dp))
                                    .background(Color.White.copy(alpha = 0.05f))
                                    .clickable { vm.openPodcastShow(s) }
                                    .padding(10.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                AsyncImage(
                                    model = YtmEngine.upscaleThumb(s.artwork, 256),
                                    contentDescription = s.title,
                                    contentScale = ContentScale.Crop,
                                    modifier = Modifier.size(52.dp).clip(RoundedCornerShape(8.dp))
                                )
                                Spacer(Modifier.width(12.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(s.title, color = Color.White, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(s.publisher, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/** Real swipeable VerticalPager Shorts screen (NO static Prev/Next buttons!). */
@Composable
fun SpotifyPodcastShortsScreen(
    episodes: List<SpotifyPodcastEpisode>,
    startIndex: Int,
    state: AppUiState,
    vm: PlayerViewModel,
    onClose: () -> Unit
) {
    if (episodes.isEmpty()) return
    val pagerState = rememberPagerState(initialPage = startIndex.coerceIn(0, episodes.lastIndex)) { episodes.size }
    val accent = AppColors.SpotifyGreen

    Box(Modifier.fillMaxSize().background(Color.Black)) {
        VerticalPager(state = pagerState, modifier = Modifier.fillMaxSize()) { page ->
            val ep = episodes[page]
            Box(Modifier.fillMaxSize()) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(ep.videoArtwork ?: ep.artwork ?: ep.show?.artwork, 1080),
                    contentDescription = ep.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
                if (page == pagerState.settledPage) {
                    ep.shortVideoURL?.takeIf { it.startsWith("https://") }?.let {
                        VideoPreview(it, Modifier.fillMaxWidth().aspectRatio(16f / 9f).align(Alignment.Center))
                    }
                }
                Box(
                    modifier = Modifier.fillMaxSize().background(
                        Brush.verticalGradient(
                            listOf(Color.Black.copy(alpha = 0.4f), Color.Transparent, Color.Black.copy(alpha = 0.88f))
                        )
                    )
                )
                // Right-side floating action pills
                Column(
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .navigationBarsPadding()
                        .padding(end = 14.dp, bottom = 92.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(18.dp)
                ) {
                    ShortsFloatingAction(Icons.Rounded.PlayArrow, "Phát tập") {
                        onClose()
                        vm.playPodcastEpisode(ep)
                    }
                    ShortsFloatingAction(
                        if (ep.id in state.podcastDownloadedIds) Icons.Rounded.DownloadDone else Icons.Rounded.Download,
                        if (ep.id in state.podcastDownloadedIds) "Đã tải" else "Tải"
                    ) {
                        if (ep.id in state.podcastDownloadedIds) vm.deletePodcastDownload(ep.id)
                        else vm.downloadPodcastEpisode(ep)
                    }
                    ShortsFloatingAction(Icons.Rounded.QueuePlayNext, "Hàng đợi") {
                        vm.enqueuePodcastEpisode(ep)
                    }
                    ep.show?.let { show ->
                        ShortsFloatingAction(Icons.Rounded.Podcasts, "Show") {
                            onClose()
                            vm.openPodcastShow(show)
                        }
                    }
                }
                // Bottom info
                Column(
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .navigationBarsPadding()
                        .padding(start = 16.dp, end = 80.dp, bottom = 28.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Text(ep.show?.title ?: "Podcast", color = accent, fontSize = 13.sp, fontWeight = FontWeight.Bold)
                    Text(ep.title, color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (ep.description.isNotBlank()) {
                        Text(ep.description, color = Color.White.copy(alpha = 0.82f), fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                    Text("Vuốt lên / xuống để chuyển clip", color = Color.White.copy(alpha = 0.55f), fontSize = 11.sp)
                }
            }
        }
        Surface(
            shape = CircleShape,
            color = Color.Black.copy(alpha = 0.45f),
            modifier = Modifier
                .statusBarsPadding()
                .padding(14.dp)
                .size(40.dp)
                .align(Alignment.TopStart)
        ) {
            IconButton(onClick = onClose) {
                Icon(Icons.Rounded.Close, contentDescription = "Đóng", tint = Color.White)
            }
        }
    }
}

@Composable
private fun ShortsFloatingAction(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, onClick: () -> Unit) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.clickable(onClick = onClick)) {
        Surface(shape = CircleShape, color = Color.Black.copy(alpha = 0.45f), modifier = Modifier.size(46.dp)) {
            Box(contentAlignment = Alignment.Center) {
                Icon(icon, contentDescription = label, tint = Color.White, modifier = Modifier.size(24.dp))
            }
        }
        Spacer(Modifier.height(4.dp))
        Text(label, color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Medium)
    }
}

/** Full-screen 3-tab Podcast Player (Phát / Lời thoại w/ 1-tap snap / Hàng đợi) + Clip Editor sheet. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SpotifyPodcastPlayerSheet(
    episode: SpotifyPodcastEpisode,
    state: AppUiState,
    vm: PlayerViewModel,
    onDismiss: () -> Unit
) {
    val accent = AppColors.SpotifyGreen
    val bgBase = if (state.settings.themePreset == ThemePreset.AMOLED) Color.Black else Color(0xFF0A0C12)
    val tabs = PodcastPlayerTab.entries
    val pagerState = rememberPagerState(initialPage = 0) { tabs.size }
    val scope = rememberCoroutineScope()
    var dragFraction by remember { mutableStateOf<Float?>(null) }
    var showClipEditor by remember { mutableStateOf(false) }
    var showSpeedMenu by remember { mutableStateOf(false) }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(bgBase)
            .background(Brush.verticalGradient(listOf(accent.copy(alpha = 0.24f), bgBase, bgBase)))
            .statusBarsPadding()
            .navigationBarsPadding()
    ) {
        Column(Modifier.fillMaxSize()) {
            // Top bar
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                IconButton(onClick = onDismiss) {
                    Icon(Icons.Rounded.KeyboardArrowDown, contentDescription = "Thu gọn", tint = Color.White, modifier = Modifier.size(30.dp))
                }
                Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(episode.show?.title ?: "Spotify Podcast", color = AppColors.TextSecondary, fontSize = 11.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(tabs[pagerState.currentPage].label, color = Color.White, fontSize = 13.sp, fontWeight = FontWeight.Bold)
                }
                CircularDownloadButton(
                    progress = state.podcastDownloadProgress[episode.id],
                    isDownloaded = episode.id in state.podcastDownloadedIds,
                    accent = accent
                ) {
                    if (episode.id in state.podcastDownloadedIds) vm.deletePodcastDownload(episode.id)
                    else vm.downloadPodcastEpisode(episode)
                }
            }

            // Clean pill tab selector
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                tabs.forEachIndexed { idx, t ->
                    val active = pagerState.currentPage == idx
                    Surface(
                        shape = RoundedCornerShape(50),
                        color = if (active) Color.White.copy(alpha = 0.16f) else Color.Transparent,
                        modifier = Modifier.weight(1f).clickable { scope.launch { pagerState.animateScrollToPage(idx) } }
                    ) {
                        Text(
                            t.label,
                            color = if (active) Color.White else AppColors.TextSecondary,
                            fontSize = 12.5.sp,
                            fontWeight = FontWeight.SemiBold,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(vertical = 7.dp)
                        )
                    }
                }
            }

            HorizontalPager(state = pagerState, modifier = Modifier.weight(1f)) { page ->
                when (tabs[page]) {
                    PodcastPlayerTab.PLAYER -> {
                        Column(
                            modifier = Modifier.fillMaxSize().padding(horizontal = 24.dp, vertical = 12.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.SpaceBetween
                        ) {
                            Spacer(Modifier.height(4.dp))
                            val preview = episode.shortVideoURL?.takeIf { it.startsWith("https://") }
                            if (preview != null && pagerState.settledPage == 0 && state.isPlaying) {
                                VideoPreview(preview, Modifier.fillMaxWidth(0.84f).aspectRatio(16f / 9f).clip(RoundedCornerShape(22.dp)))
                            } else AsyncImage(
                                model = YtmEngine.upscaleThumb(episode.videoArtwork ?: episode.artwork ?: episode.show?.artwork, 1080),
                                contentDescription = episode.title,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier
                                    .fillMaxWidth(0.84f)
                                    .aspectRatio(if (episode.hasVideo) 16f / 9f else 1f)
                                    .shadow(24.dp, RoundedCornerShape(22.dp))
                                    .clip(RoundedCornerShape(22.dp))
                                    .background(Color(0xFF1A1D26))
                            )
                            Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                    Text(episode.title, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    Text(episode.show?.title ?: "Podcast", color = accent, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                                }
                                val sliderPos = dragFraction ?: state.progressFraction
                                Column {
                                    Slider(
                                        value = sliderPos,
                                        onValueChange = { dragFraction = it },
                                        onValueChangeFinished = {
                                            dragFraction?.let { vm.seekToFraction(it) }
                                            dragFraction = null
                                        },
                                        colors = SliderDefaults.colors(
                                            thumbColor = Color.White,
                                            activeTrackColor = accent,
                                            inactiveTrackColor = Color.White.copy(alpha = 0.22f)
                                        )
                                    )
                                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                        Text(fmtPodcastDur((sliderPos * state.durationMs).roundToLong()), color = AppColors.TextSecondary, fontSize = 12.sp)
                                        Text(fmtPodcastDur((state.durationMs.takeIf { it > 0L } ?: episode.durationMs)), color = AppColors.TextSecondary, fontSize = 12.sp)
                                    }
                                }
                                // True -15s / Play / +15s controls with matching 15s labels
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceEvenly,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.clickable { vm.seekPodcastByDelta(-15_000L) }) {
                                        Icon(Icons.Rounded.Replay10, contentDescription = "Lùi 15 giây", tint = Color.White, modifier = Modifier.size(30.dp))
                                        Text("-15s", color = AppColors.TextSecondary, fontSize = 10.sp)
                                    }
                                    Surface(
                                        shape = CircleShape,
                                        color = accent,
                                        modifier = Modifier.size(66.dp).clickable { vm.togglePlayPause() }
                                    ) {
                                        Box(contentAlignment = Alignment.Center) {
                                            if (state.isResolving || state.isBuffering) {
                                                CircularProgressIndicator(color = Color(0xFF07140B), strokeWidth = 3.dp, modifier = Modifier.size(28.dp))
                                            } else {
                                                Icon(
                                                    if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                                                    contentDescription = "Phát/Tạm dừng",
                                                    tint = Color(0xFF07140B),
                                                    modifier = Modifier.size(38.dp)
                                                )
                                            }
                                        }
                                    }
                                    Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.clickable { vm.seekPodcastByDelta(15_000L) }) {
                                        Icon(Icons.Rounded.Forward10, contentDescription = "Tua tới 15 giây", tint = Color.White, modifier = Modifier.size(30.dp))
                                        Text("+15s", color = AppColors.TextSecondary, fontSize = 10.sp)
                                    }
                                }
                                // Speed + Clip + Show actions
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceEvenly,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Box {
                                        TextButton(onClick = { showSpeedMenu = true }) {
                                            Text("${"%.2g".format(state.podcastSpeed)}x", color = Color.White, fontWeight = FontWeight.Bold)
                                        }
                                        DropdownMenu(expanded = showSpeedMenu, onDismissRequest = { showSpeedMenu = false }) {
                                            listOf(0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f, 2.5f).forEach { spd ->
                                                DropdownMenuItem(
                                                    text = { Text("${"%.2g".format(spd)}x") },
                                                    onClick = { showSpeedMenu = false; vm.setPodcastSpeed(spd) }
                                                )
                                            }
                                        }
                                    }
                                    TextButton(onClick = { showClipEditor = true }) {
                                        Icon(Icons.Rounded.ContentCut, null, tint = Color.White, modifier = Modifier.size(18.dp))
                                        Spacer(Modifier.width(5.dp))
                                        Text("Cắt clip", color = Color.White, fontSize = 13.sp)
                                    }
                                    episode.show?.let { s ->
                                        TextButton(onClick = { onDismiss(); vm.openPodcastShow(s) }) {
                                            Icon(Icons.Rounded.Podcasts, null, tint = Color.White, modifier = Modifier.size(18.dp))
                                            Spacer(Modifier.width(5.dp))
                                            Text("Show", color = Color.White, fontSize = 13.sp)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    PodcastPlayerTab.TRANSCRIPT -> {
                        val cues = state.podcastTranscriptCues
                        val listState = rememberLazyListState()
                        val posSec = (state.positionMs / 1000.0) + state.podcastTranscriptOffsetSec
                        val activeIdx = remember(cues, posSec) {
                            cues.indexOfLast { posSec >= it.start }
                        }
                        LaunchedEffect(activeIdx) {
                            if (activeIdx >= 0) {
                                runCatching { listState.animateScrollToItem((activeIdx - 2).coerceAtLeast(0)) }
                            }
                        }
                        Column(Modifier.fillMaxSize().padding(horizontal = 20.dp)) {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween
                            ) {
                                Text(
                                    "Lệch: ${"%.1f".format(state.podcastTranscriptOffsetSec)}s",
                                    color = AppColors.TextSecondary,
                                    fontSize = 12.sp
                                )
                                FilledTonalButton(
                                    enabled = activeIdx >= 0,
                                    onClick = {
                                        cues.getOrNull(activeIdx)?.let { vm.snapPodcastTranscriptHere(it.start) }
                                    },
                                    shape = RoundedCornerShape(50)
                                ) {
                                    Icon(Icons.Rounded.Sync, null, modifier = Modifier.size(16.dp))
                                    Spacer(Modifier.width(5.dp))
                                    Text("Khớp lời tại đây", fontSize = 12.sp)
                                }
                            }
                            if (cues.isEmpty()) {
                                EmptyPodcastState(
                                    icon = Icons.Rounded.SubtitlesOff,
                                    title = "Chưa có lời thoại",
                                    subtitle = "Tập này chưa có phụ đề từ Spotify hoặc RSS."
                                )
                            } else {
                                LazyColumn(
                                    state = listState,
                                    contentPadding = PaddingValues(vertical = 12.dp),
                                    verticalArrangement = Arrangement.spacedBy(10.dp)
                                ) {
                                    itemsIndexed(cues) { idx, cue ->
                                        val isCur = idx == activeIdx
                                        Surface(
                                            shape = RoundedCornerShape(12.dp),
                                            color = if (isCur) accent.copy(alpha = 0.16f) else Color.Transparent,
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clickable { vm.seekPodcastCue(cue.start) }
                                        ) {
                                            Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                                                if (!isCur) TextButton(onClick = { vm.snapPodcastTranscriptHere(cue.start) }) {
                                                    Text("Khớp dòng này", fontSize = 11.sp, color = accent)
                                                }
                                                Text(
                                                    fmtPodcastDur((cue.start * 1000.0).roundToLong()),
                                                    color = if (isCur) accent else AppColors.TextSecondary,
                                                    fontSize = 11.sp,
                                                    fontWeight = FontWeight.SemiBold
                                                )
                                                Text(
                                                    cue.text,
                                                    color = if (isCur) Color.White else Color.White.copy(alpha = 0.65f),
                                                    fontSize = if (isCur) 16.sp else 14.5.sp,
                                                    fontWeight = if (isCur) FontWeight.Bold else FontWeight.Normal,
                                                    lineHeight = 22.sp
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    PodcastPlayerTab.QUEUE -> {
                        val queue = state.podcastQueue
                        if (queue.isEmpty()) {
                            EmptyPodcastState(
                                icon = Icons.Rounded.QueueMusic,
                                title = "Hàng đợi podcast trống",
                                subtitle = "Thêm tập từ menu ⋮ của bất kỳ tập nào."
                            )
                        } else {
                            LazyColumn(
                                contentPadding = PaddingValues(16.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                itemsIndexed(queue, key = { idx, e -> "pq-${e.id}-$idx" }) { idx, ep ->
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(12.dp))
                                            .background(Color.White.copy(alpha = 0.06f))
                                            .clickable { vm.playPodcastEpisode(ep) }
                                            .padding(10.dp),
                                        verticalAlignment = Alignment.CenterVertically
                                    ) {
                                        AsyncImage(
                                            model = YtmEngine.upscaleThumb(ep.artwork ?: ep.show?.artwork, 256),
                                            contentDescription = ep.title,
                                            contentScale = ContentScale.Crop,
                                            modifier = Modifier.size(46.dp).clip(RoundedCornerShape(8.dp))
                                        )
                                        Spacer(Modifier.width(10.dp))
                                        Column(Modifier.weight(1f)) {
                                            Text(ep.title, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                            Text(ep.show?.title ?: "Podcast", color = AppColors.TextSecondary, fontSize = 11.5.sp, maxLines = 1)
                                        }
                                        if (idx > 0) {
                                            IconButton(onClick = { vm.movePodcastQueue(idx, idx - 1) }, modifier = Modifier.size(28.dp)) {
                                                Icon(Icons.Rounded.KeyboardArrowUp, null, tint = AppColors.TextSecondary)
                                            }
                                        }
                                        if (idx + 1 < queue.size) {
                                            IconButton(onClick = { vm.movePodcastQueue(idx, idx + 1) }, modifier = Modifier.size(28.dp)) {
                                                Icon(Icons.Rounded.KeyboardArrowDown, null, tint = AppColors.TextSecondary)
                                            }
                                        }
                                        IconButton(onClick = { vm.removePodcastQueueAt(idx) }, modifier = Modifier.size(28.dp)) {
                                            Icon(Icons.Rounded.Close, null, tint = Color(0xFFFF7A7A), modifier = Modifier.size(17.dp))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (showClipEditor) {
        val durSec = ((state.durationMs.takeIf { it > 0L } ?: episode.durationMs) / 1000.0).coerceAtLeast(2.0)
        val initialStart = (state.positionMs / 1000.0).coerceIn(0.0, durSec - 2.0)
        val saved = remember(episode.id) { vm.savedClip(episode.id) }?.takeIf { it.end <= durSec && it.start >= 0 && it.end > it.start }
        var startSec by remember(episode.id) { mutableStateOf(saved?.start?.toDouble() ?: initialStart) }
        var endSec by remember(episode.id) { mutableStateOf(saved?.end?.toDouble() ?: (initialStart + 30.0).coerceAtMost(durSec)) }
        ModalBottomSheet(
            onDismissRequest = { showClipEditor = false },
            containerColor = Color(0xFF151821)
        ) {
            Column(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 28.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Text("Cắt đoạn Podcast", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                Text("Đoạn chọn: ${fmtPodcastDur((startSec * 1000).roundToLong())} → ${fmtPodcastDur((endSec * 1000).roundToLong())}", color = accent, fontWeight = FontWeight.SemiBold)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Text("Bắt đầu", color = Color.White)
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilledTonalButton(onClick = { startSec = (startSec - 1.0).coerceAtLeast(0.0) }) { Text("-1s") }
                        FilledTonalButton(onClick = { startSec = (startSec + 1.0).coerceAtMost(endSec - 2.0) }) { Text("+1s") }
                    }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Text("Kết thúc", color = Color.White)
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilledTonalButton(onClick = { endSec = (endSec - 1.0).coerceAtLeast(startSec + 2.0) }) { Text("-1s") }
                        FilledTonalButton(onClick = { endSec = (endSec + 1.0).coerceAtMost(durSec) }) { Text("+1s") }
                    }
                }
                TextButton(onClick = { vm.saveClip(episode.id, startSec.toInt(), endSec.toInt()) }) {
                    Text("Lưu đoạn trên máy", color = accent)
                }
                Button(
                    onClick = {
                        vm.previewPodcastClip((startSec * 1000.0).roundToLong(), (endSec * 1000.0).roundToLong())
                        vm.showToast("Đã đặt đoạn clip ${fmtPodcastDur((startSec * 1000).roundToLong())}–${fmtPodcastDur((endSec * 1000).roundToLong())}")
                        showClipEditor = false
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = accent),
                    shape = RoundedCornerShape(50),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Text("Nghe thử đoạn đã cắt", color = Color(0xFF07140B), fontWeight = FontWeight.Bold)
                }
            }
        }
    }
}

@Composable
private fun EmptyPodcastState(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    title: String,
    subtitle: String
) {
    Column(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 56.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Icon(icon, contentDescription = null, tint = AppColors.TextSecondary, modifier = Modifier.size(42.dp))
        Text(title, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 15.sp, textAlign = TextAlign.Center)
        Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.5.sp, textAlign = TextAlign.Center)
    }
}

private fun fmtPodcastDur(ms: Long): String {
    val totalSec = (ms / 1000L).coerceAtLeast(0L)
    val h = totalSec / 3600L
    val m = (totalSec % 3600L) / 60L
    val s = totalSec % 60L
    return if (h > 0L) "%d:%02d:%02d".format(h, m, s) else "%d:%02d".format(m, s)
}

private fun formatBytesCompact(bytes: Long): String = when {
    bytes >= 1_048_576L -> "%.1f MB".format(bytes / 1_048_576.0)
    bytes >= 1024L -> "%d KB".format(bytes / 1024L)
    else -> "$bytes B"
}

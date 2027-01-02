package com.ytmrs.lossless.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.basicMarquee
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.player.downloadKey

@Composable
fun PlatformTopBar(state: AppUiState, vm: PlayerViewModel) {
    val isSp = state.platform == PlatformMode.SPOTIFY

    val signedIn = if (isSp) state.spotifySignedIn else state.ytmSignedIn
    val animPalette = rememberAnimatedPalette(state.artworkPalette)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .statusBarsPadding()
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        // Left: fixed-size icon-only brand badge (zero horizontal shift when switching platforms)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(34.dp)
                    .clickable { vm.selectTab(MainTab.HOME) },
                contentAlignment = Alignment.Center
            ) {
                if (!isSp) {
                    YouTubeMusicLogoIcon(Modifier.size(32.dp))
                } else {
                    SpotifyLogoIcon(Modifier.size(32.dp))
                }
            }

            // Dual platform pill switcher
            Surface(
                shape = RoundedCornerShape(50),
                color = Color.White.copy(alpha = 0.09f)
            ) {
                Row(modifier = Modifier.padding(2.5.dp)) {
                    PlatformPill("YT", !isSp, AppColors.YtmAccent) { vm.switchPlatform(PlatformMode.YOUTUBE) }
                    PlatformPill("Spotify", isSp, AppColors.SpotifyGreen) { vm.switchPlatform(PlatformMode.SPOTIFY) }
                }
            }
        }

        // Right: Quality badge + Quick Search + Account/Refresh
        Row(verticalAlignment = Alignment.CenterVertically) {
            Surface(
                shape = RoundedCornerShape(50),
                color = animPalette.primary.copy(alpha = 0.18f),
                modifier = Modifier.clip(RoundedCornerShape(50)).clickable {
                    vm.selectTab(MainTab.SETTINGS)
                    vm.openSettingsSection("playback")
                }
            ) {
                Text(
                    text = if (state.settings.qualityMode == AudioQualityMode.AUTO_LOSSLESS) "FLAC" else "YTM",
                    color = animPalette.glow,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp)
                )
            }
            IconButton(
                onClick = {
                    if (!signedIn) vm.openLogin(state.platform)
                    else {
                        vm.selectTab(MainTab.SETTINGS)
                        vm.openSettingsSection("accounts")
                    }
                }
            ) {
                Icon(
                    imageVector = if (signedIn) Icons.Rounded.AccountCircle else Icons.Rounded.PersonOutline,
                    contentDescription = "Tài khoản",
                    tint = Color.White
                )
            }
            val activeDownloads = state.collectionDownloads.count { it.active }
            IconButton(onClick = { vm.openDownloads() }) {
                BadgedBox(badge = { if (activeDownloads > 0) Badge { Text(activeDownloads.toString()) } }) {
                    Icon(Icons.Rounded.Download, contentDescription = "Bản tải xuống", tint = Color.White)
                }
            }
        }
    }
}

@Composable
private fun PlatformPill(label: String, selected: Boolean, accent: Color, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(50),
        color = if (selected) accent else Color.Transparent,
        modifier = Modifier.clip(RoundedCornerShape(50)).clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            color = if (selected && accent == AppColors.SpotifyGreen) Color(0xFF07140B) else Color.White,
            fontSize = 12.sp,
            fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 5.dp)
        )
    }
}

private val guestCharts = ShelfItem("Bảng xếp hạng Spotify", cards = listOf(
    CardItem("Top 50 - Vietnam", "Spotify", "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_vn_large.jpg",
        "playlist", "37i9dQZEVXbLdGSmz6xilI"),
    CardItem("Top 50 - Global", "Spotify", "https://charts-images.scdn.co/assets/locale_en/regional/daily/region_global_large.jpg",
        "playlist", "37i9dQZEVXbMDoHDwVN2tF")
))

@Composable
fun HomeScreen(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: androidx.compose.ui.unit.Dp = 156.dp
) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val ytHome = remember(state.ytmHome) { state.ytmHome.withDistinctPicks() }
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    val downloadedIds = remember(state.downloadedTracks) { state.downloadedTracks.map { it.id }.toSet() }
    val allShelfCards = remember(state.spotifyHome, state.spotifyLibrary) {
        (state.spotifyHome.shelves.flatMap { it.cards } + state.spotifyLibrary.playlists)
            .distinctBy { "${it.kind}:${it.id}" }
    }
    val shortcutCards = remember(state.spotifyHome, state.spotifyLibrary, state.selectedSpotifyFilter) {
        when (state.selectedSpotifyFilter) {
            "Nhạc" -> {
                val musicCards = allShelfCards.filter { it.kind in setOf("song", "album", "artist") }
                if (musicCards.size >= 4) musicCards.take(8)
                else state.spotifyHome.recommendedTracks.take(8).map { t ->
                    CardItem(t.title, t.artist, t.thumb, "song", t.id, track = t)
                }
            }
            "Playlist" -> {
                val plCards = allShelfCards.filter { it.kind.equals("playlist", true) }
                plCards.take(8)
            }
            else -> {
                val shelfCards = state.spotifyHome.shelves.firstOrNull()?.cards.orEmpty()
                if (shelfCards.size >= 4) shelfCards.take(8)
                else state.spotifyHome.recommendedTracks.take(8).map { t ->
                    CardItem(t.title, t.artist, t.thumb, "song", t.id, track = t)
                }
            }
        }
    }
    val filteredSpotifyTracks = remember(state.spotifyHome, state.selectedSpotifyFilter) {
        if (state.selectedSpotifyFilter == "Playlist") emptyList()
        else {
            val songCards = state.spotifyHome.shelves.flatMap { it.cards }.mapNotNull { it.track }
            (state.spotifyHome.recommendedTracks + songCards)
                .distinctBy { it.id }
        }
    }
    val filteredSpotifyShelves = remember(state.spotifyHome, state.spotifyLibrary, state.spotifySignedIn, state.selectedSpotifyFilter) {
        val baseShelves = if (state.selectedSpotifyFilter == "Tất cả" &&
            (state.spotifyHome.shelves.firstOrNull()?.cards?.size ?: 0) >= 4
        ) {
            state.spotifyHome.shelves.drop(1)
        } else if (!state.spotifySignedIn && state.spotifyHome.shelves.isEmpty() && state.spotifyHome.recommendedTracks.isEmpty()) {
            listOf(guestCharts)
        } else {
            state.spotifyHome.shelves
        }
        when (state.selectedSpotifyFilter) {
            "Nhạc" -> baseShelves.mapNotNull { s ->
                val cards = s.cards.filter { it.kind in setOf("song", "album", "artist") }
                if (cards.isNotEmpty()) s.copy(cards = cards) else null
            }
            "Playlist" -> buildList {
                if (state.spotifyLibrary.playlists.isNotEmpty()) {
                    add(ShelfItem("Playlist của bạn", cards = state.spotifyLibrary.playlists))
                }
                baseShelves.forEach { s ->
                    val cards = s.cards.filter { it.kind.equals("playlist", true) }
                    if (cards.isNotEmpty()) add(s.copy(cards = cards))
                }
            }
            else -> baseShelves
        }
    }

    if (isSp && state.selectedSpotifyFilter == "Podcast") {
        SpotifyPodcastFeedContent(state, vm, bottomPadding = bottomPadding)
        return
    }

    var showFlow by androidx.compose.runtime.saveable.rememberSaveable(state.platform) { mutableStateOf(false) }
    if (showFlow) {
        FlowScreen(state, vm, bottomPadding) { showFlow = false }
        return
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = bottomPadding)
    ) {
        item { FlowBanner { showFlow = true } }
        if (state.error != null) {
            item {
                ErrorBanner(state.error) { vm.refreshAll() }
            }
        }

        if (isSp) {
            // SPOTIFY MOBILE HOME (Screenshot 6)
            item {
                LazyRow(
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(listOf("Tất cả", "Nhạc", "Playlist", "Podcast")) { filter ->
                        val active = filter == state.selectedSpotifyFilter
                        Surface(
                            shape = RoundedCornerShape(50),
                            color = if (active) AppColors.SpotifyGreen else Color(0xFF282A30),
                            modifier = Modifier.clip(RoundedCornerShape(50)).clickable { vm.selectSpotifyFilter(filter) }
                        ) {
                            Text(
                                text = filter,
                                color = if (active) Color(0xFF07140B) else Color.White,
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 7.dp)
                            )
                        }
                    }
                }
            }

            // 2-column compact shortcut grid (up to 8 tiles matching real Spotify Android)
            if (shortcutCards.isNotEmpty()) {
                item {
                    Column(
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        shortcutCards.chunked(2).forEach { pair ->
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                pair.forEach { card ->
                                    SpotifyShortcutTile(card, modifier = Modifier.weight(1f)) {
                                        vm.openCard(card)
                                    }
                                }
                                if (pair.size == 1) Spacer(Modifier.weight(1f))
                            }
                        }
                    }
                    Spacer(Modifier.height(14.dp))
                }
            }

            val recent = if (state.spotifySignedIn && state.selectedSpotifyFilter != "Playlist")
                state.spotifyHome.recentlyPlayed.take(8) else emptyList()
            val suggestions = filteredSpotifyTracks.filterNot { t -> recent.any { it.id == t.id } }
                .take(if (state.selectedSpotifyFilter == "Nhạc") 14 else 8)
            for (shownTracks in listOf(recent, suggestions)) {
                if (shownTracks.isEmpty()) continue
                item {
                    if (shownTracks === recent) SectionHeader("Nghe gần đây")
                    else SpotifySectionHeader(
                        eyebrow = if (state.selectedSpotifyFilter == "Nhạc") "Tuyển chọn nhạc" else "Gợi ý hôm nay",
                        title = state.spotifyHome.greeting.ifBlank { "Dành riêng cho bạn" }
                    )
                }
                itemsIndexed(shownTracks) { idx, t ->
                    TrackRow(
                        track = t,
                        highlight = state.currentTrack?.id == t.id,
                        accent = AppColors.SpotifyGreen,
                        trailingIcon = {
                            TrackActionButtons(
                                track = t,
                                isDownloaded = t.id in downloadedIds,
                                downloadProgress = state.downloadProgress[t.id],
                                accent = AppColors.SpotifyGreen,
                                onDownload = { vm.downloadTrack(t) },
                                onDeleteDownload = { vm.deleteDownload(t.id) },
                                onInfo = { vm.openTrackDetail(t) }
                            )
                        }
                    ) {
                        vm.playQueue(shownTracks, idx)
                    }
                }
            }

            filteredSpotifyShelves.forEach { shelf ->
                if (shelf.cards.isNotEmpty()) {
                    item { SpotifySectionHeader(eyebrow = "Khám phá thêm", title = shelf.title) }
                    item { CardShelfRow(shelf.cards, cardSizeDp = 152) { c -> vm.openCard(c) } }
                }
            }
        } else {
            // YOUTUBE MUSIC MOBILE HOME (Screenshot 5)
            item {
                LazyRow(
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(listOf("Tất cả", "Thư giãn", "Tập thể dục", "Nạp năng lượng", "Tập trung", "Đi làm")) { chip ->
                        val active = chip == state.selectedYtmMood
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = if (active) Color.White else Color.White.copy(alpha = 0.11f),
                            modifier = Modifier.clip(RoundedCornerShape(10.dp)).clickable { vm.selectYtmMood(chip) }
                        ) {
                            Text(
                                text = chip,
                                color = if (active) Color.Black else Color.White,
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp)
                            )
                        }
                    }
                }
            }

            // Quick Picks in authentic YT Music 4-row horizontally swipeable columns
            if (ytHome.quickPicks.isNotEmpty()) {
                item {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 8.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            text = "Tuyển tập bài hát",
                            color = Color.White,
                            fontSize = 20.sp,
                            fontWeight = FontWeight.Bold
                        )
                        Surface(
                            shape = RoundedCornerShape(50),
                            color = Color.Transparent,
                            border = BorderStroke(1.dp, Color.White.copy(alpha = 0.28f)),
                            modifier = Modifier.clip(RoundedCornerShape(50)).clickable {
                                vm.playQueue(ytHome.quickPicks, 0)
                            }
                        ) {
                            Text(
                                text = "Phát tất cả",
                                color = Color.White,
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp)
                            )
                        }
                    }
                }
                item {
                    val columns = remember(ytHome.quickPicks) {
                        ytHome.quickPicks.chunked(4)
                    }
                    LazyRow(
                        contentPadding = PaddingValues(horizontal = 16.dp),
                        horizontalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        itemsIndexed(columns) { colIdx, colTracks ->
                            Column(
                                modifier = Modifier.width(306.dp),
                                verticalArrangement = Arrangement.spacedBy(4.dp)
                            ) {
                                colTracks.forEachIndexed { rowIdx, t ->
                                    val globalIdx = colIdx * 4 + rowIdx
                                    val active = state.currentTrack?.id == t.id
                                    Surface(
                                        shape = RoundedCornerShape(10.dp),
                                        color = if (active) Color.White.copy(alpha = 0.12f) else Color.Transparent,
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(10.dp)).clickable { vm.playQueue(ytHome.quickPicks, globalIdx) }
                                    ) {
                                        Row(
                                            modifier = Modifier.padding(horizontal = 4.dp, vertical = 6.dp),
                                            verticalAlignment = Alignment.CenterVertically
                                        ) {
                                            AsyncImage(
                                                model = YtmEngine.upscaleThumb(t.thumb, 544),
                                                contentDescription = t.title,
                                                contentScale = ContentScale.Crop,
                                                modifier = Modifier
                                                    .size(50.dp)
                                                    .clip(RoundedCornerShape(6.dp))
                                                    .background(Color(0xFF20222A))
                                            )
                                            Spacer(Modifier.width(12.dp))
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text(
                                                    text = t.title,
                                                    color = if (active) accent else Color.White,
                                                    fontSize = 15.sp,
                                                    fontWeight = FontWeight.SemiBold,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis
                                                )
                                                Text(
                                                    text = buildString {
                                                        append(t.artist)
                                                        if (t.effectiveDurationSec > 0) append(" · ${fmtMs(t.effectiveDurationSec * 1000L)}")
                                                    },
                                                    color = AppColors.TextSecondary,
                                                    fontSize = 12.5.sp,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Spacer(Modifier.height(10.dp))
                }
            }

            ytHome.shelves.forEach { shelf ->
                if (shelf.cards.isNotEmpty()) {
                    item { SectionHeader(shelf.title) }
                    item { CardShelfRow(shelf.cards, cardSizeDp = 148) { c -> vm.openCard(c) } }
                }
            }
        }

        if (state.loadingHome) {
            item {
                Box(Modifier.fillMaxWidth().padding(28.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp, modifier = Modifier.size(28.dp))
                }
            }
        }
    }
}

@Composable
fun SearchScreen(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: androidx.compose.ui.unit.Dp = 156.dp
) {
    LaunchedEffect(state.platform) {
        vm.loadBrowseIfNeeded()
    }
    fun openResult(card: CardItem) {
        when (card.kind) {
            "show" -> vm.openPodcastShow(SpotifyPodcastShow(card.id, card.title, card.subtitle, card.thumb))
            "episode" -> vm.playPodcastEpisode(SpotifyPodcastEpisode(card.id, card.title, artwork = card.thumb))
            else -> vm.openSearchHit(card)
        }
    }
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val dismissKeyboard: () -> Unit = {
        focusManager.clearFocus(force = true)
        keyboardController?.hide()
    }
    val listState = rememberLazyListState()
    LaunchedEffect(listState.isScrollInProgress) {
        if (listState.isScrollInProgress) dismissKeyboard()
    }
    val hint = if (state.platform == PlatformMode.SPOTIFY) {
        "Bạn muốn nghe gì?"
    } else {
        "Tìm bài hát, album, nghệ sĩ..."
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .pointerInput(Unit) { detectTapGestures(onTap = { dismissKeyboard() }) }
    ) {
        CompactSearchBar(state.searchQuery, vm::onSearchQueryChanged, hint, accent) {
            dismissKeyboard()
            vm.submitSearch()
        }

        val downloadedIds = remember(state.downloadedTracks) { state.downloadedTracks.map { it.id }.toSet() }
        LazyColumn(
            state = listState,
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(Unit) { detectTapGestures(onTap = { dismissKeyboard() }) },
            contentPadding = PaddingValues(bottom = bottomPadding)
        ) {
            if (state.error != null) {
                item {
                    ErrorBanner(state.error) {
                        dismissKeyboard()
                        vm.retrySearch()
                    }
                }
            }
            if (state.loadingSearch) {
                item {
                    Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp)
                    }
                }
            }

            if (state.searchResults == null) {
                if (state.searchQuery.isBlank() && state.recentSearchEntries.isNotEmpty()) {
                    item { SectionHeader("Tìm kiếm gần đây") }
                    items(state.recentSearchEntries) { entry ->
                        val track = entry.track
                        if (track != null) {
                            RecentSearchTrackRow(
                                track = track,
                                highlight = state.currentTrack?.id == track.id,
                                accent = accent,
                                onDelete = { vm.removeRecentSearchEntry(entry) }
                            ) {
                                dismissKeyboard()
                                vm.playFromSearch(listOf(track), 0)
                            }
                        } else if (entry.query.isNotBlank()) {
                            SuggestionTermRow(
                                text = entry.query,
                                isHistory = true,
                                onDelete = { vm.removeRecentSearchEntry(entry) }
                            ) {
                                dismissKeyboard()
                                vm.submitSearch(entry.query)
                            }
                        }
                    }
                }
                if (state.suggest.suggestions.isNotEmpty()) {
                    items(state.suggest.suggestions) { term ->
                        SuggestionTermRow(term.text, isHistory = term.forget != null) {
                            dismissKeyboard()
                            vm.submitSearch(term.text)
                        }
                    }
                }
                if (state.suggest.hits.isNotEmpty()) {
                    item { SectionHeader("Kết quả hàng đầu") }
                    items(state.suggest.hits) { hit ->
                        InstantHitRow(hit) {
                            dismissKeyboard()
                            openResult(hit)
                        }
                    }
                }
                if (state.searchQuery.isBlank()) {
                    val discoveryCats = state.activeBrowseSections.firstOrNull()?.categories?.take(6).orEmpty()
                    if (discoveryCats.isNotEmpty()) {
                        item {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 16.dp, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween
                            ) {
                                Text("Khám phá thể loại", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold)
                                Text(
                                    "Xem tất cả",
                                    color = AppColors.TextSecondary,
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    modifier = Modifier.clickable {
                                        dismissKeyboard()
                                        vm.selectTab(MainTab.GENRES)
                                    }
                                )
                            }
                        }
                        item {
                            GenreTwoColumnGrid(discoveryCats) { cat ->
                                dismissKeyboard()
                                vm.submitSearch(cat.title)
                            }
                        }
                    }
                }
            } else {
                val res = state.searchResults
                if (res.top.isNotEmpty()) {
                    item { SectionHeader("Kết quả hàng đầu") }
                    items(res.top) { hit -> InstantHitRow(hit) { dismissKeyboard(); openResult(hit) } }
                }
                fun androidx.compose.foundation.lazy.LazyListScope.tracks(title: String, rows: List<TrackItem>, queue: List<TrackItem> = rows, offset: Int = 0) {
                    if (rows.isEmpty()) return
                    item { SectionHeader(title) }
                    itemsIndexed(rows) { idx, t ->
                        TrackRow(
                            track = t,
                            highlight = state.currentTrack?.id == t.id,
                            accent = accent,
                            trailingIcon = {
                                TrackActionButtons(
                                    track = t,
                                    isDownloaded = t.id in downloadedIds,
                                    downloadProgress = state.downloadProgress[t.id],
                                    accent = accent,
                                    onDownload = {
                                        dismissKeyboard()
                                        vm.downloadTrack(t)
                                    },
                                    onDeleteDownload = {
                                        dismissKeyboard()
                                        vm.deleteDownload(t.id)
                                    },
                                    onInfo = {
                                        dismissKeyboard()
                                        vm.openTrackDetail(t)
                                    }
                                )
                            }
                        ) {
                            dismissKeyboard()
                            vm.playFromSearch(queue, idx + offset)
                        }
                    }
                }
                fun androidx.compose.foundation.lazy.LazyListScope.cards(title: String, rows: List<CardItem>) {
                    if (rows.isEmpty()) return
                    item { SectionHeader(title) }
                    item { CardShelfRow(rows) { dismissKeyboard(); openResult(it) } }
                }
                tracks("Bài hát", res.tracks.take(4), res.tracks)
                cards("Nghệ sĩ", res.artists)
                cards("Album", res.albums)
                tracks("Video nhạc", res.videos)
                tracks("Bài hát khác", res.tracks.drop(4), res.tracks, 4)
                cards("Playlist", res.playlists)
                cards("Playlist cộng đồng", res.community)
                cards("Podcast", res.shows)
                cards("Tập podcast", res.episodes)
            }
        }
    }
}

@Composable
fun LibraryScreen(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: androidx.compose.ui.unit.Dp = 156.dp
) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    val signedIn = if (isSp) state.spotifySignedIn else state.ytmSignedIn
    val likedTracks = if (isSp) state.spotifyLibrary.likedTracks else state.ytmLibrary.liked
    val playlists = state.devicePlaylists.filter { it.platform == state.platform }.map {
        CardItem(id = it.id, title = it.title, kind = "playlist", thumb = it.thumb, subtitle = "Trên thiết bị · " + it.tracks.size + " bài")
    } + (if (isSp) state.spotifyLibrary.playlists else state.ytmLibrary.playlists)
    val downloadedIds = remember(state.downloadedTracks) { state.downloadedTracks.map { it.id }.toSet() }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = bottomPadding)
    ) {
        if (!signedIn) {
            item {
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = Color.White.copy(alpha = 0.07f),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp)
                ) {
                    Row(
                        modifier = Modifier.padding(14.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = if (isSp) "Đăng nhập Spotify (tuỳ chọn)" else "Đăng nhập YouTube Music (tuỳ chọn)",
                                color = Color.White,
                                fontSize = 15.sp,
                                fontWeight = FontWeight.Bold
                            )
                            Text(
                                text = "Đồng bộ Bài hát đã thích & Playlist cá nhân.",
                                color = AppColors.TextSecondary,
                                fontSize = 12.sp
                            )
                        }
                        Spacer(Modifier.width(10.dp))
                        Button(
                            onClick = { vm.openLogin(state.platform) },
                            colors = ButtonDefaults.buttonColors(containerColor = accent)
                        ) {
                            Text(
                                text = "Đăng nhập",
                                color = if (isSp) Color.Black else Color.White,
                                fontWeight = FontWeight.Bold
                            )
                        }
                    }
                }
            }
        }

        if (state.downloadedTracks.isNotEmpty()) {
            item {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .background(
                            Brush.horizontalGradient(
                                colors = listOf(Color(0xFF0E6E46), Color(0xFF1DB954))
                            )
                        )
                        .clickable { vm.playQueue(state.downloadedTracks, 0) }
                        .padding(18.dp)
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Rounded.DownloadDone, contentDescription = null, tint = Color.White, modifier = Modifier.size(32.dp))
                        Spacer(Modifier.width(14.dp))
                        Column {
                            Text("Tải xuống Offline", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                            Text("${state.downloadedTracks.size} bài hát đã lưu", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp)
                        }
                    }
                }
            }
        }

        if (likedTracks.isNotEmpty() || signedIn) {
            item {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .background(
                            Brush.horizontalGradient(
                                colors = listOf(Color(0xFF4A32B8), Color(0xFF6B4FE0))
                            )
                        )
                        .clickable(enabled = likedTracks.isNotEmpty()) { vm.playQueue(likedTracks, 0) }
                        .padding(18.dp)
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Rounded.Favorite, contentDescription = null, tint = Color.White, modifier = Modifier.size(32.dp))
                        Spacer(Modifier.width(14.dp))
                        Column {
                            Text("Bài hát đã thích", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                            val count = if (isSp && state.spotifyLibrary.likedTotal > 0) state.spotifyLibrary.likedTotal else likedTracks.size
                            Text("$count bài hát", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp)
                        }
                    }
                }
            }
        }

        if (playlists.isNotEmpty()) {
            item { SectionHeader("Playlist") }
            item { CardShelfRow(playlists) { vm.openCard(it) } }
        }

        // Personal Playlists (.spotubeplaylist) section
        item {
            LaunchedEffect(state.platform) { vm.refreshPersonalPlaylists() }
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    val ctx = androidx.compose.ui.platform.LocalContext.current
                    val importLauncher = androidx.activity.compose.rememberLauncherForActivityResult(
                        androidx.activity.result.contract.ActivityResultContracts.OpenDocument()
                    ) { uri ->
                        if (uri != null) {
                            runCatching {
                                ctx.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                            }.getOrNull()?.let { vm.importSpotubePlaylistBytes(it) }
                        }
                    }
                    Text("Playlist cá nhân", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.weight(1f))
                    TextButton(onClick = { importLauncher.launch(arrayOf("application/json", "application/octet-stream", "*/*")) }) {
                        Text("Nhập", color = AppColors.SpotifyGreen, fontSize = 12.sp)
                    }
                    TextButton(onClick = { vm.togglePersonalPinnedOnly() }) {
                        Text(if (state.personalPinnedOnly) "Đã ghim" else "Tất cả", color = AppColors.SpotifyGreen, fontSize = 12.sp)
                    }
                    TextButton(onClick = { vm.openCreatePersonalPlaylist() }) {
                        Text("+ Tạo", color = AppColors.SpotifyGreen, fontWeight = FontWeight.Bold, fontSize = 12.sp)
                    }
                }
                LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(LibrarySortOrder.entries) { order ->
                        val active = state.personalSort == order
                        FilterChip(
                            selected = active,
                            onClick = { vm.setPersonalSort(order) },
                            label = { Text(order.label, fontSize = 12.sp, maxLines = 1) },
                            colors = FilterChipDefaults.filterChipColors(
                                selectedContainerColor = accent.copy(alpha = 0.22f),
                                selectedLabelColor = Color.White,
                                labelColor = AppColors.TextSecondary
                            )
                        )
                    }
                }
                if (state.personalPlaylists.isNotEmpty()) {
                    state.personalPlaylists.forEach { pl ->
                        Surface(
                            shape = RoundedCornerShape(12.dp),
                            color = Color.White.copy(alpha = 0.06f),
                            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable { vm.openPersonalPlaylist(pl.id) }
                        ) {
                            Row(Modifier.padding(10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                PersonalCoverImage(pl.cover, Modifier.size(48.dp).clip(RoundedCornerShape(8.dp)))
                                Column(Modifier.weight(1f)) {
                                    Text(
                                        (if (pl.id in state.personalPinnedIds) "★ " else "") + pl.title,
                                        color = Color.White,
                                        fontWeight = FontWeight.SemiBold,
                                        fontSize = 14.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                    Text(pl.itemSummary, color = AppColors.TextSecondary, fontSize = 12.sp)
                                }
                            }
                        }
                    }
                }
            }
        }

        if (state.downloadedTracks.isNotEmpty()) {
            item { SectionHeader("Nhạc đã tải") }
            itemsIndexed(state.downloadedTracks) { idx, t ->
                TrackRow(
                    track = t,
                    highlight = state.currentTrack?.id == t.id,
                    accent = accent,
                    trailingIcon = {
                        IconButton(onClick = { vm.deleteDownload(t.id) }) {
                            Icon(Icons.Rounded.DeleteOutline, contentDescription = "Xoá", tint = AppColors.TextSecondary)
                        }
                    }
                ) {
                    vm.playQueue(state.downloadedTracks, idx)
                }
            }
        }

        if (likedTracks.isNotEmpty()) {
            item { SectionHeader("Danh sách đã thích") }
            itemsIndexed(likedTracks) { idx, t ->
                TrackRow(
                    track = t,
                    highlight = state.currentTrack?.id == t.id,
                    accent = accent,
                    trailingIcon = {
                        TrackActionButtons(
                            track = t,
                            isDownloaded = t.id in downloadedIds,
                            downloadProgress = state.downloadProgress[t.id],
                            accent = accent,
                            onDownload = { vm.downloadTrack(t) },
                            onDeleteDownload = { vm.deleteDownload(t.id) },
                            onInfo = { vm.openTrackDetail(t) }
                        )
                    }
                ) {
                    vm.playQueue(likedTracks, idx)
                }
            }
        }

        if (state.loadingLibrary) {
            item {
                Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp)
                }
            }
        }
    }
}

@Composable
fun CollectionDetailScreen(
    detail: CollectionDetail,
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: androidx.compose.ui.unit.Dp = 156.dp
) {
    val palette = rememberAnimatedPalette(state.artworkPalette)
    val accent = palette.primary
    val isAmoled = state.settings.themePreset == ThemePreset.AMOLED
    val downloadedIds = remember(state.downloadedTracks) { state.downloadedTracks.map { it.id }.toSet() }

    // 100% opaque screen blocking underlying touches
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(if (isAmoled) Color.Black else Color(0xFF090A0F))
            .background(
                Brush.verticalGradient(
                    colors = listOf(
                        palette.deep.copy(alpha = 0.85f),
                        if (isAmoled) Color.Black else Color(0xFF090A0F),
                        if (isAmoled) Color.Black else Color(0xFF090A0F)
                    )
                )
            )
            .clickable(
                indication = null,
                interactionSource = remember { MutableInteractionSource() }
            ) {}
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = { vm.closeCollection() }) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White)
            }
            Text(
                text = detail.kind.replaceFirstChar { it.uppercase() },
                color = AppColors.TextSecondary,
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold
            )
        }

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(bottom = bottomPadding)
        ) {
            item {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 24.dp, vertical = 8.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    AsyncImage(
                        model = YtmEngine.upscaleThumb(detail.thumb, 720),
                        contentDescription = detail.title,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier
                            .size(200.dp)
                            .clip(if (detail.kind.equals("artist", true)) CircleShape else RoundedCornerShape(14.dp))
                            .background(Color(0xFF1F2129))
                    )
                    Spacer(Modifier.height(14.dp))
                    Text(
                        text = detail.title,
                        color = Color.White,
                        fontSize = 22.sp,
                        fontWeight = FontWeight.Bold,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    if (detail.subtitle.isNotBlank()) {
                        Spacer(Modifier.height(4.dp))
                        Text(detail.subtitle, color = AppColors.TextSecondary, fontSize = 14.sp)
                    }
                    Spacer(Modifier.height(14.dp))
                    if (detail.tracks.isNotEmpty()) {
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            Button(
                                onClick = { vm.playQueue(detail.tracks, 0) },
                                colors = ButtonDefaults.buttonColors(containerColor = accent),
                                shape = RoundedCornerShape(50)
                            ) {
                                Icon(Icons.Rounded.PlayArrow, contentDescription = null, tint = Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text("Phát", color = Color.White, fontWeight = FontWeight.Bold)
                            }
                            OutlinedButton(
                                onClick = { vm.playQueue(detail.tracks.shuffled(), 0) },
                                shape = RoundedCornerShape(50)
                            ) {
                                Icon(Icons.Rounded.Shuffle, contentDescription = null, tint = Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text("Trộn bài", color = Color.White)
                            }
                        }
                        if (!state.loadingCollection && (detail.kind.equals("playlist", true) || detail.kind.equals("album", true))) {
                            TextButton(onClick = { vm.downloadCollection(detail) }) {
                                Icon(Icons.Rounded.Download, contentDescription = null)
                                Spacer(Modifier.width(8.dp))
                                val label = when {
                                    state.collectionDownloads.any { it.key == detail.downloadKey && it.active } -> "Xem tiến độ tải"
                                    detail.kind.equals("playlist", true) -> "Tải playlist"
                                    else -> "Tải album"
                                }
                                Text(label)
                            }
                        }
                    }
                }
            }

            if (state.loadingCollection) {
                item {
                    Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(color = accent)
                    }
                }
            }

            itemsIndexed(detail.tracks) { idx, t ->
                val isDl = t.id in downloadedIds
                TrackRow(
                    track = t,
                    highlight = state.currentTrack?.id == t.id,
                    accent = accent,
                    trailingIcon = {
                        val isOwnedSpotify = state.spotifySignedIn &&
                            detail.platform == PlatformMode.SPOTIFY &&
                            state.spotifyLibrary.playlists.any { it.id == detail.id }
                        val isEditableYtm = state.ytmSignedIn &&
                            detail.platform == PlatformMode.YOUTUBE &&
                            t.playlistEntryId != null
                        if (detail.id.startsWith("device:")) {
                            QueueMoveHandle(
                                idx, detail.tracks.lastIndex, detail.tracks,
                                move = { from, to -> vm.movePlaylistTrack(detail.id, from, to) }
                            )
                        } else if (detail.kind == "playlist" && (isOwnedSpotify || isEditableYtm)) {
                            val canMoveUp = idx > 0 && (isOwnedSpotify || detail.tracks[idx - 1].playlistEntryId != null)
                            val canMoveDown = idx < detail.tracks.lastIndex && (isOwnedSpotify || detail.tracks[idx + 1].playlistEntryId != null)
                            IconButton(
                                enabled = canMoveUp,
                                onClick = { vm.movePlaylistTrack(detail.id, idx, idx - 1) },
                                modifier = Modifier.size(30.dp)
                            ) {
                                Icon(
                                    Icons.Rounded.KeyboardArrowUp,
                                    contentDescription = "Di chuyển lên",
                                    tint = if (canMoveUp) Color.White.copy(alpha = 0.85f) else Color.White.copy(alpha = 0.30f),
                                    modifier = Modifier.size(18.dp)
                                )
                            }
                            IconButton(
                                enabled = canMoveDown,
                                onClick = { vm.movePlaylistTrack(detail.id, idx, idx + 1) },
                                modifier = Modifier.size(30.dp)
                            ) {
                                Icon(
                                    Icons.Rounded.KeyboardArrowDown,
                                    contentDescription = "Di chuyển xuống",
                                    tint = if (canMoveDown) Color.White.copy(alpha = 0.85f) else Color.White.copy(alpha = 0.30f),
                                    modifier = Modifier.size(18.dp)
                                )
                            }
                        }
                        TrackActionButtons(
                            track = t,
                            isDownloaded = isDl,
                            downloadProgress = state.downloadProgress[t.id],
                            accent = accent,
                            onDownload = { vm.downloadTrack(t) },
                            onDeleteDownload = { vm.deleteDownload(t.id) },
                            onInfo = { vm.openTrackDetail(t) }
                        )
                    }
                ) {
                    vm.playQueue(detail.tracks, idx)
                }
            }
        }
    }
}

@Composable
fun MiniPlayerBar(
    state: AppUiState,
    vm: PlayerViewModel,
    onOpenNowPlaying: () -> Unit
) {
    state.podcastActiveEpisode?.let { episode ->
        Surface(color = Color(0xFF17221F), shape = RoundedCornerShape(14.dp),
            modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp)
                .clip(RoundedCornerShape(14.dp)).clickable { vm.setPodcastPlayerOpen(true) }) {
            Row(Modifier.height(60.dp).padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(44.dp).clip(RoundedCornerShape(7.dp)).background(Color(0xFF303936)), contentAlignment = Alignment.Center) {
                    Icon(Icons.Rounded.Podcasts, null, tint = Color.White)
                    AsyncImage(model = episode.artwork ?: episode.videoArtwork ?: episode.show?.artwork,
                        contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                    if (state.isPlaying && !state.podcastPlayerOpen) {
                        episode.shortVideoURL?.takeIf { it.startsWith("https://") }?.let { VideoPreview(it, Modifier.fillMaxSize()) }
                    }
                }
                Spacer(Modifier.width(10.dp))
                Column(Modifier.weight(1f)) {
                    Text(episode.title, color = Color.White, fontWeight = FontWeight.SemiBold, maxLines = 1, modifier = Modifier.basicMarquee())
                    Text(episode.show?.title ?: "Podcast", color = AppColors.TextSecondary, maxLines = 1,
                        fontSize = 12.sp, overflow = TextOverflow.Ellipsis)
                }
                IconButton(onClick = { vm.togglePlayPause() }) {
                    Icon(if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow, "Phát hoặc dừng", tint = Color.White)
                }
                IconButton(onClick = { vm.nextTrack() }, enabled = state.podcastQueue.isNotEmpty()) {
                    Icon(Icons.Rounded.SkipNext, "Tập tiếp", tint = Color.White)
                }
            }
        }
        return
    }
    val track = state.currentTrack ?: return
    val palette = rememberAnimatedPalette(state.artworkPalette)
    val accent = palette.primary
    val liked = track.id in state.likedIds

    // Album-art tinted floating glass pill with horizontal swipe-to-skip
    val surfaceBg = palette.deep.copy(alpha = 0.94f)
    var swipeAccum by remember(track.id) { mutableFloatStateOf(0f) }

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = surfaceBg,
        border = BorderStroke(1.dp, Color.White.copy(alpha = 0.12f)),
        shadowElevation = 10.dp,
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 8.dp, vertical = 4.dp)
            .pointerInput(track.id) {
                detectHorizontalDragGestures(
                    onDragStart = { swipeAccum = 0f },
                    onDragEnd = {
                        if (swipeAccum < -90f) vm.nextTrack()
                        else if (swipeAccum > 90f) vm.prevTrack()
                        swipeAccum = 0f
                    },
                    onDragCancel = { swipeAccum = 0f },
                    onHorizontalDrag = { _, dragAmount -> swipeAccum += dragAmount }
                )
            }
            .clickable(onClick = onOpenNowPlaying)
    ) {
        Column {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(track.thumb, 544),
                    contentDescription = track.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .size(44.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(Color(0xFF282A34))
                )
                Spacer(Modifier.width(10.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = track.title,
                        color = Color.White,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        modifier = Modifier.basicMarquee()
                    )
                    Text(
                        text = buildString {
                            append(track.artist)
                            if (state.settings.showQualityBadge && state.qualityBadge.isNotBlank()) {
                                append(" · ${state.qualityBadge}")
                            }
                        },
                        color = Color.White.copy(alpha = 0.72f),
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                IconButton(onClick = { vm.toggleLike(track) }) {
                    Icon(
                        imageVector = if (liked) Icons.Rounded.Favorite else Icons.Rounded.FavoriteBorder,
                        contentDescription = "Thích",
                        tint = if (liked) accent else Color.White.copy(alpha = 0.78f)
                    )
                }
                IconButton(onClick = { vm.togglePlayPause() }) {
                    if (state.isResolving || state.isBuffering) {
                        CircularProgressIndicator(
                            color = Color.White,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(22.dp)
                        )
                    } else {
                        Icon(
                            imageVector = if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                            contentDescription = "Phát/Tạm dừng",
                            tint = Color.White,
                            modifier = Modifier.size(28.dp)
                        )
                    }
                }
            }

            // Crisp bottom progress hairline (1px minimum active width, matching PC & Spotify Android)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(2.5.dp)
                    .background(Color.White.copy(alpha = 0.16f))
            ) {
                val frac = state.progressFraction
                if (frac > 0f) {
                    Box(
                        modifier = Modifier
                            .fillMaxHeight()
                            .fillMaxWidth(frac.coerceAtLeast(0.01f))
                            .background(Color.White)
                    )
                }
            }
        }
    }
}

@Composable
fun TrackRow(
    track: TrackItem,
    highlight: Boolean,
    accent: Color,
    trailingIcon: (@Composable () -> Unit)? = null,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        AsyncImage(
            model = YtmEngine.upscaleThumb(track.thumb, 544),
            contentDescription = track.title,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(48.dp)
                .clip(RoundedCornerShape(8.dp))
                .background(Color(0xFF20222A))
        )
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = track.title,
                color = if (highlight) accent else Color.White,
                fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Text(
                text = track.artist,
                color = AppColors.TextSecondary,
                fontSize = 13.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        if (track.effectiveDurationSec > 0) {
            Text(
                text = fmtMs(track.effectiveDurationSec * 1000L),
                color = AppColors.TextSecondary,
                fontSize = 12.sp,
                modifier = Modifier.padding(end = if (trailingIcon != null) 6.dp else 0.dp)
            )
        }
        trailingIcon?.invoke()
    }
}

@Composable
private fun SuggestionTermRow(
    text: String,
    isHistory: Boolean,
    onDelete: (() -> Unit)? = null,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(start = 18.dp, end = if (onDelete != null) 8.dp else 18.dp, top = 10.dp, bottom = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            imageVector = if (isHistory) Icons.Rounded.History else Icons.Rounded.Search,
            contentDescription = null,
            tint = AppColors.TextSecondary,
            modifier = Modifier.size(20.dp)
        )
        Spacer(Modifier.width(14.dp))
        Text(
            text = text,
            color = Color.White,
            fontSize = 15.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f)
        )
        if (onDelete != null) {
            IconButton(
                onClick = onDelete,
                modifier = Modifier.size(34.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.Close,
                    contentDescription = "Xoá khỏi lịch sử",
                    tint = AppColors.TextSecondary,
                    modifier = Modifier.size(18.dp)
                )
            }
        }
    }
}

@Composable
private fun RecentSearchTrackRow(
    track: TrackItem,
    highlight: Boolean,
    accent: Color,
    onDelete: () -> Unit,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        AsyncImage(
            model = YtmEngine.upscaleThumb(track.thumb, 544),
            contentDescription = track.title,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(46.dp)
                .clip(RoundedCornerShape(8.dp))
                .background(Color(0xFF20222A))
        )
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = track.title,
                color = if (highlight) accent else Color.White,
                fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Text(
                text = "Bài hát · ${track.artist}",
                color = AppColors.TextSecondary,
                fontSize = 12.5.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        IconButton(
            onClick = onDelete,
            modifier = Modifier.size(34.dp)
        ) {
            Icon(
                imageVector = Icons.Rounded.Close,
                contentDescription = "Xoá khỏi lịch sử",
                tint = AppColors.TextSecondary,
                modifier = Modifier.size(18.dp)
            )
        }
    }
}

@Composable
private fun InstantHitRow(card: CardItem, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        AsyncImage(
            model = YtmEngine.upscaleThumb(card.thumb, 544),
            contentDescription = card.title,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .size(46.dp)
                .clip(if (card.round) CircleShape else RoundedCornerShape(8.dp))
                .background(Color(0xFF20222A))
        )
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(card.title, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (card.subtitle.isNotBlank()) {
                Text(card.subtitle, color = AppColors.TextSecondary, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun SpotifyShortcutTile(card: CardItem, modifier: Modifier = Modifier, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(6.dp),
        color = AppColors.SpotifyTile,
        modifier = modifier
            .height(52.dp)
            .clip(RoundedCornerShape(6.dp)).clickable(onClick = onClick)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            AsyncImage(
                model = YtmEngine.upscaleThumb(card.thumb, 544),
                contentDescription = card.title,
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .size(52.dp)
                    .background(Color(0xFF282A32))
            )
            Spacer(Modifier.width(9.dp))
            Text(
                text = card.title,
                color = Color.White,
                fontSize = 12.5.sp,
                fontWeight = FontWeight.Bold,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(end = 8.dp)
            )
        }
    }
}

@Composable
private fun CardShelfRow(cards: List<CardItem>, cardSizeDp: Int = 140, onClick: (CardItem) -> Unit) {
    LazyRow(
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        items(cards) { c ->
            Column(
                modifier = Modifier
                    .width(cardSizeDp.dp)
                    .clickable { onClick(c) }
            ) {
                AsyncImage(
                    model = YtmEngine.upscaleThumb(c.thumb, 544),
                    contentDescription = c.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .size(cardSizeDp.dp)
                        .clip(if (c.round) CircleShape else RoundedCornerShape(10.dp))
                        .background(Color(0xFF20222A))
                )
                Spacer(Modifier.height(6.dp))
                Text(c.title, color = Color.White, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (c.subtitle.isNotBlank()) {
                    Text(c.subtitle, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
private fun SpotifySectionHeader(eyebrow: String, title: String) {
    Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
        Text(eyebrow, color = AppColors.TextSecondary, fontSize = 11.5.sp)
        Text(title, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Bold)
    }
}

@Composable
private fun SectionHeader(title: String) {
    Text(
        text = title,
        color = Color.White,
        fontSize = 19.sp,
        fontWeight = FontWeight.Bold,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp)
    )
}

@Composable
fun CircularDownloadButton(
    progress: Float?,
    isDownloaded: Boolean,
    accent: Color,
    onClick: () -> Unit
) {
    Box(
        modifier = Modifier
            .requiredSize(42.dp)
            .clip(CircleShape)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        when {
            progress != null && progress < 0f -> {
                CircularProgressIndicator(
                    color = accent,
                    strokeWidth = 2.8.dp,
                    modifier = Modifier.size(26.dp)
                )
            }
            progress != null -> {
                val pct = (progress.coerceIn(0f, 1f) * 100f).toInt()
                Canvas(modifier = Modifier.size(34.dp)) {
                    val strokePx = 3.dp.toPx()
                    drawArc(
                        color = Color.White.copy(alpha = 0.24f),
                        startAngle = 0f,
                        sweepAngle = 360f,
                        useCenter = false,
                        style = Stroke(width = strokePx)
                    )
                    drawArc(
                        color = accent,
                        startAngle = -90f,
                        sweepAngle = (progress.coerceIn(0.02f, 1f) * 360f),
                        useCenter = false,
                        style = Stroke(width = strokePx, cap = StrokeCap.Round)
                    )
                }
                Text(
                    text = "$pct%",
                    color = Color.White,
                    fontSize = 9.5.sp,
                    fontWeight = FontWeight.Bold,
                    maxLines = 1,
                    softWrap = false
                )
            }
            isDownloaded -> Icon(
                Icons.Rounded.DownloadDone,
                contentDescription = "Đã tải",
                tint = AppColors.SpotifyGreen,
                modifier = Modifier.size(24.dp)
            )
            else -> Icon(
                Icons.Rounded.Download,
                contentDescription = "Tải xuống",
                tint = Color.White,
                modifier = Modifier.size(24.dp)
            )
        }
    }
}

@Composable
private fun TrackActionButtons(
    track: TrackItem,
    isDownloaded: Boolean,
    downloadProgress: Float?,
    accent: Color,
    onDownload: () -> Unit,
    onDeleteDownload: () -> Unit,
    onInfo: () -> Unit
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (downloadProgress != null) {
            CircularDownloadButton(
                progress = downloadProgress,
                isDownloaded = isDownloaded,
                accent = accent
            ) {
                if (isDownloaded) onDeleteDownload() else onDownload()
            }
        } else if (isDownloaded) {
            Icon(
                Icons.Rounded.DownloadDone,
                contentDescription = "Đã tải offline",
                tint = AppColors.SpotifyGreen,
                modifier = Modifier.size(16.dp).padding(end = 2.dp)
            )
        }
        IconButton(onClick = onInfo, modifier = Modifier.size(34.dp)) {
            Icon(
                Icons.Rounded.MoreVert,
                contentDescription = "Tùy chọn bài hát",
                tint = AppColors.TextSecondary,
                modifier = Modifier.size(20.dp)
            )
        }
    }
}

@Composable
private fun YouTubeMusicLogoIcon(modifier: Modifier = Modifier) {
    Canvas(modifier = modifier) {
        val r = size.minDimension / 2f
        val c = Offset(size.width / 2f, size.height / 2f)
        drawCircle(color = AppColors.YtmAccent, radius = r, center = c)
        drawCircle(
            color = Color.White.copy(alpha = 0.92f),
            radius = r * 0.64f,
            center = c,
            style = Stroke(width = r * 0.09f)
        )
        val tri = Path().apply {
            moveTo(c.x - r * 0.19f, c.y - r * 0.30f)
            lineTo(c.x + r * 0.33f, c.y)
            lineTo(c.x - r * 0.19f, c.y + r * 0.30f)
            close()
        }
        drawPath(tri, color = Color.White)
    }
}

@Composable
private fun SpotifyLogoIcon(modifier: Modifier = Modifier) {
    Canvas(modifier = modifier) {
        val w = size.width
        val h = size.height
        val r = size.minDimension / 2f
        drawCircle(color = AppColors.SpotifyGreen, radius = r, center = Offset(w / 2f, h / 2f))

        fun wave(yFrac: Float, spanFrac: Float, archFrac: Float, strokeFrac: Float) {
            val path = Path().apply {
                val startX = w * (0.5f - spanFrac / 2f)
                val endX = w * (0.5f + spanFrac / 2f)
                val baseY = h * yFrac
                moveTo(startX, baseY + h * archFrac * 0.45f)
                quadraticTo(
                    w * 0.48f,
                    baseY - h * archFrac,
                    endX,
                    baseY + h * archFrac * 0.65f
                )
            }
            drawPath(
                path = path,
                color = Color(0xFF0A0C0E),
                style = Stroke(width = h * strokeFrac, cap = StrokeCap.Round)
            )
        }
        wave(0.39f, 0.56f, 0.10f, 0.105f)
        wave(0.55f, 0.47f, 0.085f, 0.09f)
        wave(0.70f, 0.38f, 0.07f, 0.078f)
    }
}

@Composable
private fun ErrorBanner(message: String, onRetry: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = Color(0xFF2E1A1E),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 8.dp)
    ) {
        Row(
            modifier = Modifier.padding(12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(message, color = Color(0xFFFFB4B4), fontSize = 12.5.sp, modifier = Modifier.weight(1f))
            TextButton(onClick = onRetry) {
                Text("Thử lại", color = Color.White)
            }
        }
    }
}

@Composable
internal fun CompactSearchBar(
    query: String, onQuery: (String) -> Unit, hint: String, accent: Color,
    inset: androidx.compose.ui.unit.Dp = 16.dp, onSearch: () -> Unit
) {
    // Guaranteed single-line compact search bar (fixes 2-line wrapping on mobile)
    Surface(
        shape = RoundedCornerShape(24.dp),
        color = Color(0xFF1E2028),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = inset, vertical = 6.dp)
            .height(46.dp)
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(
                Icons.Rounded.Search,
                contentDescription = null,
                tint = AppColors.TextSecondary,
                modifier = Modifier.size(20.dp)
            )
            Spacer(Modifier.width(10.dp))
            Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                if (query.isEmpty()) {
                    Text(
                        text = hint,
                        color = AppColors.TextSecondary,
                        fontSize = 14.5.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                BasicTextField(
                    value = query,
                    onValueChange = { onQuery(it) },
                    singleLine = true,
                    maxLines = 1,
                    textStyle = TextStyle(color = Color.White, fontSize = 15.sp),
                    cursorBrush = SolidColor(accent),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                    keyboardActions = KeyboardActions(onSearch = {
                        onSearch()
                    }),
                    modifier = Modifier.fillMaxWidth()
                )
            }
            if (query.isNotEmpty()) {
                IconButton(
                    onClick = { onQuery("") },
                    modifier = Modifier.size(30.dp)
                ) {
                    Icon(
                        Icons.Rounded.Close,
                        contentDescription = "Xoá",
                        tint = AppColors.TextSecondary,
                        modifier = Modifier.size(18.dp)
                    )
                }
            }
        }
    }
}

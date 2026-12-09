package com.ytmrs.lossless.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel

@Composable
fun PlatformTopBar(state: AppUiState, vm: PlayerViewModel) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val accent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .statusBarsPadding()
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Surface(
            shape = RoundedCornerShape(50),
            color = Color.White.copy(alpha = 0.08f)
        ) {
            Row(modifier = Modifier.padding(3.dp)) {
                PlatformPill("YT Music", !isSp, AppColors.YtmAccent) { vm.switchPlatform(PlatformMode.YOUTUBE) }
                PlatformPill("Spotify", isSp, AppColors.SpotifyGreen) { vm.switchPlatform(PlatformMode.SPOTIFY) }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .size(8.dp)
                    .clip(CircleShape)
                    .background(if (state.connected) accent else Color(0xFFEF5350))
            )
            IconButton(onClick = { vm.refreshAll() }) {
                Icon(Icons.Rounded.Refresh, contentDescription = "Refresh", tint = AppColors.TextSecondary)
            }
        }
    }
}

@Composable
private fun PlatformPill(label: String, selected: Boolean, accent: Color, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(50),
        color = if (selected) accent else Color.Transparent,
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            color = if (selected && accent == AppColors.SpotifyGreen) Color(0xFF07140B) else Color.White,
            fontSize = 13.sp,
            fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp)
        )
    }
}

@Composable
fun HomeScreen(state: AppUiState, vm: PlayerViewModel) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val accent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    var selectedChip by remember { mutableStateOf("All") }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = 140.dp)
    ) {
        if (state.error != null) {
            item {
                ErrorBanner(state.error) { vm.refreshAll() }
            }
        }

        if (isSp) {
            // Spotify Android Home: greeting + 2-column quick-access grid + shelves + recommended tracks
            item {
                Text(
                    text = state.spotifyHome.greeting.ifBlank { "Good evening" },
                    color = Color.White,
                    fontSize = 24.sp,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp)
                )
            }
            val shortcuts = state.spotifyHome.shelves.firstOrNull()?.cards?.take(6).orEmpty()
            if (shortcuts.isNotEmpty()) {
                item {
                    Column(
                        modifier = Modifier.padding(horizontal = 16.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        shortcuts.chunked(2).forEach { pair ->
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                                pair.forEach { card ->
                                    SpotifyShortcutTile(card, modifier = Modifier.weight(1f)) {
                                        card.track?.let { vm.playTrack(it) } ?: vm.submitSearch(card.title)
                                    }
                                }
                                if (pair.size == 1) Spacer(Modifier.weight(1f))
                            }
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                }
            }
            if (state.spotifyHome.recommendedTracks.isNotEmpty()) {
                item { SectionHeader("Recommended for you") }
                itemsIndexed(state.spotifyHome.recommendedTracks.take(8)) { idx, t ->
                    TrackRow(t, state.currentTrack?.id == t.id, accent) {
                        vm.playQueue(state.spotifyHome.recommendedTracks, idx)
                    }
                }
            }
            state.spotifyHome.shelves.drop(1).forEach { shelf ->
                if (shelf.cards.isNotEmpty()) {
                    item { SectionHeader(shelf.title) }
                    item { CardShelfRow(shelf.cards) { c -> c.track?.let { vm.playTrack(it) } ?: vm.submitSearch(c.title) } }
                }
            }
        } else {
            // YouTube Music Android Home: mood filter chips + Quick picks + shelves
            item {
                LazyRow(
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(listOf("All", "Relax", "Energize", "Workout", "Focus", "Commute")) { chip ->
                        val active = chip == selectedChip
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = if (active) Color.White else Color.White.copy(alpha = 0.1f),
                            modifier = Modifier.clickable { selectedChip = chip }
                        ) {
                            Text(
                                text = chip,
                                color = if (active) Color.Black else Color.White,
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp)
                            )
                        }
                    }
                }
            }
            if (state.ytmHome.quickPicks.isNotEmpty()) {
                item { SectionHeader("Quick picks") }
                itemsIndexed(state.ytmHome.quickPicks.take(10)) { idx, t ->
                    TrackRow(t, state.currentTrack?.id == t.id, accent) {
                        vm.playQueue(state.ytmHome.quickPicks, idx)
                    }
                }
            }
            state.ytmHome.shelves.forEach { shelf ->
                if (shelf.cards.isNotEmpty()) {
                    item { SectionHeader(shelf.title) }
                    item { CardShelfRow(shelf.cards) { c -> c.track?.let { vm.playTrack(it) } ?: vm.submitSearch(c.title) } }
                }
            }
        }

        if (state.loadingHome) {
            item {
                Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = accent)
                }
            }
        }
    }
}

@Composable
fun SearchScreen(state: AppUiState, vm: PlayerViewModel) {
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent
    val hint = if (state.platform == PlatformMode.SPOTIFY) "What do you want to play?" else "Search songs, albums, artists..."

    Column(modifier = Modifier.fillMaxSize()) {
        OutlinedTextField(
            value = state.searchQuery,
            onValueChange = { vm.onSearchQueryChanged(it) },
            placeholder = { Text(hint, color = AppColors.TextSecondary) },
            leadingIcon = { Icon(Icons.Rounded.Search, contentDescription = null, tint = AppColors.TextSecondary) },
            trailingIcon = {
                if (state.searchQuery.isNotEmpty()) {
                    IconButton(onClick = { vm.onSearchQueryChanged("") }) {
                        Icon(Icons.Rounded.Close, contentDescription = "Clear", tint = AppColors.TextSecondary)
                    }
                }
            },
            singleLine = true,
            shape = RoundedCornerShape(12.dp),
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { vm.submitSearch() }),
            colors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = accent,
                unfocusedBorderColor = AppColors.GlassBorder,
                focusedContainerColor = Color.White.copy(alpha = 0.08f),
                unfocusedContainerColor = Color.White.copy(alpha = 0.06f),
                focusedTextColor = Color.White,
                unfocusedTextColor = Color.White
            ),
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 6.dp)
        )

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(bottom = 140.dp)
        ) {
            if (state.loadingSearch) {
                item {
                    Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(color = accent)
                    }
                }
            }

            // Show live suggestions (recent searches + autocomplete terms + instant top hits)
            val showSuggestions = state.searchResults == null
            if (showSuggestions) {
                if (state.searchQuery.isBlank() && state.recentSearches.isNotEmpty()) {
                    item { SectionHeader("Recent searches") }
                    items(state.recentSearches) { recent ->
                        SuggestionTermRow(recent, isHistory = true) { vm.submitSearch(recent) }
                    }
                }
                if (state.suggest.suggestions.isNotEmpty()) {
                    items(state.suggest.suggestions) { term ->
                        SuggestionTermRow(term.text, isHistory = term.forget != null) { vm.submitSearch(term.text) }
                    }
                }
                if (state.suggest.hits.isNotEmpty()) {
                    item { SectionHeader("Top results") }
                    items(state.suggest.hits) { hit ->
                        InstantHitRow(hit) {
                            hit.track?.let { vm.playTrack(it) } ?: vm.submitSearch(hit.title)
                        }
                    }
                }
            } else {
                val res = state.searchResults!!
                if (res.tracks.isNotEmpty()) {
                    item { SectionHeader("Songs") }
                    itemsIndexed(res.tracks) { idx, t ->
                        TrackRow(t, state.currentTrack?.id == t.id, accent) {
                            vm.playQueue(res.tracks, idx)
                        }
                    }
                }
                if (res.artists.isNotEmpty()) {
                    item { SectionHeader("Artists") }
                    item { CardShelfRow(res.artists) { vm.submitSearch(it.title) } }
                }
                if (res.albums.isNotEmpty()) {
                    item { SectionHeader("Albums") }
                    item { CardShelfRow(res.albums) { vm.submitSearch(it.title) } }
                }
                if (res.playlists.isNotEmpty()) {
                    item { SectionHeader("Playlists") }
                    item { CardShelfRow(res.playlists) { vm.submitSearch(it.title) } }
                }
            }
        }
    }
}

@Composable
fun LibraryScreen(state: AppUiState, vm: PlayerViewModel) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val accent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    val likedTracks = if (isSp) state.spotifyLibrary.likedTracks else state.ytmLibrary.liked
    val playlists = if (isSp) state.spotifyLibrary.playlists else state.ytmLibrary.playlists

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = 140.dp)
    ) {
        item {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 10.dp)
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
                    Icon(Icons.Rounded.Favorite, contentDescription = null, tint = Color.White, modifier = Modifier.size(34.dp))
                    Spacer(Modifier.width(14.dp))
                    Column {
                        Text("Liked Songs", color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold)
                        val count = if (isSp && state.spotifyLibrary.likedTotal > 0) state.spotifyLibrary.likedTotal else likedTracks.size
                        Text("$count tracks", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp)
                    }
                }
            }
        }
        if (playlists.isNotEmpty()) {
            item { SectionHeader("Playlists") }
            item { CardShelfRow(playlists) { vm.submitSearch(it.title) } }
        }
        if (likedTracks.isNotEmpty()) {
            item { SectionHeader("Tracks") }
            itemsIndexed(likedTracks) { idx, t ->
                TrackRow(t, state.currentTrack?.id == t.id, accent) {
                    vm.playQueue(likedTracks, idx)
                }
            }
        }
    }
}

@Composable
fun SettingsScreen(state: AppUiState, vm: PlayerViewModel) {
    var draftUrl by remember(state.serverUrl) { mutableStateOf(state.serverUrl) }
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text("ytm-rs Lossless Android", color = Color.White, fontSize = 22.sp, fontWeight = FontWeight.Bold)
        Text(
            text = "Connect to your PC running `ytm-rs --web` (e.g. http://192.168.1.10:26541 or http://127.0.0.1:26541 via adb reverse).",
            color = AppColors.TextSecondary,
            fontSize = 13.sp
        )
        OutlinedTextField(
            value = draftUrl,
            onValueChange = { draftUrl = it },
            label = { Text("Server URL") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )
        Button(
            onClick = { vm.updateServerUrl(draftUrl) },
            colors = ButtonDefaults.buttonColors(containerColor = accent)
        ) {
            Text("Save & Connect", color = if (state.platform == PlatformMode.SPOTIFY) Color.Black else Color.White, fontWeight = FontWeight.Bold)
        }
        Text(
            text = if (state.connected) "Status: Connected (${state.serverUrl})" else "Status: Disconnected",
            color = if (state.connected) AppColors.SpotifyGreen else Color(0xFFEF5350),
            fontSize = 14.sp,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
fun MiniPlayerBar(
    state: AppUiState,
    vm: PlayerViewModel,
    onOpenNowPlaying: () -> Unit
) {
    val track = state.currentTrack ?: return
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent
    val liked = track.id in state.likedIds

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = Color(0xFF1C1E26),
        tonalElevation = 6.dp,
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 10.dp, vertical = 4.dp)
            .clickable(onClick = onOpenNowPlaying)
    ) {
        Column {
            // Crisp top progress hairline (always visible with >= 1dp width when playing)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(2.5.dp)
                    .background(Color.White.copy(alpha = 0.14f))
            ) {
                val frac = state.progressFraction
                if (frac > 0f) {
                    Box(
                        modifier = Modifier
                            .fillMaxHeight()
                            .fillMaxWidth(frac.coerceAtLeast(0.01f))
                            .background(accent)
                    )
                }
            }
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                AsyncImage(
                    model = track.thumb,
                    contentDescription = track.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .size(44.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(Color(0xFF282A34))
                )
                Spacer(Modifier.width(10.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(track.title, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(
                        text = buildString {
                            append(track.artist)
                            if (state.qualityBadge.isNotBlank()) append(" · ${state.qualityBadge}")
                        },
                        color = AppColors.TextSecondary,
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                IconButton(onClick = { vm.toggleLike(track) }) {
                    Icon(
                        imageVector = if (liked) Icons.Rounded.Favorite else Icons.Rounded.FavoriteBorder,
                        contentDescription = "Like",
                        tint = if (liked) accent else AppColors.TextSecondary
                    )
                }
                IconButton(onClick = { vm.togglePlayPause() }) {
                    Icon(
                        imageVector = if (state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                        contentDescription = "Play/Pause",
                        tint = Color.White,
                        modifier = Modifier.size(28.dp)
                    )
                }
            }
        }
    }
}

@Composable
fun TrackRow(track: TrackItem, highlight: Boolean, accent: Color, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        AsyncImage(
            model = track.thumb,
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
                fontSize = 12.sp
            )
        }
    }
}

@Composable
private fun SuggestionTermRow(text: String, isHistory: Boolean, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 18.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            imageVector = if (isHistory) Icons.Rounded.History else Icons.Rounded.Search,
            contentDescription = null,
            tint = AppColors.TextSecondary,
            modifier = Modifier.size(20.dp)
        )
        Spacer(Modifier.width(14.dp))
        Text(text, color = Color.White, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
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
            model = card.thumb,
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
        shape = RoundedCornerShape(8.dp),
        color = Color.White.copy(alpha = 0.08f),
        modifier = modifier
            .height(54.dp)
            .clickable(onClick = onClick)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            AsyncImage(
                model = card.thumb,
                contentDescription = card.title,
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .size(54.dp)
                    .background(Color(0xFF22242C))
            )
            Spacer(Modifier.width(10.dp))
            Text(
                text = card.title,
                color = Color.White,
                fontSize = 13.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(end = 8.dp)
            )
        }
    }
}

@Composable
private fun CardShelfRow(cards: List<CardItem>, onClick: (CardItem) -> Unit) {
    LazyRow(
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        items(cards) { c ->
            Column(
                modifier = Modifier
                    .width(136.dp)
                    .clickable { onClick(c) }
            ) {
                AsyncImage(
                    model = c.thumb,
                    contentDescription = c.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier
                        .size(136.dp)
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
private fun SectionHeader(title: String) {
    Text(
        text = title,
        color = Color.White,
        fontSize = 18.sp,
        fontWeight = FontWeight.Bold,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp)
    )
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
                Text("Retry", color = Color.White)
            }
        }
    }
}

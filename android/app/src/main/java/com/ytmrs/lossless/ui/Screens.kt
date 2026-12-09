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
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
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
    val signedIn = if (isSp) state.spotifySignedIn else state.ytmSignedIn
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
            Surface(
                shape = RoundedCornerShape(50),
                color = if (state.qualityMode == AudioQualityMode.AUTO_LOSSLESS) {
                    Color(0xFF1DB954).copy(alpha = 0.16f)
                } else {
                    Color.White.copy(alpha = 0.08f)
                },
                modifier = Modifier.clickable { vm.selectTab(MainTab.SETTINGS) }
            ) {
                Text(
                    text = if (state.qualityMode == AudioQualityMode.AUTO_LOSSLESS) "FLAC" else "YTM",
                    color = if (state.qualityMode == AudioQualityMode.AUTO_LOSSLESS) AppColors.SpotifyGreen else AppColors.TextSecondary,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp)
                )
            }
            Spacer(Modifier.width(4.dp))
            IconButton(
                onClick = {
                    if (!signedIn) vm.openLogin(state.platform) else vm.selectTab(MainTab.SETTINGS)
                }
            ) {
                Icon(
                    imageVector = if (signedIn) Icons.Rounded.AccountCircle else Icons.Rounded.PersonOutline,
                    contentDescription = "Account",
                    tint = if (signedIn) Color.White else AppColors.TextSecondary
                )
            }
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
            val remainingShelves = if (shortcuts.isNotEmpty()) state.spotifyHome.shelves.drop(1) else state.spotifyHome.shelves
            remainingShelves.forEach { shelf ->
                if (shelf.cards.isNotEmpty()) {
                    item { SectionHeader(shelf.title) }
                    item { CardShelfRow(shelf.cards) { c -> vm.openCard(c) } }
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
                        val active = chip == state.selectedYtmMood
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = if (active) Color.White else Color.White.copy(alpha = 0.1f),
                            modifier = Modifier.clickable { vm.selectYtmMood(chip) }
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
                    item { CardShelfRow(shelf.cards) { c -> vm.openCard(c) } }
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

            if (state.searchResults == null) {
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
                            vm.openCard(hit)
                        }
                    }
                }
            } else {
                val res = state.searchResults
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
                    item { CardShelfRow(res.artists) { vm.openCard(it) } }
                }
                if (res.albums.isNotEmpty()) {
                    item { SectionHeader("Albums") }
                    item { CardShelfRow(res.albums) { vm.openCard(it) } }
                }
                if (res.playlists.isNotEmpty()) {
                    item { SectionHeader("Playlists") }
                    item { CardShelfRow(res.playlists) { vm.openCard(it) } }
                }
            }
        }
    }
}

@Composable
fun LibraryScreen(state: AppUiState, vm: PlayerViewModel) {
    val isSp = state.platform == PlatformMode.SPOTIFY
    val accent = if (isSp) AppColors.SpotifyGreen else AppColors.YtmAccent
    val signedIn = if (isSp) state.spotifySignedIn else state.ytmSignedIn
    val likedTracks = if (isSp) state.spotifyLibrary.likedTracks else state.ytmLibrary.liked
    val playlists = if (isSp) state.spotifyLibrary.playlists else state.ytmLibrary.playlists

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = 140.dp)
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
                                text = if (isSp) "Sign in to Spotify (optional)" else "Sign in to YouTube Music (optional)",
                                color = Color.White,
                                fontSize = 15.sp,
                                fontWeight = FontWeight.Bold
                            )
                            Text(
                                text = "Sync Liked Songs & personal playlists. Playback works without signing in.",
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
                                text = "Sign in",
                                color = if (isSp) Color.Black else Color.White,
                                fontWeight = FontWeight.Bold
                            )
                        }
                    }
                }
            }
        }

        // Offline Downloads Banner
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
                            Text("Offline Downloads", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                            Text("${state.downloadedTracks.size} tracks saved locally", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp)
                        }
                    }
                }
            }
        }

        // Liked Songs Hero Card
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
                            Text("Liked Songs", color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold)
                            val count = if (isSp && state.spotifyLibrary.likedTotal > 0) state.spotifyLibrary.likedTotal else likedTracks.size
                            Text("$count tracks", color = Color.White.copy(alpha = 0.85f), fontSize = 13.sp)
                        }
                    }
                }
            }
        }

        if (playlists.isNotEmpty()) {
            item { SectionHeader("Playlists") }
            item { CardShelfRow(playlists) { vm.openCard(it) } }
        }

        if (state.downloadedTracks.isNotEmpty()) {
            item { SectionHeader("Downloaded Tracks") }
            itemsIndexed(state.downloadedTracks) { idx, t ->
                TrackRow(
                    track = t,
                    highlight = state.currentTrack?.id == t.id,
                    accent = accent,
                    trailingIcon = {
                        IconButton(onClick = { vm.deleteDownload(t.id) }) {
                            Icon(Icons.Rounded.DeleteOutline, contentDescription = "Delete", tint = AppColors.TextSecondary)
                        }
                    }
                ) {
                    vm.playQueue(state.downloadedTracks, idx)
                }
            }
        }

        if (likedTracks.isNotEmpty()) {
            item { SectionHeader("Liked Tracks") }
            itemsIndexed(likedTracks) { idx, t ->
                TrackRow(t, state.currentTrack?.id == t.id, accent) {
                    vm.playQueue(likedTracks, idx)
                }
            }
        }

        if (state.loadingLibrary) {
            item {
                Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(color = accent)
                }
            }
        }
    }
}

@Composable
fun CollectionDetailScreen(
    detail: CollectionDetail,
    state: AppUiState,
    vm: PlayerViewModel
) {
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent
    val downloadedIds = remember(state.downloadedTracks) { state.downloadedTracks.map { it.id }.toSet() }

    Column(modifier = Modifier.fillMaxSize()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = { vm.closeCollection() }) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Back", tint = Color.White)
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
            contentPadding = PaddingValues(bottom = 140.dp)
        ) {
            item {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 24.dp, vertical = 8.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    AsyncImage(
                        model = detail.thumb,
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
                                Icon(Icons.Rounded.PlayArrow, contentDescription = null, tint = if (state.platform == PlatformMode.SPOTIFY) Color.Black else Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text(
                                    text = "Play",
                                    color = if (state.platform == PlatformMode.SPOTIFY) Color.Black else Color.White,
                                    fontWeight = FontWeight.Bold
                                )
                            }
                            OutlinedButton(
                                onClick = { vm.playQueue(detail.tracks.shuffled(), 0) },
                                shape = RoundedCornerShape(50)
                            ) {
                                Icon(Icons.Rounded.Shuffle, contentDescription = null, tint = Color.White)
                                Spacer(Modifier.width(6.dp))
                                Text("Shuffle", color = Color.White)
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
                val isBusy = t.id in state.downloadingIds
                TrackRow(
                    track = t,
                    highlight = state.currentTrack?.id == t.id,
                    accent = accent,
                    trailingIcon = {
                        when {
                            isBusy -> CircularProgressIndicator(
                                color = accent,
                                strokeWidth = 2.dp,
                                modifier = Modifier.size(18.dp)
                            )
                            isDl -> Icon(
                                Icons.Rounded.CheckCircle,
                                contentDescription = "Downloaded",
                                tint = AppColors.SpotifyGreen,
                                modifier = Modifier.size(20.dp)
                            )
                            else -> IconButton(onClick = { vm.downloadTrack(t) }) {
                                Icon(
                                    Icons.Rounded.Download,
                                    contentDescription = "Download",
                                    tint = AppColors.TextSecondary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                        }
                    }
                ) {
                    vm.playQueue(detail.tracks, idx)
                }
            }
        }
    }
}

@Composable
fun SettingsScreen(state: AppUiState, vm: PlayerViewModel) {
    val accent = if (state.platform == PlatformMode.SPOTIFY) AppColors.SpotifyGreen else AppColors.YtmAccent

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp, 12.dp, 16.dp, 140.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        item {
            Text("Settings", color = Color.White, fontSize = 24.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(2.dp))
            Text(
                text = "100% Standalone Android Engine — YouTube Music, Spotify, Lossless FLAC & Synced Lyrics directly on device.",
                color = AppColors.TextSecondary,
                fontSize = 13.sp
            )
        }

        // Audio Quality Mode
        item {
            SectionHeader("Audio Quality")
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                QualityOptionCard(
                    title = "Auto Lossless FLAC",
                    subtitle = "Monochrome 24-bit/16-bit FLAC -> NetEase FLAC/320k -> YouTube Music Opus",
                    selected = state.qualityMode == AudioQualityMode.AUTO_LOSSLESS,
                    accent = accent
                ) {
                    vm.setQualityMode(AudioQualityMode.AUTO_LOSSLESS)
                }
                QualityOptionCard(
                    title = "YouTube Music Direct",
                    subtitle = "Fast direct Opus 160k / AAC stream from YouTube Music",
                    selected = state.qualityMode == AudioQualityMode.YTM_ONLY,
                    accent = accent
                ) {
                    vm.setQualityMode(AudioQualityMode.YTM_ONLY)
                }
            }
        }

        // Optional Accounts
        item {
            SectionHeader("Accounts (Optional)")
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                AccountCard(
                    name = "YouTube Music",
                    subtitle = if (state.ytmSignedIn) "Signed in — syncing personal Home & Liked Songs" else "Guest mode active (sign in to sync library)",
                    signedIn = state.ytmSignedIn,
                    accent = AppColors.YtmAccent,
                    onSignIn = { vm.openLogin(PlatformMode.YOUTUBE) },
                    onSignOut = { vm.signOutGoogle() }
                )
                AccountCard(
                    name = "Spotify",
                    subtitle = if (state.spotifySignedIn) "Signed in — syncing playlists & Liked Songs" else "Guest mode active (sign in to sync library)",
                    signedIn = state.spotifySignedIn,
                    accent = AppColors.SpotifyGreen,
                    onSignIn = { vm.openLogin(PlatformMode.SPOTIFY) },
                    onSignOut = { vm.signOutSpotify() }
                )
            }
        }

        // Offline Storage
        item {
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = Color.White.copy(alpha = 0.06f),
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable { vm.selectTab(MainTab.LIBRARY) }
            ) {
                Row(
                    modifier = Modifier.padding(16.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(Icons.Rounded.DownloadDone, contentDescription = null, tint = AppColors.SpotifyGreen)
                    Spacer(Modifier.width(12.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Offline Downloads", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Bold)
                        Text("${state.downloadedTracks.size} tracks stored locally", color = AppColors.TextSecondary, fontSize = 12.5.sp)
                    }
                    Icon(Icons.Rounded.ChevronRight, contentDescription = null, tint = AppColors.TextSecondary)
                }
            }
        }

        item {
            Text(
                text = "ytm-rs Lossless v0.4.4 Android (Standalone)",
                color = AppColors.TextSecondary,
                fontSize = 12.sp,
                modifier = Modifier.padding(top = 6.dp)
            )
        }
    }
}

@Composable
private fun QualityOptionCard(
    title: String,
    subtitle: String,
    selected: Boolean,
    accent: Color,
    onClick: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = if (selected) accent.copy(alpha = 0.14f) else Color.White.copy(alpha = 0.06f),
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
    ) {
        Row(
            modifier = Modifier.padding(14.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            RadioButton(
                selected = selected,
                onClick = onClick,
                colors = RadioButtonDefaults.colors(selectedColor = accent, unselectedColor = AppColors.TextSecondary)
            )
            Spacer(Modifier.width(8.dp))
            Column {
                Text(title, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.sp)
            }
        }
    }
}

@Composable
private fun AccountCard(
    name: String,
    subtitle: String,
    signedIn: Boolean,
    accent: Color,
    onSignIn: () -> Unit,
    onSignOut: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = Color.White.copy(alpha = 0.06f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(14.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(name, color = Color.White, fontSize = 15.5.sp, fontWeight = FontWeight.Bold)
                Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.sp)
            }
            Spacer(Modifier.width(10.dp))
            if (signedIn) {
                OutlinedButton(onClick = onSignOut) {
                    Text("Sign out", color = Color.White)
                }
            } else {
                Button(
                    onClick = onSignIn,
                    colors = ButtonDefaults.buttonColors(containerColor = accent)
                ) {
                    Text(
                        text = "Sign in",
                        color = if (accent == AppColors.SpotifyGreen) Color.Black else Color.White,
                        fontWeight = FontWeight.Bold
                    )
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
                fontSize = 12.sp,
                modifier = Modifier.padding(end = if (trailingIcon != null) 6.dp else 0.dp)
            )
        }
        trailingIcon?.invoke()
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

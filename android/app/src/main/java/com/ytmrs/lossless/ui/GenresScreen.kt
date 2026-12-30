package com.ytmrs.lossless.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Album
import androidx.compose.material.icons.rounded.GridView
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel

private sealed interface GenreRoute {
    data object Root : GenreRoute
    data class SectionFull(val section: SpotifyBrowseSection) : GenreRoute
    data class Detail(val category: SpotifyBrowseCategory) : GenreRoute
}

@Composable
fun GenresScreen(
    state: AppUiState,
    vm: PlayerViewModel,
    bottomPadding: androidx.compose.ui.unit.Dp = 160.dp
) {
    val accent = rememberAnimatedPalette(state.artworkPalette).primary
    var backStack by remember(state.platform) { mutableStateOf(listOf<GenreRoute>(GenreRoute.Root)) }
    val currentRoute = backStack.lastOrNull() ?: GenreRoute.Root

    LaunchedEffect(state.platform) {
        vm.loadBrowseIfNeeded()
    }

    androidx.activity.compose.BackHandler(enabled = backStack.size > 1) {
        backStack = backStack.dropLast(1)
    }

    AnimatedContent(
        targetState = currentRoute,
        transitionSpec = {
            val forward = targetState !is GenreRoute.Root
            if (forward) {
                (slideInHorizontally(tween(240)) { it / 3 } + fadeIn(tween(200))) togetherWith
                    (slideOutHorizontally(tween(200)) { -it / 6 } + fadeOut(tween(150)))
            } else {
                (slideInHorizontally(tween(220)) { -it / 6 } + fadeIn(tween(180))) togetherWith
                    (slideOutHorizontally(tween(220)) { it / 3 } + fadeOut(tween(150)))
            }
        },
        label = "genres_route"
    ) { route ->
        when (route) {
            is GenreRoute.Root -> GenresRootView(
                sections = state.activeBrowseSections,
                loading = state.loadingActiveBrowse,
                accent = accent,
                bottomPadding = bottomPadding,
                onRefresh = { vm.refreshBrowse() },
                onPreview = vm::hydrateBrowseArtwork,
                onExpandSection = { sec ->
                    vm.hydrateBrowseArtwork(sec.categories)
                    backStack = backStack + GenreRoute.SectionFull(sec)
                },
                onSelectCategory = { cat ->
                    backStack = backStack + GenreRoute.Detail(cat)
                }
            )

            is GenreRoute.SectionFull -> {
                val live = state.activeBrowseSections.firstOrNull { it.id == route.section.id } ?: route.section
                GenreSectionFullView(
                    section = live,
                    bottomPadding = bottomPadding,
                    onBack = { backStack = backStack.dropLast(1) },
                    onSelectCategory = { cat ->
                        backStack = backStack + GenreRoute.Detail(cat)
                    }
                )
            }

            is GenreRoute.Detail -> GenreDetailPageView(
                category = route.category,
                state = state,
                vm = vm,
                accent = accent,
                bottomPadding = bottomPadding,
                onBack = { backStack = backStack.dropLast(1) },
                onOpenSubcategory = { next ->
                    backStack = backStack + GenreRoute.Detail(next)
                }
            )
        }
    }
}

@Composable
private fun GenresRootView(
    sections: List<SpotifyBrowseSection>,
    loading: Boolean,
    accent: Color,
    bottomPadding: androidx.compose.ui.unit.Dp,
    onRefresh: () -> Unit,
    onPreview: (List<SpotifyBrowseCategory>) -> Unit,
    onExpandSection: (SpotifyBrowseSection) -> Unit,
    onSelectCategory: (SpotifyBrowseCategory) -> Unit
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(top = 8.dp, bottom = bottomPadding),
        verticalArrangement = Arrangement.spacedBy(22.dp)
    ) {
        item {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(
                    text = "Thể loại",
                    color = Color.White,
                    fontSize = 26.sp,
                    fontWeight = FontWeight.Bold
                )
                IconButton(onClick = onRefresh) {
                    Icon(Icons.Rounded.Refresh, contentDescription = "Tải lại thể loại", tint = AppColors.TextSecondary)
                }
            }
        }

        if (loading && sections.isEmpty()) {
            item {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(top = 80.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp)
                    Text("Đang tải thể loại…", color = AppColors.TextSecondary, fontSize = 14.sp)
                }
            }
        } else if (sections.isEmpty()) {
            item {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(top = 80.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Icon(Icons.Rounded.GridView, contentDescription = null, tint = AppColors.TextSecondary, modifier = Modifier.size(40.dp))
                    Text("Chưa tải được danh sách thể loại", color = AppColors.TextSecondary, fontSize = 14.sp)
                    Button(
                        onClick = onRefresh,
                        colors = ButtonDefaults.buttonColors(containerColor = accent),
                        shape = RoundedCornerShape(50)
                    ) {
                        Text("Thử lại", color = Color.White, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        } else {
            items(sections, key = { it.id }) { section ->
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = section.title,
                            color = Color.White,
                            fontSize = 20.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier.weight(1f),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (section.categories.size > 6) {
                            Text(
                                text = "Xem tất cả",
                                color = AppColors.TextSecondary,
                                fontSize = 13.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier
                                    .clickable { onExpandSection(section) }
                                    .padding(vertical = 4.dp, horizontal = 4.dp)
                            )
                        }
                    }
                    val preview = if (section.categories.size > 6) section.categories.take(6) else section.categories
                    LaunchedEffect(preview.map { it.uri }, loading) {
                        if (!loading) onPreview(preview)
                    }
                    GenreTwoColumnGrid(preview, onSelectCategory)
                }
            }
        }
    }
}

@Composable
private fun GenreSectionFullView(
    section: SpotifyBrowseSection,
    bottomPadding: androidx.compose.ui.unit.Dp,
    onBack: () -> Unit,
    onSelectCategory: (SpotifyBrowseCategory) -> Unit
) {
    Column(modifier = Modifier.fillMaxSize()) {
        GenreHeaderBar(title = section.title, onBack = onBack)
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(top = 6.dp, bottom = bottomPadding)
        ) {
            item {
                GenreTwoColumnGrid(section.categories, onSelectCategory)
            }
        }
    }
}

@Composable
private fun GenreDetailPageView(
    category: SpotifyBrowseCategory,
    state: AppUiState,
    vm: PlayerViewModel,
    accent: Color,
    bottomPadding: androidx.compose.ui.unit.Dp,
    onBack: () -> Unit,
    onOpenSubcategory: (SpotifyBrowseCategory) -> Unit
) {
    val page = state.browsePages[category.uri]
    val loading = category.uri in state.loadingBrowsePages && page == null

    LaunchedEffect(category.uri) {
        vm.loadBrowsePage(category.uri, category.title)
    }

    val tileBase = parseGenreColor(category.colorHex)
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(
                Brush.verticalGradient(
                    colors = listOf(
                        tileBase.copy(alpha = 0.28f),
                        Color.Transparent,
                        Color.Transparent
                    )
                )
            )
    ) {
        GenreHeaderBar(title = page?.title?.ifBlank { category.title } ?: category.title, onBack = onBack)
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(top = 4.dp, bottom = bottomPadding),
            verticalArrangement = Arrangement.spacedBy(20.dp)
        ) {
            if (loading) {
                item {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(top = 80.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        CircularProgressIndicator(color = accent, strokeWidth = 2.5.dp)
                        Text("Đang tải ${category.title}…", color = AppColors.TextSecondary, fontSize = 14.sp)
                    }
                }
            } else if (page != null && (page.subcategories.isNotEmpty() || page.shelves.isNotEmpty())) {
                if (page.shelves.isNotEmpty()) {
                    item {
                        Text(
                            text = page.title.ifBlank { category.title },
                            color = Color.White,
                            fontSize = 30.sp,
                            fontWeight = FontWeight.Bold,
                            modifier = Modifier.padding(horizontal = 16.dp)
                        )
                    }
                }
                if (page.subcategories.isNotEmpty()) {
                    item {
                        GenreTwoColumnGrid(page.subcategories, onOpenSubcategory)
                    }
                }
                items(page.shelves, key = { it.title }) { shelf ->
                    if (shelf.cards.isNotEmpty()) {
                        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            Text(
                                text = shelf.title,
                                color = Color.White,
                                fontSize = 19.sp,
                                fontWeight = FontWeight.Bold,
                                modifier = Modifier.padding(horizontal = 16.dp)
                            )
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = 16.dp),
                                horizontalArrangement = Arrangement.spacedBy(14.dp)
                            ) {
                                items(shelf.cards) { card ->
                                    Column(
                                        modifier = Modifier
                                            .width(148.dp)
                                            .clickable { vm.openCard(card) }
                                    ) {
                                        AsyncImage(
                                            model = YtmEngine.upscaleThumb(card.thumb, 640),
                                            contentDescription = card.title,
                                            contentScale = ContentScale.Crop,
                                            modifier = Modifier
                                                .size(148.dp)
                                                .clip(if (card.round) CircleShape else RoundedCornerShape(8.dp))
                                                .background(Color(0xFF1E2028))
                                        )
                                        Spacer(Modifier.height(7.dp))
                                        Text(
                                            text = card.title,
                                            color = Color.White,
                                            fontSize = 13.5.sp,
                                            fontWeight = FontWeight.SemiBold,
                                            maxLines = 2,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                        if (card.subtitle.isNotBlank()) {
                                            Text(
                                                text = card.subtitle,
                                                color = AppColors.TextSecondary,
                                                fontSize = 11.5.sp,
                                                maxLines = 2,
                                                overflow = TextOverflow.Ellipsis
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                item {
                    Column(
                        modifier = Modifier.fillMaxWidth().padding(top = 80.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        Text("Chưa có nội dung cho ${category.title}", color = AppColors.TextSecondary, fontSize = 14.sp)
                        Button(
                            onClick = { vm.loadBrowsePage(category.uri, category.title, force = true) },
                            colors = ButtonDefaults.buttonColors(containerColor = accent),
                            shape = RoundedCornerShape(50)
                        ) {
                            Text("Thử lại", color = Color.White, fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun GenreHeaderBar(title: String, onBack: () -> Unit) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 6.dp)
            .height(44.dp)
    ) {
        Surface(
            shape = CircleShape,
            color = Color.White.copy(alpha = 0.12f),
            modifier = Modifier
                .size(38.dp)
                .align(Alignment.CenterStart)
                .clip(CircleShape).clickable(onClick = onBack)
        ) {
            Box(contentAlignment = Alignment.Center) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White, modifier = Modifier.size(20.dp))
            }
        }
        Text(
            text = title,
            color = Color.White,
            fontSize = 17.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier
                .align(Alignment.Center)
                .padding(horizontal = 52.dp)
        )
    }
}

@Composable
fun GenreTwoColumnGrid(
    categories: List<SpotifyBrowseCategory>,
    onSelect: (SpotifyBrowseCategory) -> Unit
) {
    Column(
        modifier = Modifier.padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        categories.chunked(2).forEach { pair ->
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                pair.forEach { cat ->
                    GenreTileCard(cat, modifier = Modifier.weight(1f)) { onSelect(cat) }
                }
                if (pair.size == 1) Spacer(Modifier.weight(1f))
            }
        }
    }
}

@Composable
fun GenreTileCard(
    category: SpotifyBrowseCategory,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    val base = parseGenreColor(category.colorHex)
    Box(
        modifier = modifier
            .height(98.dp)
            .clip(RoundedCornerShape(10.dp))
            .background(
                Brush.linearGradient(
                    colors = listOf(base, base.copy(alpha = 0.80f))
                )
            )
            .clickable(onClick = onClick)
    ) {
        Icon(
            Icons.Rounded.Album,
            contentDescription = null,
            tint = Color.White.copy(alpha = 0.32f),
            modifier = Modifier.size(60.dp).align(Alignment.BottomEnd).offset(x = 6.dp, y = 6.dp)
        )
        if (category.artworkUrl.isNotBlank()) {
            AsyncImage(
                model = YtmEngine.upscaleThumb(category.artworkUrl, 300),
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier
                    .size(68.dp)
                    .align(Alignment.BottomEnd)
                    .offset(x = 12.dp, y = 10.dp)
                    .rotate(25f)
                    .shadow(8.dp, RoundedCornerShape(6.dp))
                    .clip(RoundedCornerShape(6.dp))
            )
        }
        Text(
            text = category.title,
            color = Color.White,
            fontSize = 15.5.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier
                .align(Alignment.TopStart)
                .widthIn(max = 114.dp)
                .padding(start = 12.dp, top = 12.dp, end = 6.dp)
        )
    }
}

fun parseGenreColor(hex: String): Color {
    val cleaned = hex.trim().removePrefix("#")
    val rgb = cleaned.toLongOrNull(16) ?: return Color(0xFF477D95)
    return if (cleaned.length == 6) {
        Color(
            red = ((rgb ushr 16) and 0xFF).toInt(),
            green = ((rgb ushr 8) and 0xFF).toInt(),
            blue = (rgb and 0xFF).toInt()
        )
    } else {
        Color(0xFF477D95)
    }
}

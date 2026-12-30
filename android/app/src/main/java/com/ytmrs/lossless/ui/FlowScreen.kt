package com.ytmrs.lossless.ui

import androidx.activity.compose.BackHandler
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import coil.compose.AsyncImage
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.*
import kotlinx.coroutines.*
import java.time.LocalDate
import kotlin.math.*

private val ivory = AppColors.TextPrimary
private val muted = AppColors.TextSecondary
private val ink: Color @Composable get() = MaterialTheme.colorScheme.background
private val genres = listOf("Nhạc Trẻ", "Nhạc Hoa", "Nhạc Hàn", "Âu Mỹ", "Nhạc Nhật", "Nhạc Thái",
    "Trữ Tình", "Remix Việt", "Indie", "Rap Việt", "Acoustic", "Jazz", "Rock", "EDM", "R&B")
private val genreIcons = listOf(
    Icons.Rounded.Mic, Icons.Rounded.Piano, Icons.Rounded.AutoAwesome,
    Icons.Rounded.Public, Icons.Rounded.Album, Icons.Rounded.Headphones,
    Icons.Rounded.Favorite, Icons.Rounded.GraphicEq, Icons.Rounded.MusicNote,
    Icons.Rounded.RecordVoiceOver, Icons.Rounded.Spa, Icons.Rounded.LibraryMusic,
    Icons.Rounded.ElectricBolt, Icons.Rounded.Equalizer, Icons.Rounded.Sensors
)

@Composable
internal fun FlowBanner(open: () -> Unit) {
    val tint = flowAccent
    Row(Modifier.padding(horizontal = 16.dp, vertical = 6.dp).fillMaxWidth()
        .clip(RoundedCornerShape(18.dp)).background(Brush.horizontalGradient(
            listOf(tint.copy(.19f), MaterialTheme.colorScheme.surface)))
        .clickable(onClick = open).padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Rounded.GraphicEq, null, Modifier.size(44.dp).background(tint.copy(.15f), CircleShape).padding(9.dp), tint)
        Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
            Text("Flow · Dành cho bạn", color = ivory, fontWeight = FontWeight.Bold)
            Text("Nhạc hôm nay và radio cá nhân", color = muted, fontSize = 13.sp)
        }
        Icon(Icons.Rounded.ChevronRight, "Mở Flow", tint = tint)
    }
}

@Composable
private fun Action(label: String, enabled: Boolean = true, play: Boolean = false, onClick: () -> Unit) {
    Button(onClick, enabled = enabled, modifier = Modifier.fillMaxWidth().heightIn(min = 54.dp),
        colors = ButtonDefaults.buttonColors(containerColor = flowAccent, contentColor = ink,
            disabledContainerColor = flowAccent.copy(.4f), disabledContentColor = ivory.copy(.55f))) {
        if (play) {
            Icon(Icons.Rounded.PlayArrow, null)
            Spacer(Modifier.width(6.dp))
        }
        Text(label, fontWeight = FontWeight.Bold, fontSize = 16.sp)
    }
}

private fun Set<String>.flip(name: String) = if (name in this) this - name else this + name

@Composable
private fun Choice(name: String, index: Int, artist: Boolean, selected: Boolean,
                   track: TrackItem?, modifier: Modifier, toggle: () -> Unit) {
    Column(modifier.semantics { this.selected = selected }.clickable(onClick = toggle), horizontalAlignment = Alignment.CenterHorizontally) {
        val scheme = MaterialTheme.colorScheme
        val tone = lerp(scheme.primary, scheme.secondary, (index % 5) * .18f)
        val tile = tone.copy(if (selected) .56f else .27f).compositeOver(scheme.surface)
        val shape = if (artist) CircleShape else RoundedCornerShape(18.dp)
        Box(Modifier.fillMaxWidth().aspectRatio(1f).then(if (selected) Modifier.border(2.dp, flowAccent, shape) else Modifier)) {
            Box(Modifier.matchParentSize().clip(shape).background(Brush.verticalGradient(
                listOf(tile, scheme.surface)))) {
                if (artist) {
                    Text(name.take(1).uppercase(), Modifier.align(Alignment.Center), color = ivory,
                        fontSize = 38.sp, fontWeight = FontWeight.Bold)
                    track?.thumb?.let { AsyncImage(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
                } else {
                    Icon(genreIcons[index % genreIcons.size], null,
                        Modifier.align(Alignment.TopStart).padding(start = 10.dp, top = 14.dp).size(32.dp),
                        tint = lerp(flowAccent, ivory, if (selected) .65f else .24f))
                    Text(name, Modifier.align(Alignment.BottomStart).padding(9.dp), color = ivory,
                        fontWeight = FontWeight.Bold, fontSize = 15.sp)
                }
            }
            Box(Modifier.align(Alignment.TopEnd).padding(7.dp).size(24.dp).clip(CircleShape)
                .background(if (selected) flowAccent else Color.Black.copy(.32f)).border(2.dp, ivory, CircleShape),
                contentAlignment = Alignment.Center) {
                if (selected) Icon(Icons.Rounded.Check, null, Modifier.size(16.dp), tint = ink)
            }
        }
        if (artist) {
            Text(name, Modifier.padding(top = 7.dp), color = ivory, fontWeight = FontWeight.Bold,
                maxLines = 2, textAlign = TextAlign.Center, overflow = TextOverflow.Ellipsis)
            Text(track?.title.orEmpty(), color = muted, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

private enum class Step { DAILY, GENRE, ARTIST, INTRO, MOOD, VARIETY }

@Composable
internal fun FlowScreen(state: AppUiState, vm: PlayerViewModel, bottom: Dp, preferencesOnly: Boolean = false, close: () -> Unit) {
    key(state.platform, preferencesOnly) { FlowContent(state, vm, bottom, preferencesOnly, close) }
}

@Composable
private fun FlowContent(state: AppUiState, vm: PlayerViewModel, bottom: Dp, preferencesOnly: Boolean, close: () -> Unit) {
    val mode = state.platform
    val store = vm.flowStore
    var profile by remember(mode) { mutableStateOf(store.read(mode)) }
    var step by rememberSaveable { mutableStateOf(if (preferencesOnly) Step.GENRE else Step.DAILY) }
    var selected by rememberSaveable { mutableStateOf(ArrayList(profile.genres)) }
    var stars by rememberSaveable { mutableStateOf(ArrayList(profile.artists)) }
    var query by rememberSaveable { mutableStateOf("") }
    var pending by remember { mutableStateOf(false) }
    val day = LocalDate.now().toEpochDay().toInt()
    var daily by remember(day) { mutableStateOf(store.edition(mode,day)) }
    var radio by remember { mutableStateOf(emptyList<TrackItem>()) }
    var matches by remember { mutableStateOf(emptySet<String>()) }
    var sources by remember { mutableStateOf(emptyMap<String,List<String>>()) }
    var radioTurn by rememberSaveable { mutableIntStateOf(0) }
    var previousRadio by remember { mutableStateOf(emptyList<TrackItem>()) }
    var listeningToRadio by rememberSaveable { mutableStateOf(false) }
    val tracks = if (listeningToRadio) radio else daily
    var options by remember { mutableStateOf(emptyList<TrackItem>()) }
    var names by remember { mutableStateOf(emptyList<String>()) }
    var retry by remember { mutableIntStateOf(0) }
    val home = remember(state.spotifyHome, state.ytmHome, state.spotifyLibrary, state.ytmLibrary, mode) {
        if (mode == PlatformMode.SPOTIFY) state.spotifyHome.recommendedTracks + state.spotifyHome.recentlyPlayed +
            state.spotifyHome.shelves.flatMap { it.cards.mapNotNull { card -> card.track } } + state.spotifyLibrary.likedTracks
        else state.ytmHome.quickPicks + state.ytmHome.shelves.flatMap { it.cards.mapNotNull { card -> card.track } } +
            state.ytmLibrary.liked
    }
    LaunchedEffect(step, query, retry, home, state.likedIds, day, radioTurn) {
        pending = false
        if (step != Step.ARTIST && step != Step.DAILY) return@LaunchedEffect
        pending = true
        val artist = step == Step.ARTIST
        val taste = store.read(mode)
        val terms = if (artist) {
            options = emptyList()
            names = emptyList()
            if (query.isNotBlank()) delay(180)
            if (query.isBlank()) selected.take(6).map {
                when (it) {
                    "Nhạc Trẻ" -> "V-Pop"
                    "Nhạc Hàn" -> "K-Pop"
                    "Âu Mỹ" -> "Pop hits"
                    "Nhạc Nhật" -> "J-Pop"
                    else -> it
                }
            } else listOf(query.trim())
        } else {
            profile = taste
            if (daily.isEmpty() && !listeningToRadio) {
                daily = withContext(Dispatchers.Default) {
                    taste.rank(home, state.likedIds, emptySet(), day)
                }
            }
            taste.queries(day + radioTurn, home.size)
        }
        val uniqueTerms = terms.distinctBy { it.trim().lowercase() }
        val results = uniqueTerms.map { term ->
            async {
                val part = vm.flowSearch(mode, term)
                ensureActive()
                if (artist) {
                    options = options + part.tracks
                    names = names + part.artists.map { it.title }
                } else if (daily.isEmpty() && !listeningToRadio && part.tracks.isNotEmpty()) {
                    daily = taste.rank(part.tracks, state.likedIds, emptySet(), day)
                }
                part
            }
        }.awaitAll()
        // Round-robin prevents the first selected genre from filling the whole grid.
        val found = (0 until (results.maxOfOrNull { it.tracks.size } ?: 0)).flatMap { i ->
            results.mapNotNull { it.tracks.getOrNull(i) }
        }.filter { it.musicCandidate() }
        if (artist) {
            options = found
            names = found.take(12).map { it.artist.substringBefore(",").trim() } +
                results.flatMap { it.artists }.map { it.title }
        } else {
            val cached = store.edition(mode, day)
            val ids = found.mapTo(mutableSetOf()) { it.id }
            val pool = (found + home).toMutableList()
            val current = store.read(mode)
            val preferred = current.genres + current.artists + current.mood
            sources = uniqueTerms.zip(results).filter { it.first in preferred }
                .flatMap { (term,result) -> result.tracks.distinctBy { it.id }.map { it.id to term } }
                .groupBy({it.first},{it.second})
            val hits = sources.mapValues { it.value.size }
            val today = withContext(Dispatchers.Default) {
                if (cached.size == 30 && cached.none { it.id in current.skipped || it.id in current.blocked }) cached
                else current.rank(pool, state.likedIds, ids, day, preferenceHits=hits)
            }
            daily = today
            matches = ids.toSet()
            val seed = day.inv() + radioTurn
            var extra = withContext(Dispatchers.Default) {
                current.radio(pool, today + previousRadio, state.likedIds, ids, seed)
            }
            if (extra.size < 30) {
                val more = current.contextQueries().filterNot { it in terms }.take(3)
                    .map { async { vm.flowSearch(mode, it).tracks } }.awaitAll().flatten()
                ids.addAll(more.map { it.id })
                pool.addAll(more)
                val latest = store.read(mode)
                withContext(Dispatchers.Default) {
                    val list = if (today.size == 30) today else latest.rank(pool, state.likedIds, ids, day, preferenceHits=hits)
                    val fresh = latest.radio(pool, list + previousRadio, state.likedIds, ids, seed)
                    list to fresh.ifEmpty { latest.radio(pool, list, state.likedIds, ids, seed) }
                }.let { (list, rest) ->
                    daily = list
                    extra = rest
                }
            }
            store.rememberEdition(mode,day,daily)
            matches = ids.toSet()
            radio = extra
            if (extra.isEmpty()) listeningToRadio = false
        }
        pending = false
    }

    fun save(taste: FlowTaste) {
        profile = taste
        store.save(mode, taste)
    }
    fun back() {
        step = when (step) {
            Step.DAILY -> {
                if (listeningToRadio) {
                    listeningToRadio = false
                    return
                }
                return close()
            }
            Step.GENRE -> if (preferencesOnly) return close() else Step.DAILY
            Step.ARTIST -> Step.GENRE
            Step.VARIETY -> Step.MOOD
            Step.MOOD -> Step.INTRO
            else -> Step.DAILY
        }
    }
    BackHandler { back() }
    val artist = step == Step.ARTIST
    val choosing = artist || step == Step.GENRE
    val artistTracks = remember(options,home,artist) {
        if (!artist) emptyMap() else (options+home).filter { it.musicCandidate() }
            .distinctBy { it.artist.artistKey() }.associateBy { it.artist.artistKey() }
    }
    val available = remember(artistTracks, names, profile.artists, query,artist) {
        val needle = query.searchKey()
        if (!artist) emptyList() else (profile.artists.toList() + names + artistTracks.values.map { it.artist.substringBefore(",").trim() })
            .filter { it.isNotBlank() && it.searchKey().contains(needle) }.distinctBy { it.artistKey() }
    }
    val heading = when (step) {
        Step.DAILY -> when {
            listeningToRadio -> "Radio riêng của bạn"
            daily.isEmpty() -> "Flow đang dần hiểu bạn"
            else -> "${daily.size} bài hôm nay"
        }
        Step.GENRE -> "Âm thanh nào chạm đến bạn?"
        Step.ARTIST -> "Bạn nghe ai mãi không chán?"
        Step.INTRO -> "Giúp Flow hiểu bạn hơn"
        Step.MOOD -> "Bạn muốn nghe gì lúc này?"
        Step.VARIETY -> "Bạn thích điều quen thuộc hay mới mẻ?"
    }
    Box(Modifier.fillMaxSize().background(ink)) {
        if (ink != Color.Black) Box(Modifier.fillMaxWidth().height(200.dp)
            .background(Brush.verticalGradient(listOf(MaterialTheme.colorScheme.primary.copy(.16f), Color.Transparent))))
        Column(Modifier.fillMaxSize().padding(bottom = bottom).imePadding().padding(horizontal = 20.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { back() }) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Quay lại", tint = ivory) }
                Text(if (choosing) "Gu âm nhạc" else "Flow", Modifier.weight(1f), color = ivory,
                    fontSize = 19.sp, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
                if (choosing) Text(if (artist) "2 / 2" else "1 / 2", Modifier.width(48.dp),
                    color = flowAccent, textAlign = TextAlign.Center)
                else if (step == Step.DAILY && listeningToRadio) {
                    IconButton(enabled = !pending, onClick = {
                        previousRadio = radio
                        radioTurn++
                    }) { Icon(Icons.Rounded.Refresh, "Đổi lượt radio", tint = if (pending) muted else flowAccent) }
                } else Spacer(Modifier.width(48.dp))
            }
            key(step, listeningToRadio) {
                LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(14.dp),
                    contentPadding = PaddingValues(top=14.dp,bottom=48.dp)) {
                    item {
                        Text(if (choosing) "ĐỊNH HÌNH FLOW CỦA BẠN" else "DÀNH RIÊNG CHO BẠN",
                            color = flowAccent, fontSize = 12.sp, fontWeight = FontWeight.Bold)
                        Text(heading, Modifier.padding(vertical = 8.dp), color = ivory, fontSize = 30.sp,
                            lineHeight = 35.sp, fontWeight = FontWeight.Bold)
                        Text(when (step) {
                            Step.DAILY -> if (listeningToRadio) if (state.settings.autoplay) "Tự tìm bài tiếp theo khi hàng đợi sắp hết." else "Bật tự động phát để tiếp tục khi hết danh sách."
                                else "Chọn theo gu nhạc, giờ nghe và phản hồi của bạn."
                            Step.GENRE -> "Chọn thể loại thường nghe, rồi chọn nghệ sĩ. Bạn có thể đổi bất cứ lúc nào."
                            Step.ARTIST -> "Chọn ít nhất 3 nghệ sĩ bạn thích."
                            Step.INTRO -> "Bạn có thể giữ kín từng câu hoặc thoát và quay lại sau. Hồ sơ lưu trên máy. Thể loại, nghệ sĩ thường nghe, nghệ sĩ đã chọn và tâm trạng được dùng làm từ khóa tìm nhạc trên nền tảng đang chọn."
                            else -> "Chọn một đáp án hoặc giữ kín."
                        }, color = muted)
                    }
                    if (step == Step.DAILY) {
                        item {
                            LazyRow {
                                item { TextButton({ step = Step.GENRE }) {
                                    Icon(Icons.Rounded.LibraryMusic, null, Modifier.size(18.dp), tint = flowAccent)
                                    Text("  Gu âm nhạc", color = flowAccent)
                                } }
                                item { TextButton({ step = Step.INTRO }) {
                                    Icon(Icons.Rounded.AutoAwesome, null, Modifier.size(18.dp), tint = flowAccent)
                                    Text("  Cá nhân hóa", color = flowAccent)
                                } }

                            }
                            if (pending) LinearProgressIndicator(Modifier.fillMaxWidth(), color = flowAccent)
                            else if (tracks.isEmpty()) TextButton(onClick = { retry++ }) { Text("Chưa có bài hát · Thử lại", color = flowAccent) }
                        }
                        if (tracks.isNotEmpty()) item {
                            LazyRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                itemsIndexed(tracks) { i, t ->
                                    Column(Modifier.width(104.dp).clickable { vm.playQueue(tracks, i, flowDaily = daily.takeIf { listeningToRadio }) }) {
                                        AsyncImage(t.thumb, null, Modifier.size(104.dp).clip(RoundedCornerShape(16.dp)),
                                            contentScale = ContentScale.Crop)
                                        Text(t.title, Modifier.padding(top = 6.dp), color = ivory, fontSize = 14.sp,
                                            maxLines = 2, overflow = TextOverflow.Ellipsis)
                                        Text(t.artist, color = muted, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    }
                                }
                            }
                        }
                        if (radio.isNotEmpty() || listeningToRadio) item {
                            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp))
                                .background(Brush.horizontalGradient(listOf(
                                    flowAccent.copy(.10f).compositeOver(MaterialTheme.colorScheme.surface),
                                    MaterialTheme.colorScheme.surface))).clickable { listeningToRadio = !listeningToRadio }
                                .padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                                Box(Modifier.size(48.dp).background(flowAccent.copy(.12f), CircleShape), contentAlignment = Alignment.Center) {
                                    Icon(if (listeningToRadio) Icons.Rounded.LibraryMusic else Icons.Rounded.Sensors, null, tint = flowAccent)
                                }
                                Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                                    Text(if (listeningToRadio) "Danh sách hôm nay" else "Radio riêng của bạn",
                                        color = ivory, fontWeight = FontWeight.Bold)
                                    Text(if (listeningToRadio) "Quay lại" else "${radio.size} bài khác theo gu của bạn",
                                        color = muted, fontSize = 13.sp)
                                }
                                Icon(Icons.Rounded.ChevronRight, null, tint = flowAccent)
                            }
                        }
                        if (tracks.isNotEmpty()) item {
                            Text("Tất cả bài hát", color = ivory, fontWeight = FontWeight.Bold, fontSize = 20.sp)
                        }
                        itemsIndexed(tracks, key = { _, t -> t.id }) { i, t ->
                            Row(Modifier.fillMaxWidth().clickable { vm.playQueue(tracks, i, flowDaily = daily.takeIf { listeningToRadio }) },
                                verticalAlignment = Alignment.CenterVertically) {
                                AsyncImage(t.thumb, null, Modifier.size(50.dp).clip(RoundedCornerShape(9.dp)),
                                    contentScale = ContentScale.Crop)
                                Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                                    Text(t.title, color = if (state.currentTrack?.id == t.id) flowAccent else ivory,
                                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(t.artist, color = muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    val reason = sources[t.id]?.let { "Theo gu · " + it.take(2).joinToString(" · ") }
                                        ?: profile.reason(t, state.likedIds, matches)
                                    if (reason.isNotEmpty()) Text(reason, color = flowAccent, fontSize = 12.sp)
                                }
                                var feedback by remember { mutableStateOf(false) }
                                Box {
                                    IconButton({ feedback = true }) { Icon(Icons.Rounded.MoreVert, "Phản hồi", tint = muted) }
                                    DropdownMenu(expanded = feedback, onDismissRequest = { feedback = false }) {
                                        listOf("Gợi ý thêm nhạc tương tự", "Bớt gợi ý bài này").forEachIndexed { index, label ->
                                            DropdownMenuItem(text = { Text(label) }, leadingIcon = {
                                                Icon(if (index == 0) Icons.Rounded.ThumbUp else Icons.Rounded.ThumbDown, null, tint = flowAccent)
                                            }, onClick = {
                                                feedback = false
                                                save(store.read(mode).feedback(t, index == 0))
                                                if (index == 1) {
                                                    daily = daily.filterNot { it.id == t.id }
                                                    radio = radio.filterNot { it.id == t.id }
                                                }
                                                retry++
                                            })
                                        }
                                    }
                                }
                            }
                        }
                    } else if (choosing) {
                        if (artist) item {
                            OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(),
                                singleLine = true, shape = RoundedCornerShape(18.dp),
                                leadingIcon = { Icon(Icons.Rounded.Search, null, tint = flowAccent) },
                                placeholder = { Text("Tìm nghệ sĩ", color = muted) },
                                textStyle = LocalTextStyle.current.copy(color = ivory))
                            if (pending) LinearProgressIndicator(Modifier.fillMaxWidth(), color = flowAccent)
                            else if (available.isEmpty()) TextButton(onClick = { retry++ }) { Text("Chưa tìm thấy · Thử lại", color = flowAccent) }
                        }
                        val choices = if (artist) available else genres
                        items(choices.chunked(3)) { row ->
                            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                row.forEach { name ->
                                    val picked = if (artist) stars else selected
                                    Choice(name, choices.indexOf(name), artist, name in picked,
                                        if (artist) artistTracks[name.artistKey()] else null,
                                        Modifier.weight(1f)) {
                                        val updated = ArrayList(picked.toSet().flip(name))
                                        if (artist) stars = updated else selected = updated
                                    }
                                }
                                repeat(3 - row.size) { Spacer(Modifier.weight(1f)) }
                            }
                        }
                    } else if (step == Step.INTRO) {
                        item {
                            Text("Gu hiện tại",color=ivory,fontWeight=FontWeight.Bold)
                            Text((profile.genres + profile.artists + listOf(profile.mood,profile.variety))
                                .filter { it.isNotBlank() }.joinToString(" · ").ifEmpty { "Đang học từ lịch sử nghe" },color=muted)
                        }
                        item {
                            Row(verticalAlignment=Alignment.CenterVertically) {
                                Text("Tạm nghỉ bài hay bỏ qua",Modifier.weight(1f),color=ivory)
                                Switch(profile.restEnabled,{ enabled ->
                                    save(store.read(mode).copy(restEnabled=enabled,restUntil=emptyMap(),skipsInARow=emptyMap()))
                                })
                            }
                            Text("Sau 3 lần bỏ qua sớm, Flow ngừng gợi ý bài đó trong 30 ngày. Bạn vẫn có thể tự phát. Tắt để xóa thời gian nghỉ.",color=muted,fontSize=13.sp)
                        }
                    } else {
                        val mood = step == Step.MOOD
                        items((if (mood) listOf("Thư giãn", "Tập trung", "Sôi động", "Nhẹ nhàng")
                            else listOf("Quen thuộc", "Cân bằng", "Khám phá")) + "Giữ kín") { choice ->
                            Action(choice) {
                                val value = choice.takeUnless { it == "Giữ kín" }.orEmpty()
                                val latest = store.read(mode)
                                save(if (mood) latest.copy(mood = value) else latest.copy(variety = value))
                                step = if (mood) Step.VARIETY else Step.DAILY
                            }
                        }
                    }
                }
            }
            if (choosing) {
                val valid = if (artist) stars.size >= 3 else selected.isNotEmpty()
                Action(if (artist) "Lưu sở thích" else "Tiếp tục", valid) {
                    if (artist) {
                        save(store.read(mode).copy(genres = selected.toSet(), artists = stars.toSet()))
                        query = ""
                        if (preferencesOnly) close() else step = Step.INTRO
                    } else step = Step.ARTIST
                }
                Text(if (artist) "Đã chọn ${stars.size} · Tối thiểu 3 nghệ sĩ" else "Đã chọn ${selected.size} · Tối thiểu 1 thể loại",
                    Modifier.fillMaxWidth().padding(6.dp), color = muted, textAlign = TextAlign.Center, fontSize = 13.sp)
            } else if (step == Step.INTRO) {
                Action("Bắt đầu") { step = Step.MOOD }
                TextButton({ step = Step.DAILY }, Modifier.fillMaxWidth()) { Text("Thoát", color = muted) }
            } else if (step == Step.DAILY && tracks.isNotEmpty()) {
                Action("Phát ${tracks.size} bài", play = true) { vm.playQueue(tracks, flowDaily = daily.takeIf { listeningToRadio }) }
            }
        }
    }
}

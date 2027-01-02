package com.ytmrs.lossless.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.border
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.foundation.selection.toggleable
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import com.ytmrs.lossless.BuildConfig
import com.ytmrs.lossless.R
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.AppUiState
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.update.AppUpdateState
import com.ytmrs.lossless.update.AppUpdater

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NctAccount(vm: PlayerViewModel) {
    val scope = rememberCoroutineScope()
    var show by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var connected by remember { mutableStateOf(vm.nctConnected) }
    val gold = Color(0xFFF2CE86)
    AccountTile(
        name = "NCT Flow",
        subtitle = if (connected) "Đã đăng nhập · NhacCuaTui" else "Đăng nhập để nghe nhạc lossless",
        signedIn = connected, accent = Color(0xFF966326),
        onSignIn = { show = true },
        onSignOut = {
            if (!busy) {
                busy = true
                scope.launch {
                    try { vm.disconnectNct(); connected = vm.nctConnected } finally { busy = false }
                }
            }
        }
    )
    if (show) {
        var account by remember { mutableStateOf("") }
        var password by remember { mutableStateOf("") }
        var errorText by remember { mutableStateOf<String?>(null) }
        var phone by remember { mutableStateOf(true) }
        var consent by remember { mutableStateOf(false) }
        val uri = LocalUriHandler.current
        val cream = Color(0xFFF9E8B9)
        val muted = Color(0xFFCABFAE)
        val field = Color(0xFF1D1A17)
        val login = if (phone) nctPhoneLogin(account) else account.trim().takeIf { it.isNotBlank() }
        val valid = !busy && consent && login != null && password.isNotEmpty()
        ModalBottomSheet(
            onDismissRequest = { if (!busy) show = false },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            containerColor = Color(0xFF28221E), contentColor = Color.White,
            dragHandle = null
        ) {
            Column(Modifier.fillMaxWidth().background(Brush.verticalGradient(listOf(Color(0xFF28221E), Color(0xFF131211))))
                .imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 22.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Box(Modifier.align(Alignment.CenterHorizontally).size(42.dp, 4.dp).background(Color(0xFF7A664C), CircleShape))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    IconButton(enabled = !busy, onClick = { show = false }) {
                        Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Quay lại")
                    }
                    Text("Đăng nhập bằng mật khẩu", fontSize = 21.sp, fontWeight = FontWeight.Bold)
                }
                Text("Spotube dùng tiện ích NCT Flow để đăng nhập bằng số điện thoại, email hoặc tên đăng nhập NhacCuaTui.",
                    color = muted, fontSize = 14.sp)
                Row(Modifier.fillMaxWidth().background(Color(0xFF342E28), RoundedCornerShape(14.dp))
                    .border(1.dp, Color(0xFF695841), RoundedCornerShape(14.dp)).padding(3.dp)) {
                    listOf(true to "SĐT", false to "Email / tên đăng nhập").forEach { (mode, label) ->
                        val active = phone == mode
                        Box(Modifier.weight(1f).heightIn(min = 42.dp).clip(RoundedCornerShape(11.dp))
                            .background(if (active) cream else Color.Transparent)
                            .clickable(enabled = !busy) { phone = mode; errorText = null }.padding(4.dp),
                            contentAlignment = Alignment.Center) {
                            Text(label, fontSize = 13.sp, color = if (active) field else muted, fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
                val colors = OutlinedTextFieldDefaults.colors(focusedBorderColor = gold, cursorColor = gold,
                    focusedContainerColor = field, unfocusedContainerColor = field, focusedTextColor = Color.White,
                    unfocusedTextColor = Color.White, unfocusedBorderColor = Color(0xFF504331))
                OutlinedTextField(account, { account = it; errorText = null }, Modifier.fillMaxWidth(), enabled = !busy,
                    singleLine = true, colors = colors, shape = RoundedCornerShape(18.dp),
                    keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = if (phone)
                        androidx.compose.ui.text.input.KeyboardType.Phone else androidx.compose.ui.text.input.KeyboardType.Email),
                    leadingIcon = {
                        Row(Modifier.padding(start = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Rounded.Person, null, tint = muted)
                            if (phone) Text("  +84", fontWeight = FontWeight.Bold, color = Color.White)
                            Box(Modifier.padding(start = 12.dp).size(1.dp, 20.dp).background(Color(0xFF695841)))
                        }
                    },
                    placeholder = { Text(if (phone) "Số điện thoại" else "Email hoặc tên đăng nhập", color = muted) })
                OutlinedTextField(password, { password = it; errorText = null }, Modifier.fillMaxWidth(), enabled = !busy,
                    singleLine = true, colors = colors, shape = RoundedCornerShape(18.dp),
                    leadingIcon = {
                        Row(Modifier.padding(start = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Rounded.Lock, null, tint = muted)
                            Box(Modifier.padding(start = 12.dp).size(1.dp, 20.dp).background(Color(0xFF695841)))
                        }
                    },
                    visualTransformation = androidx.compose.ui.text.input.PasswordVisualTransformation(),
                    keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = androidx.compose.ui.text.input.KeyboardType.Password),
                    placeholder = { Text("Mật khẩu NCT", color = muted) })
                val err = errorText
                if (err != null) Text(err, color = Color(0xFFFFAB91))
                else if (phone && account.isNotBlank() && login == null) Text("Nhập 9 chữ số sau +84.", color = muted)
                Button(modifier = Modifier.fillMaxWidth().height(54.dp).clip(CircleShape)
                    .background(Brush.linearGradient(listOf(cream, Color(0xFFBF9343))), alpha = if (valid) 1f else .55f),
                    colors = ButtonDefaults.buttonColors(containerColor = Color.Transparent, contentColor = field,
                        disabledContainerColor = Color.Transparent, disabledContentColor = Color.White),
                    enabled = valid, onClick = {
                        val id = login ?: return@Button
                        busy = true
                        scope.launch {
                            try {
                                val err = vm.connectNctError(id, password)
                                connected = err == null
                                errorText = err
                                show = err != null
                            } finally { password = ""; busy = false }
                        }
                    }) { Text(if (busy) "Đang kết nối…" else "Đăng nhập", fontWeight = FontWeight.Bold, fontSize = 17.sp) }
                TextButton(modifier = Modifier.align(Alignment.End), onClick = { uri.openUri("https://mid.nhaccuatui.com/quen-mat-khau") }) {
                    Text("Quên mật khẩu", color = muted)
                }
                val linkStyles = TextLinkStyles(SpanStyle(color = gold, textDecoration = TextDecoration.Underline))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(36.dp).toggleable(consent, enabled = !busy, role = Role.Checkbox,
                        onValueChange = { consent = it }), contentAlignment = Alignment.CenterStart) {
                        Box(Modifier.size(18.dp).border(1.5.dp, if (consent) gold else muted, CircleShape)
                            .background(if (consent) gold else Color.Transparent, CircleShape),
                            contentAlignment = Alignment.Center) {
                            if (consent) Icon(Icons.Rounded.Check, null, Modifier.size(15.dp), tint = field)
                        }
                    }
                    Text(buildAnnotatedString {
                        append("Tôi đã đọc, hiểu rõ và tự nguyện đồng ý với các điều khoản về việc thu thập, xử lý dữ liệu cá nhân, quyền và nghĩa vụ được quy định trong ")
                        withLink(LinkAnnotation.Url("https://www.nhaccuatui.com/privacy-policy", linkStyles)) {
                            append("Chính sách quyền riêng tư")
                        }
                        append(" và ")
                        withLink(LinkAnnotation.Url("https://www.nhaccuatui.com/terms-of-use", linkStyles)) {
                            append("Điều khoản sử dụng")
                        }
                        append(", cũng như các chính sách khác do NCT ban hành")
                    }, color = muted, fontSize = 12.sp, lineHeight = 16.sp)
                }
                Spacer(Modifier.height(18.dp))
            }
        }
    }
}

private data class SettingsCategory(
    val id: String,
    val group: String,
    val title: String,
    val subtitle: String,
    val keywords: String,
    val icon: ImageVector
)

private val CATEGORIES = listOf(
    SettingsCategory("playback", "Nghe nhạc", "Phát nhạc & Chất lượng", "Auto Lossless FLAC, tốc độ phát, tự động phát, hẹn giờ", "lossless quality speed autoplay sleep ab loop", Icons.Rounded.PlayCircle),
    SettingsCategory("sound", "Nghe nhạc", "Âm thanh & Equalizer", "Sân khấu, EQ 10 dải, EQ hệ thống và Bass Boost", "sound eq equalizer bass normalize volume stereo vòm tai nghe độ lớn âm sắc không gian chuẩn hóa âm lượng", Icons.Rounded.GraphicEq),
    SettingsCategory("taste", "Nghe nhạc", "Gu âm nhạc", "Thể loại và nghệ sĩ dùng để gợi ý trong Flow", "flow radio ai sở thích cá nhân hóa", Icons.Rounded.LibraryMusic),
    SettingsCategory("lyrics", "Nghe nhạc", "Lời bài hát (Karaoke)", "Cỡ chữ, word-sync, glow, mờ chiều sâu, độ trễ, dịch tự động", "lyrics karaoke glow blur wave translation offset font", Icons.Rounded.Lyrics),
    SettingsCategory("themes", "Giao diện", "Chủ đề & Đổi màu động", "Đổi màu theo ảnh bìa, nền Mesh Kawarp, 6 preset", "theme color dynamic kawarp amoled mesh", Icons.Rounded.Palette),
    SettingsCategory("appearance", "Giao diện", "Hiển thị & Biểu tượng", "Badge chất lượng, giữ sáng màn hình, icon Warp", "appearance keep screen icon warp badge", Icons.Rounded.Tune),
    SettingsCategory("accounts", "Tài khoản & Nguồn", "Tài khoản & Nguồn nhạc", "Google YT Music, Spotify, NCT Flow, Qobuz, Monochrome, NetEase", "account login google spotify nct nhaccuatui qobuz monochrome netease jiosaavn", Icons.Rounded.AccountCircle),
    SettingsCategory("app", "Ứng dụng", "Tải xuống, Cập nhật & Thông tin", "Nhạc offline, kiểm tra cập nhật, xóa cache, phiên bản ${BuildConfig.VERSION_NAME}", "downloads update version storage cache history clear about", Icons.Rounded.Storage)
)

@Composable
fun SettingsScreen(state: AppUiState, vm: PlayerViewModel, bottomPadding: androidx.compose.ui.unit.Dp = 148.dp) {
    val accent = flowAccent
    val section = state.settingsSection

    if (section == "taste") {
        FlowScreen(state, vm, bottomPadding, preferencesOnly = true) { vm.openSettingsSection(null) }
        return
    }
    if (section == "sound") {
        FlowSound(state.settings, state.currentTrack, vm) { vm.openSettingsSection(null) }
    } else if (section != null) {
        SettingsDetailView(section, state, vm, accent)
        return
    }

    val q = state.settingsQuery.trim().lowercase()
    val filtered = remember(q) {
        if (q.isEmpty()) CATEGORIES
        else CATEGORIES.filter {
            it.title.lowercase().contains(q) ||
                it.subtitle.lowercase().contains(q) ||
                it.keywords.lowercase().contains(q)
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp, 8.dp, 16.dp, 148.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        item {
            Text("Cài đặt", color = Color.White, fontSize = 26.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.height(6.dp))
            SingleLineSearchPill(
                value = state.settingsQuery,
                onValueChange = { vm.onSettingsQueryChanged(it) },
                placeholder = "Tìm cài đặt (EQ, lời bài hát, theme, tải xuống...)",
                accent = accent,
                onSubmit = {}
            )
            Spacer(Modifier.height(4.dp))
        }

        val grouped = filtered.groupBy { it.group }
        grouped.forEach { (groupName, items) ->
            item {
                Text(
                    text = groupName.uppercase(),
                    color = accent,
                    fontSize = 11.5.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = 0.8.sp,
                    modifier = Modifier.padding(top = 6.dp, bottom = 2.dp, start = 4.dp)
                )
            }
            items(items) { cat ->
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = Color.White.copy(alpha = 0.06f),
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp)).clickable { vm.openSettingsSection(cat.id) }
                ) {
                    Row(
                        modifier = Modifier.padding(14.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Box(
                            modifier = Modifier
                                .size(38.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(accent.copy(alpha = 0.16f)),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(cat.icon, contentDescription = null, tint = accent, modifier = Modifier.size(21.dp))
                        }
                        Spacer(Modifier.width(12.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(cat.title, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                            Text(cat.subtitle, color = AppColors.TextSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        Icon(Icons.Rounded.ChevronRight, contentDescription = null, tint = AppColors.TextSecondary)
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsDetailView(
    section: String,
    state: AppUiState,
    vm: PlayerViewModel,
    accent: Color
) {
    val s = state.settings
    val title = CATEGORIES.firstOrNull { it.id == section }?.title ?: "Cài đặt"
    val bgSolid = MaterialTheme.colorScheme.background

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(bgSolid)
            .clickable(indication = null, interactionSource = remember { MutableInteractionSource() }) {}
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            IconButton(onClick = { vm.openSettingsSection(null) }) {
                Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Quay lại", tint = Color.White)
            }
            Text(title, color = Color.White, fontSize = 19.sp, fontWeight = FontWeight.Bold)
        }

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(16.dp, 6.dp, 16.dp, 148.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            when (section) {
                "playback" -> {
                    item {
                        SettingsLabel("Chất lượng âm thanh")
                        ChoiceTile(
                            title = "Auto Lossless FLAC",
                            subtitle = "Tự động lấy FLAC 24-bit/16-bit -> HQ 320k -> YouTube Music",
                            selected = s.qualityMode == AudioQualityMode.AUTO_LOSSLESS,
                            accent = accent
                        ) { vm.setPlaybackSourceMode(AudioQualityMode.AUTO_LOSSLESS, null) }
                        Spacer(Modifier.height(8.dp))
                        ChoiceTile(
                            title = "Chỉ dùng YouTube Music",
                            subtitle = "Phát trực tiếp từ YouTube Music và bỏ qua toàn bộ nguồn lossless",
                            selected = s.qualityMode == AudioQualityMode.YTM_ONLY,
                            accent = accent
                        ) { vm.setPlaybackSourceMode(AudioQualityMode.YTM_ONLY, null) }
                    }
                    item {
                        ToggleTile("Tự động phát bài tiếp theo", "Thêm bài tương tự khi hết hàng chờ", s.autoplay, accent) { v ->
                            vm.updateSettings { it.copy(autoplay = v) }
                        }
                    }
                    item {
                        SettingsLabel("Chuyển bài (AutoMix / Crossfade)")
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    TransitionMode.entries.forEach { mode ->
                                        val selected = s.transitionMode == mode
                                        Surface(
                                            shape = RoundedCornerShape(50),
                                            color = if (selected) accent else Color.White.copy(alpha = 0.09f),
                                            modifier = Modifier
                                                .weight(1f)
                                                .clip(RoundedCornerShape(50)).clickable { vm.setTransitionMode(mode) }
                                        ) {
                                            Box(
                                                modifier = Modifier.padding(vertical = 8.dp),
                                                contentAlignment = Alignment.Center
                                            ) {
                                                Text(
                                                    text = mode.label,
                                                    color = if (selected) Color.Black else Color.White,
                                                    fontSize = 12.5.sp,
                                                    fontWeight = FontWeight.SemiBold,
                                                    maxLines = 1
                                                )
                                            }
                                        }
                                    }
                                }
                                Text(
                                    text = when (s.transitionMode) {
                                        TransitionMode.OFF -> "Phát nối tiếp tiêu chuẩn, ưu tiên gapless."
                                        TransitionMode.CROSSFADE -> "Mờ dần giữa bài trước và bài sau theo thời lượng bên dưới."
                                        TransitionMode.AUTOMIX -> "Chọn kiểu chuyển dựa trên tín hiệu ở cuối bài trước và đầu bài sau."
                                    },
                                    color = AppColors.TextSecondary,
                                    fontSize = 12.sp
                                )
                                if (s.transitionMode == TransitionMode.CROSSFADE) {
                                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                        Text("Thời lượng Crossfade", color = Color.White, fontWeight = FontWeight.Medium, fontSize = 13.sp)
                                        Text("${s.crossfadeDurationSec}s", color = accent, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                                    }
                                    Slider(
                                        value = s.crossfadeDurationSec.toFloat(),
                                        onValueChange = { v -> vm.updateSettings { it.copy(crossfadeDurationSec = v.toInt().coerceIn(1, 12)) } },
                                        valueRange = 1f..12f,
                                        steps = 10,
                                        colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent)
                                    )
                                }
                            }
                        }
                    }
                    if (s.transitionMode != TransitionMode.OFF) {
                        item {
                            ToggleTile("Shared PCM Mixer", "Trộn hai deck trên cùng một AudioTrack và một đồng hồ frame chung", s.sharedPcmMixer, accent) { v ->
                                vm.updateSettings { it.copy(sharedPcmMixer = v) }
                            }
                        }
                        item {
                            ToggleTile("Giữ dư địa âm lượng", "Giảm 2,5 dB khi bật chuyển bài và tạm tắt tăng âm hệ thống", s.protectMixHeadroom, accent) { v ->
                                vm.updateSettings { it.copy(protectMixHeadroom = v) }
                            }
                        }
                    }
                    if (s.transitionMode == TransitionMode.AUTOMIX) {
                        item {
                            var showAdvancedMix by remember { mutableStateOf(s.onnxRhythmAnalysis || s.experimentalLocalPcmMixer || s.experimentalDualClockBeatMix) }
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = Color.White.copy(alpha = 0.05f),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Column {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clickable { showAdvancedMix = !showAdvancedMix }
                                            .padding(horizontal = 14.dp, vertical = 12.dp),
                                        verticalAlignment = Alignment.CenterVertically
                                    ) {
                                        Column(Modifier.weight(1f)) {
                                            Text("Nâng cao (Thử nghiệm)", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                                            Text("Tùy chọn kỹ thuật AutoMix & ONNX cục bộ", color = AppColors.TextSecondary, fontSize = 11.5.sp)
                                        }
                                        Icon(
                                            if (showAdvancedMix) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,
                                            contentDescription = null,
                                            tint = AppColors.TextSecondary
                                        )
                                    }
                                    if (showAdvancedMix) {
                                        Column(
                                            modifier = Modifier.padding(start = 10.dp, end = 10.dp, bottom = 10.dp),
                                            verticalArrangement = Arrangement.spacedBy(8.dp)
                                        ) {
                                            ToggleTile("Phân tích nhịp Beat This!", "Dùng mô hình ONNX cục bộ nếu bản cài có gói mô hình. Áp dụng cho các lần chuyển tiếp theo.", s.onnxRhythmAnalysis, accent) { v ->
                                                vm.updateSettings { it.copy(onnxRhythmAnalysis = v) }
                                            }
                                            if (!s.sharedPcmMixer) {
                                                ToggleTile("Mixer PCM thử nghiệm", "Phối fade trên cùng clock cho hai tệp local cùng định dạng.", s.experimentalLocalPcmMixer, accent) { v ->
                                                    vm.updateSettings { it.copy(experimentalLocalPcmMixer = v) }
                                                }
                                                ToggleTile("Đồng bộ nhịp thử nghiệm", "Hai trình phát có thể lệch nhịp. Áp dụng cho lần chuyển tiếp theo", s.experimentalDualClockBeatMix, accent) { v ->
                                                    vm.updateSettings { it.copy(experimentalDualClockBeatMix = v) }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    item {
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Column(modifier = Modifier.padding(14.dp)) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("Tốc độ phát", color = Color.White, fontWeight = FontWeight.SemiBold)
                                    Text("${"%.2f".format(s.playbackSpeed)}x", color = accent, fontWeight = FontWeight.Bold)
                                }
                                Slider(
                                    value = s.playbackSpeed,
                                    onValueChange = { v -> vm.updateSettings { it.copy(playbackSpeed = (v * 20).toInt() / 20f) } },
                                    valueRange = 0.75f..2.0f,
                                    colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent)
                                )
                            }
                        }
                    }
                    item {
                        SettingsLabel("Hẹn giờ tắt nhạc")
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(listOf(0 to "Tắt", 15 to "15 phút", 30 to "30 phút", 45 to "45 phút", 60 to "60 phút")) { (mins, label) ->
                                val active = mins > 0 && state.sleepTimerRemainingMs > 0L
                                FilterChip(
                                    selected = if (mins == 0) state.sleepTimerRemainingMs == 0L && !state.sleepAfterCurrentTrack else active,
                                    onClick = { vm.setSleepTimerMinutes(mins) },
                                    label = { Text(label) }
                                )
                            }
                            item {
                                FilterChip(
                                    selected = state.sleepAfterCurrentTrack,
                                    onClick = { vm.setSleepAfterCurrentTrack(!state.sleepAfterCurrentTrack) },
                                    label = { Text("Hết bài này") }
                                )
                            }
                        }
                    }
                }

                "lyrics" -> {
                    item {
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Column(modifier = Modifier.padding(14.dp)) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("Cỡ chữ lời bài hát", color = Color.White, fontWeight = FontWeight.SemiBold)
                                    Text("${"%.1f".format(s.lyricsTextScale)}x", color = accent, fontWeight = FontWeight.Bold)
                                }
                                Slider(
                                    value = s.lyricsTextScale,
                                    onValueChange = { v -> vm.updateSettings { it.copy(lyricsTextScale = v) } },
                                    valueRange = 0.7f..1.6f,
                                    colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent)
                                )
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("Độ trễ đồng bộ (Offset)", color = Color.White, fontWeight = FontWeight.SemiBold)
                                    Text("${"%.1f".format(s.lyricsOffsetMs / 1000f)}s", color = accent, fontWeight = FontWeight.Bold)
                                }
                                Slider(
                                    value = s.lyricsOffsetMs.toFloat(),
                                    onValueChange = { v -> vm.updateSettings { it.copy(lyricsOffsetMs = (v / 100f).toInt() * 100) } },
                                    valueRange = -2000f..2000f,
                                    colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent)
                                )
                            }
                        }
                    }
                    item {
                        ToggleTile("Hiệu ứng phát sáng (Glow Karaoke)", "Toả sáng mượt trên dòng đang hát giống PC", s.lyricsGlow, accent) { v ->
                            vm.updateSettings { it.copy(lyricsGlow = v) }
                        }
                    }
                    item {
                        ToggleTile("Làm mờ chiều sâu dòng xa", "Lọc mờ quang học (Blur) theo khoảng cách dòng giống PC", s.lyricsBlurDistant, accent) { v ->
                            vm.updateSettings { it.copy(lyricsBlurDistant = v) }
                        }
                    }
                    item {
                        ToggleTile("Hiệu ứng sóng từ (Word Wave)", "Từng từ nhô nhẹ & quét sáng Karaoke theo nhịp", s.lyricsWordWave, accent) { v ->
                            vm.updateSettings { it.copy(lyricsWordWave = v) }
                        }
                    }
                    item {
                        ToggleTile("Làm mờ các dòng ở xa", "Tạo chiều sâu tập trung vào câu hát hiện tại", s.lyricsDimDistant, accent) { v ->
                            vm.updateSettings { it.copy(lyricsDimDistant = v) }
                        }
                    }
                    item {
                        ToggleTile("Chữ in đậm", "Tăng độ tương phản cho lời bài hát", s.lyricsBold, accent) { v ->
                            vm.updateSettings { it.copy(lyricsBold = v) }
                        }
                    }
                    item {
                        ToggleTile("Căn giữa lời bài hát", "Căn giữa màn hình thay vì căn trái", s.lyricsCentered, accent) { v ->
                            vm.updateSettings { it.copy(lyricsCentered = v) }
                        }
                    }
                    item {
                        SettingsLabel("Tự động dịch lời")
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            listOf("off" to "Tắt", "vi" to "Tiếng Việt", "en" to "English").forEach { (code, lbl) ->
                                FilterChip(
                                    selected = s.lyricsTranslateLang == code,
                                    onClick = { vm.updateSettings { it.copy(lyricsTranslateLang = code) } },
                                    label = { Text(lbl) }
                                )
                            }
                        }
                    }
                    item {
                        ToggleTile("Nhận dạng từ âm thanh", "Khi thiếu lời, gửi file nhạc tối đa 15,5 MB hoặc podcast tối đa 6 MiB đến Spotube Worker và nhà cung cấp AI. Chỉ bật với nội dung bạn có quyền chia sẻ.", s.audioTranscription, accent) { enabled ->
                            vm.updateSettings { it.copy(audioTranscription = enabled) }
                        }
                        SettingsLabel("Nguồn lời bài hát (ưu tiên từ trên xuống)")
                        val order = (s.lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct()
                        val enabledCount = order.count { it !in s.disabledLyricsSources }
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text(
                                    text = "Nguồn đầu tiên đang bật có lời cho bài hát sẽ được hiển thị; có thể đổi riêng từng bài trong màn Lời bài hát.",
                                    color = AppColors.TextSecondary,
                                    fontSize = 12.sp
                                )
                                order.forEachIndexed { idx, src ->
                                    val enabled = src !in s.disabledLyricsSources
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        verticalAlignment = Alignment.CenterVertically
                                    ) {
                                        Switch(
                                            checked = enabled,
                                            onCheckedChange = { wantOn ->
                                                if (!wantOn && enabledCount <= 1) return@Switch
                                                vm.updateSettings { cur ->
                                                    val nextDisabled = if (wantOn) cur.disabledLyricsSources - src else cur.disabledLyricsSources + src
                                                    cur.copy(disabledLyricsSources = nextDisabled)
                                                }
                                            },
                                            colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = accent)
                                        )
                                        Spacer(Modifier.width(10.dp))
                                        Column(Modifier.weight(1f)) {
                                            Text(
                                                text = src.label,
                                                color = if (enabled) Color.White else AppColors.TextSecondary,
                                                fontSize = 14.sp,
                                                fontWeight = FontWeight.SemiBold
                                            )
                                            Text(
                                                text = src.syncDesc,
                                                color = AppColors.TextSecondary,
                                                fontSize = 11.5.sp
                                            )
                                        }
                                        IconButton(
                                            enabled = idx > 0,
                                            onClick = {
                                                vm.updateSettings { cur ->
                                                    val list = (cur.lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct().toMutableList()
                                                    if (idx > 0 && idx < list.size) {
                                                        val tmp = list[idx - 1]
                                                        list[idx - 1] = list[idx]
                                                        list[idx] = tmp
                                                    }
                                                    cur.copy(lyricsSourceOrder = list)
                                                }
                                            },
                                            modifier = Modifier.size(32.dp)
                                        ) {
                                            Icon(
                                                Icons.Rounded.KeyboardArrowUp,
                                                contentDescription = "Đưa lên",
                                                tint = if (idx > 0) Color.White.copy(alpha = 0.85f) else Color.White.copy(alpha = 0.25f)
                                            )
                                        }
                                        IconButton(
                                            enabled = idx < order.lastIndex,
                                            onClick = {
                                                vm.updateSettings { cur ->
                                                    val list = (cur.lyricsSourceOrder.distinct() + LyricSourceId.entries).distinct().toMutableList()
                                                    if (idx >= 0 && idx + 1 < list.size) {
                                                        val tmp = list[idx + 1]
                                                        list[idx + 1] = list[idx]
                                                        list[idx] = tmp
                                                    }
                                                    cur.copy(lyricsSourceOrder = list)
                                                }
                                            },
                                            modifier = Modifier.size(32.dp)
                                        ) {
                                            Icon(
                                                Icons.Rounded.KeyboardArrowDown,
                                                contentDescription = "Đưa xuống",
                                                tint = if (idx < order.lastIndex) Color.White.copy(alpha = 0.85f) else Color.White.copy(alpha = 0.25f)
                                            )
                                        }
                                    }
                                    if (idx < order.lastIndex) {
                                        HorizontalDivider(color = Color.White.copy(alpha = 0.06f))
                                    }
                                }
                            }
                        }
                    }
                }

                "themes" -> {
                    item {
                        ToggleTile("Đổi màu động theo ảnh bìa", "Tự rút trích bảng màu từ bìa album đang phát", s.dynamicColor, accent) { v ->
                            vm.updateSettings { it.copy(dynamicColor = v) }
                        }
                    }
                    item {
                        ToggleTile("Nền Mesh động Kawarp", "Hiệu ứng chuyển sắc luân chuyển mượt ở màn hình phát nhạc", s.kawarpMesh, accent) { v ->
                            vm.updateSettings { it.copy(kawarpMesh = v) }
                        }
                    }
                    item {
                        SettingsLabel("Theme Preset")
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            ThemePreset.entries.forEach { preset ->
                                ChoiceTile(
                                    title = preset.label,
                                    subtitle = if (preset == ThemePreset.AMOLED) "Đen tuyệt đối tiết kiệm pin OLED" else "Bảng màu ${preset.label}",
                                    selected = s.themePreset == preset,
                                    accent = accent
                                ) { vm.updateSettings { it.copy(themePreset = preset) } }
                            }
                        }
                    }
                }

                "appearance" -> {
                    item {
                        ToggleTile("Hiện badge chất lượng trên Mini-Player", "Hiển thị FLAC 24b / HQ 320k / OPUS", s.showQualityBadge, accent) { v ->
                            vm.updateSettings { it.copy(showQualityBadge = v) }
                        }
                    }
                    item {
                        ToggleTile("Giữ màn hình sáng khi xem Lời", "Không tắt màn hình lúc mở tab Lời bài hát", s.keepScreenOnLyrics, accent) { v ->
                            vm.updateSettings { it.copy(keepScreenOnLyrics = v) }
                        }
                    }
                    item {
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Row(
                                modifier = Modifier.padding(14.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(48.dp)
                                        .clip(RoundedCornerShape(12.dp))
                                ) {
                                    Image(
                                        painter = painterResource(R.drawable.ic_launcher_background),
                                        contentDescription = null,
                                        modifier = Modifier.fillMaxSize()
                                    )
                                    Image(
                                        painter = painterResource(R.drawable.ic_launcher_foreground),
                                        contentDescription = "Warp Icon",
                                        modifier = Modifier.fillMaxSize()
                                    )
                                }
                                Spacer(Modifier.width(12.dp))
                                Column {
                                    Text("Biểu tượng ứng dụng: Warp (Kawarp)", color = Color.White, fontWeight = FontWeight.SemiBold)
                                    Text("Đã kích hoạt trên launcher Android", color = AppColors.TextSecondary, fontSize = 12.sp)
                                }
                            }
                        }
                    }
                }

                "accounts" -> {
                    item {
                        SettingsLabel("Tài khoản đồng bộ (Không bắt buộc)")
                        AccountTile(
                            name = "YouTube Music",
                            subtitle = if (state.ytmSignedIn) "Đã đăng nhập — đồng bộ Trang chủ & Thư viện" else "Đang dùng chế độ Khách (vẫn nghe nhạc bình thường)",
                            signedIn = state.ytmSignedIn,
                            accent = AppColors.YtmAccent,
                            onSignIn = { vm.openLogin(PlatformMode.YOUTUBE) },
                            onSignOut = { vm.signOutGoogle() }
                        )
                        Spacer(Modifier.height(10.dp))
                        AccountTile(
                            name = "Spotify",
                            subtitle = if (state.spotifySignedIn) "Đã đăng nhập — đồng bộ Playlist & Bài hát đã thích" else "Đang dùng chế độ Khách (vẫn nghe nhạc bình thường)",
                            signedIn = state.spotifySignedIn,
                            accent = AppColors.SpotifyGreen,
                            onSignIn = { vm.openLogin(PlatformMode.SPOTIFY) },
                            onSignOut = { vm.signOutSpotify() }
                        )
                        Spacer(Modifier.height(10.dp))
                        NctAccount(vm)
                    }
                    item {
                        SettingsLabel("Nguồn phát Lossless / HQ")
                        Spacer(Modifier.height(8.dp))
                        ToggleTile("Qobuz Hi-Res (24-bit / 96kHz FLAC)", "Nguồn Hi-Res khi NCT không có FLAC", s.sourceQobuzHiRes, accent) { v ->
                            vm.updateSettings { it.copy(sourceQobuzHiRes = v) }
                        }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile("Monochrome FLAC (24-bit / 16-bit)", "Nguồn Tidal FLAC ưu tiên tiếp theo", s.sourceMonochrome, accent) { v ->
                            vm.updateSettings { it.copy(sourceMonochrome = v) }
                        }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile("NetEase FLAC / MP3 320k", "Nguồn lossless & 320kbps đa vùng", s.sourceNetease, accent) { v ->
                            vm.updateSettings { it.copy(sourceNetease = v) }
                        }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile("QQ Music (FLAC / 320k)", "Nguồn FLAC 16-bit & 320k từ QQ Music", s.sourceQqMusic, accent) { v ->
                            vm.updateSettings { it.copy(sourceQqMusic = v) }
                        }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile("JioSaavn HQ 320k AAC", "Dự phòng 320k tốc độ cao", s.sourceJiosaavn, accent) { v ->
                            vm.updateSettings { it.copy(sourceJiosaavn = v) }
                        }
                    }
                }

                "app" -> {
                    item {
                        Surface(
                            shape = RoundedCornerShape(14.dp),
                            color = Color.White.copy(alpha = 0.06f),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(14.dp)).clickable {
                                    vm.openSettingsSection(null)
                                    vm.selectTab(MainTab.LIBRARY)
                                }
                        ) {
                            Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Rounded.DownloadDone, contentDescription = null, tint = AppColors.SpotifyGreen)
                                Spacer(Modifier.width(12.dp))
                                Column(Modifier.weight(1f)) {
                                    Text("Nhạc đã tải offline", color = Color.White, fontWeight = FontWeight.SemiBold)
                                    Text("${state.downloadedTracks.size} bài đã lưu trong máy", color = AppColors.TextSecondary, fontSize = 12.sp)
                                }
                                Icon(Icons.Rounded.ChevronRight, contentDescription = null, tint = AppColors.TextSecondary)
                            }
                        }
                    }
                    item {
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            OutlinedButton(onClick = { vm.clearSearchHistory() }, modifier = Modifier.weight(1f)) {
                                Text("Xoá lịch sử tìm", color = Color.White)
                            }
                            OutlinedButton(onClick = { vm.clearAppCache() }, modifier = Modifier.weight(1f)) {
                                Text("Làm mới cache", color = Color.White)
                            }
                        }
                    }
                    item {
                        SettingsLabel("Cập nhật ứng dụng")
                        val upd = state.updateState
                        val updContext = androidx.compose.ui.platform.LocalContext.current
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                            Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Text(
                                    text = when (upd) {
                                        AppUpdateState.Idle -> "Phiên bản hiện tại: v${BuildConfig.VERSION_NAME}"
                                        AppUpdateState.Checking -> "Đang kiểm tra bản cập nhật mới…"
                                        is AppUpdateState.UpToDate -> "Bạn đang dùng bản mới nhất (v${BuildConfig.VERSION_NAME})"
                                        is AppUpdateState.Available -> "Có bản cập nhật: Spotube v${upd.release.version}"
                                        is AppUpdateState.Downloading -> "Đang tải Spotube v${upd.release.version}… ${upd.percent}%"
                                        is AppUpdateState.Verifying -> "Đang xác minh SHA-256 & chữ ký APK…"
                                        is AppUpdateState.NeedsPermission -> "Cần cấp quyền cài ứng dụng từ Spotube để tiếp tục"
                                        is AppUpdateState.Installing -> if (upd.awaitingSystemConfirm) {
                                            "Đang chờ bạn xác nhận cài đặt trên màn hình hệ thống…"
                                        } else {
                                            "Đang chuẩn bị cài đặt Spotube v${upd.release.version}…"
                                        }
                                        is AppUpdateState.Error -> "Lỗi cập nhật: ${upd.message}"
                                    },
                                    color = if (upd is AppUpdateState.Error) Color(0xFFFF8A80) else Color.White,
                                    fontSize = 13.5.sp,
                                    fontWeight = FontWeight.Medium
                                )
                                when (upd) {
                                    is AppUpdateState.Downloading -> {
                                        LinearProgressIndicator(
                                            progress = { (upd.percent / 100f).coerceIn(0f, 1f) },
                                            modifier = Modifier.fillMaxWidth(),
                                            color = accent
                                        )
                                        OutlinedButton(onClick = { vm.cancelUpdateDownload() }) {
                                            Text("Hủy tải", color = Color.White)
                                        }
                                    }
                                    is AppUpdateState.Checking, is AppUpdateState.Verifying, is AppUpdateState.Installing -> {
                                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth(), color = accent)
                                    }
                                    is AppUpdateState.Available -> {
                                        if (upd.release.releaseNotes.isNotBlank()) {
                                            Text(
                                                text = upd.release.releaseNotes,
                                                color = AppColors.TextSecondary,
                                                fontSize = 12.sp,
                                                maxLines = 5,
                                                overflow = TextOverflow.Ellipsis
                                            )
                                        }
                                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                            Button(
                                                onClick = { vm.startUpdateDownload(upd.release) },
                                                colors = ButtonDefaults.buttonColors(containerColor = accent)
                                            ) {
                                                Text("Cập nhật", color = Color.Black, fontWeight = FontWeight.Bold)
                                            }
                                            OutlinedButton(onClick = { vm.checkForUpdates(manual = true) }) {
                                                Text("Kiểm tra lại", color = Color.White)
                                            }
                                        }
                                    }
                                    is AppUpdateState.NeedsPermission -> {
                                        Button(
                                            onClick = {
                                                runCatching {
                                                    updContext.startActivity(AppUpdater.createInstallPermissionIntent(updContext))
                                                }
                                            },
                                            colors = ButtonDefaults.buttonColors(containerColor = accent)
                                        ) {
                                            Text("Mở cài đặt quyền cài APK", color = Color.Black, fontWeight = FontWeight.Bold)
                                        }
                                    }
                                    is AppUpdateState.Error -> {
                                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                            Button(
                                                onClick = { vm.retryUpdate() },
                                                colors = ButtonDefaults.buttonColors(containerColor = accent)
                                            ) {
                                                Text("Thử lại", color = Color.Black, fontWeight = FontWeight.Bold)
                                            }
                                            OutlinedButton(onClick = { vm.checkForUpdates(manual = true) }) {
                                                Text("Kiểm tra lại", color = Color.White)
                                            }
                                        }
                                    }
                                    else -> {
                                        Button(
                                            onClick = { vm.checkForUpdates(manual = true) },
                                            colors = ButtonDefaults.buttonColors(containerColor = accent)
                                        ) {
                                            Text("Kiểm tra cập nhật", color = Color.Black, fontWeight = FontWeight.Bold)
                                        }
                                    }
                                }
                            }
                        }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile(
                            title = "Tự kiểm tra khi mở app",
                            subtitle = "Giới hạn tối đa 6 giờ/lần trên kênh phát hành ổn định",
                            checked = s.autoCheckUpdates,
                            accent = accent
                        ) { v -> vm.updateSettings { it.copy(autoCheckUpdates = v) } }
                        Spacer(Modifier.height(8.dp))
                        ToggleTile(
                            title = "Tự động cài đặt bản cập nhật",
                            subtitle = "Tự tải nền & gửi PackageInstaller (vẫn hỏi xác nhận nếu Android yêu cầu)",
                            checked = s.autoInstallUpdates,
                            accent = accent
                        ) { v -> vm.updateSettings { it.copy(autoInstallUpdates = v) } }
                    }
                    item {
                        Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.05f)) {
                            Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Text("Spotube Android v${BuildConfig.VERSION_NAME}", color = Color.White, fontWeight = FontWeight.Bold)
                                Text("Mã gói · ${BuildConfig.APPLICATION_ID}", color = AppColors.TextSecondary, fontSize = 12.5.sp)
                                Text("InnerTube + Spotify Pathfinder + Monochrome/NetEase/JioSaavn FLAC + LRCLIB Karaoke", color = AppColors.TextSecondary, fontSize = 11.5.sp)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsLabel(text: String) {
    Text(text, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(vertical = 2.dp))
}

@Composable
private fun ToggleTile(title: String, subtitle: String, checked: Boolean, accent: Color, onChecked: (Boolean) -> Unit) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = Color.White.copy(alpha = 0.06f),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp)).clickable { onChecked(!checked) }
    ) {
        Row(modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(title, color = Color.White, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold)
                Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.sp)
            }
            Spacer(Modifier.width(8.dp))
            Switch(
                checked = checked,
                onCheckedChange = onChecked,
                colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = accent)
            )
        }
    }
}

@Composable
private fun ChoiceTile(title: String, subtitle: String, selected: Boolean, accent: Color, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = if (selected) accent.copy(alpha = 0.16f) else Color.White.copy(alpha = 0.06f),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp)).clickable(onClick = onClick)
    ) {
        Row(modifier = Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            RadioButton(selected = selected, onClick = onClick, colors = RadioButtonDefaults.colors(selectedColor = accent))
            Spacer(Modifier.width(6.dp))
            Column {
                Text(title, color = Color.White, fontSize = 14.5.sp, fontWeight = FontWeight.SemiBold)
                Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.sp)
            }
        }
    }
}

@Composable
private fun AccountTile(
    name: String,
    subtitle: String,
    signedIn: Boolean,
    accent: Color,
    onSignIn: () -> Unit,
    onSignOut: () -> Unit
) {
    Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f), modifier = Modifier.fillMaxWidth()) {
        Row(modifier = Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(modifier = Modifier.weight(1f)) {
                Text(name, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Bold)
                Text(subtitle, color = AppColors.TextSecondary, fontSize = 12.sp)
            }
            Spacer(Modifier.width(10.dp))
            if (signedIn) {
                OutlinedButton(onClick = onSignOut) { Text("Đăng xuất", color = Color.White) }
            } else {
                Button(onClick = onSignIn, colors = ButtonDefaults.buttonColors(containerColor = accent)) {
                    Text("Đăng nhập", color = if (accent == AppColors.SpotifyGreen) Color.Black else Color.White, fontWeight = FontWeight.Bold)
                }
            }
        }
    }
}

@Composable
fun SingleLineSearchPill(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    accent: Color,
    onSubmit: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = Color(0xFF1C1E26),
        modifier = Modifier
            .fillMaxWidth()
            .height(46.dp)
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(Icons.Rounded.Search, contentDescription = null, tint = AppColors.TextSecondary, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(10.dp))
            Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                if (value.isEmpty()) {
                    Text(
                        text = placeholder,
                        color = AppColors.TextSecondary,
                        fontSize = 14.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                BasicTextField(
                    value = value,
                    onValueChange = onValueChange,
                    singleLine = true,
                    maxLines = 1,
                    textStyle = TextStyle(color = Color.White, fontSize = 14.5.sp),
                    cursorBrush = SolidColor(accent),
                    modifier = Modifier.fillMaxWidth()
                )
            }
            if (value.isNotEmpty()) {
                IconButton(onClick = { onValueChange("") }, modifier = Modifier.size(32.dp)) {
                    Icon(Icons.Rounded.Close, contentDescription = "Xoá", tint = AppColors.TextSecondary, modifier = Modifier.size(18.dp))
                }
            }
        }
    }
}

@Composable
fun AppUpdateDialog(
    state: AppUpdateState,
    accent: Color,
    onStartUpdate: (com.ytmrs.lossless.update.ReleaseInfo) -> Unit,
    onDismiss: () -> Unit,
    onCancelDownload: () -> Unit,
    onRetry: () -> Unit,
    onOpenPermissionSettings: () -> Unit
) {
    val show = when (state) {
        is AppUpdateState.Available -> !state.dismissed
        is AppUpdateState.Downloading,
        is AppUpdateState.Verifying,
        is AppUpdateState.NeedsPermission,
        is AppUpdateState.Installing,
        is AppUpdateState.Error -> true
        else -> false
    }
    if (!show) return

    val release = when (state) {
        is AppUpdateState.Available -> state.release
        is AppUpdateState.Downloading -> state.release
        is AppUpdateState.Verifying -> state.release
        is AppUpdateState.NeedsPermission -> state.release
        is AppUpdateState.Installing -> state.release
        is AppUpdateState.Error -> state.release
        else -> null
    }

    AlertDialog(
        onDismissRequest = {
            if (state !is AppUpdateState.Downloading && state !is AppUpdateState.Verifying) {
                onDismiss()
            }
        },
        containerColor = Color(0xFF14161D),
        titleContentColor = Color.White,
        textContentColor = Color.White,
        title = {
            Text(
                text = if (release != null) "Có bản cập nhật v${release.version}" else "Lỗi cập nhật",
                fontWeight = FontWeight.Bold
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 320.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Text(
                    text = "Phiên bản hiện tại: v${BuildConfig.VERSION_NAME}",
                    color = AppColors.TextSecondary,
                    fontSize = 12.5.sp
                )
                when (state) {
                    is AppUpdateState.Available -> {
                        val notes = state.release.releaseNotes.ifBlank { "Bản phát hành mới đã sẵn sàng để cài đặt." }
                        Text(text = notes, color = Color.White.copy(alpha = 0.9f), fontSize = 13.5.sp)
                    }
                    is AppUpdateState.Downloading -> {
                        Text(text = "Đang tải ${state.release.apkName} (${state.percent}%)…", fontSize = 13.5.sp)
                        LinearProgressIndicator(
                            progress = { (state.percent / 100f).coerceIn(0f, 1f) },
                            modifier = Modifier.fillMaxWidth(),
                            color = accent
                        )
                    }
                    is AppUpdateState.Verifying -> {
                        Text(text = "Đang xác minh SHA-256, package ID, versionCode và chữ ký…", fontSize = 13.5.sp)
                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth(), color = accent)
                    }
                    is AppUpdateState.NeedsPermission -> {
                        Text(
                            text = "Android yêu cầu bạn bật quyền \"Cài đặt ứng dụng không xác định\" cho Spotube trước khi tiếp tục.",
                            fontSize = 13.5.sp
                        )
                    }
                    is AppUpdateState.Installing -> {
                        Text(
                            text = if (state.awaitingSystemConfirm) {
                                "Hệ thống đang hiển thị hộp thoại xác nhận cài đặt. Hãy chạm Cài đặt/Cập nhật để hoàn tất."
                            } else {
                                "Đang gửi gói cài đặt tới PackageInstaller…"
                            },
                            fontSize = 13.5.sp
                        )
                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth(), color = accent)
                    }
                    is AppUpdateState.Error -> {
                        Text(text = state.message, color = Color(0xFFFF8A80), fontSize = 13.5.sp)
                    }
                    else -> {}
                }
            }
        },
        confirmButton = {
            when (state) {
                is AppUpdateState.Available -> {
                    Button(
                        onClick = { onStartUpdate(state.release) },
                        colors = ButtonDefaults.buttonColors(containerColor = accent)
                    ) {
                        Text("Cập nhật", color = Color.Black, fontWeight = FontWeight.Bold)
                    }
                }
                is AppUpdateState.NeedsPermission -> {
                    Button(
                        onClick = onOpenPermissionSettings,
                        colors = ButtonDefaults.buttonColors(containerColor = accent)
                    ) {
                        Text("Cấp quyền cài đặt", color = Color.Black, fontWeight = FontWeight.Bold)
                    }
                }
                is AppUpdateState.Error -> {
                    Button(
                        onClick = onRetry,
                        colors = ButtonDefaults.buttonColors(containerColor = accent)
                    ) {
                        Text("Thử lại", color = Color.Black, fontWeight = FontWeight.Bold)
                    }
                }
                else -> {}
            }
        },
        dismissButton = {
            when (state) {
                is AppUpdateState.Downloading -> {
                    TextButton(onClick = onCancelDownload) {
                        Text("Hủy tải", color = Color.White)
                    }
                }
                is AppUpdateState.Verifying -> {}
                else -> {
                    TextButton(onClick = onDismiss) {
                        Text("Để sau", color = AppColors.TextSecondary)
                    }
                }
            }
        }
    )
}


@Composable
internal fun SystemEqualizer(s: AppSettings, vm: PlayerViewModel) {
    val accent = flowAccent
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp,16.dp,16.dp,72.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Text("EQ hệ thống áp dụng cho mọi bài và hoạt động cùng hiệu ứng stereo.", color = AppColors.TextSecondary, fontSize = 13.sp) }
        item {
            ToggleTile("Chuẩn hoá âm lượng", "Giữ mức âm lượng đồng đều giữa các bài", s.normalizeVolume, accent) { v ->
                vm.updateSettings { it.copy(normalizeVolume = v) }
            }
        }
        item {
            ToggleTile("Bật Equalizer & Bass Boost", "Bộ chỉnh âm thanh 5 băng tần trực tiếp", s.eqEnabled, accent) { v ->
                vm.updateSettings { it.copy(eqEnabled = v) }
            }
        }
        item {
            SettingsLabel("Preset Equalizer")
            LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                items(EqPreset.entries) { preset ->
                    FilterChip(
                        selected = s.eqEnabled && s.eqBandsMb == preset.bandMillibels,
                        colors = FilterChipDefaults.filterChipColors(selectedContainerColor = accent.copy(.12f), selectedLabelColor = accent),
                        onClick = {
                            vm.updateSettings {
                                it.copy(eqEnabled = true, eqPreset = preset, eqBandsMb = preset.bandMillibels)
                            }
                        },
                        label = { Text(preset.label) }
                    )
                }
            }
        }
        item {
            Surface(shape = RoundedCornerShape(14.dp), color = Color.White.copy(alpha = 0.06f)) {
                Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("5 Băng tần (60Hz · 230Hz · 910Hz · 3.6kHz · 14kHz)", color = AppColors.TextSecondary, fontSize = 12.sp)
                    val labels = listOf("60 Hz", "230 Hz", "910 Hz", "3.6 kHz", "14 kHz")
                    s.eqBandsMb.forEachIndexed { idx, mb ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(labels[idx], color = Color.White, fontSize = 12.sp, modifier = Modifier.width(56.dp))
                            Slider(
                                value = mb.toFloat(),
                                onValueChange = { v ->
                                    vm.updateSettings { cur ->
                                        val next = cur.eqBandsMb.toMutableList()
                                        next[idx] = v.toInt()
                                        cur.copy(eqEnabled = true, eqBandsMb = next)
                                    }
                                },
                                valueRange = -1200f..1200f,
                                colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent, inactiveTrackColor = accent.copy(.16f)),
                                modifier = Modifier.weight(1f)
                            )
                            Text("${mb / 100} dB", color = accent, fontSize = 11.5.sp, modifier = Modifier.width(44.dp))
                        }
                    }
                    HorizontalDivider(color = Color.White.copy(alpha = 0.08f))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Bass Boost", color = Color.White, fontSize = 12.5.sp, modifier = Modifier.width(76.dp))
                        Slider(
                            value = s.bassBoostStrength.toFloat(),
                            onValueChange = { v -> vm.updateSettings { it.copy(eqEnabled = true, bassBoostStrength = v.toInt()) } },
                            valueRange = 0f..1000f,
                            colors = SliderDefaults.colors(thumbColor = accent, activeTrackColor = accent, inactiveTrackColor = accent.copy(.16f)),
                            modifier = Modifier.weight(1f)
                        )
                    }
                }
            }
        }
    }
}

package com.ytmrs.lossless.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.CompareArrows
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.BiasAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.ytmrs.lossless.data.*
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.player.StageBus
import com.ytmrs.lossless.player.acousticStage
import com.ytmrs.lossless.player.electronicStage
import com.ytmrs.lossless.player.popStage
import kotlin.math.*

@Composable
internal fun FlowSound(settings: AppSettings, track: TrackItem?, vm: PlayerViewModel, close: () -> Unit) {
    var system by rememberSaveable { mutableStateOf(false) }
    val stage = settings.songStages[track?.id] ?: settings.flowStage
    var comparing by remember { mutableStateOf(false) }
    DisposableEffect(Unit) { onDispose { StageBus.comparing = false } }
    androidx.compose.ui.window.Dialog(onDismissRequest = close,
        properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.systemBarsPadding()) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(close) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Quay lại", tint = stageText) }
                    Text("Âm thanh", color = stageText, fontSize = 20.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
                    if (!system && stage.enabled) {
                        Row(Modifier.clip(CircleShape).background(flowAccent.copy(.12f))
                            .pointerInput(track?.id) {
                                detectTapGestures(onPress = {
                                    comparing = true
                                    StageBus.comparing = true
                                    try { tryAwaitRelease() } finally {
                                        StageBus.comparing = false
                                        comparing = false
                                    }
                                })
                            }.padding(12.dp),verticalAlignment=Alignment.CenterVertically) {
                            Icon(Icons.AutoMirrored.Rounded.CompareArrows,null,Modifier.size(18.dp),flowAccent)
                            Text(if(comparing) "  Bản gốc" else "  Giữ để so sánh",fontSize=13.sp,color=flowAccent)
                        }
                    }
                }
                Row(Modifier.padding(horizontal = 16.dp, vertical = 6.dp)
                    .background(MaterialTheme.colorScheme.surface, CircleShape).padding(4.dp)) {
                    for (eq in listOf(false,true)) {
                        val selected = system == eq
                        val color = if (selected) flowAccent else AppColors.TextSecondary
                        Row(Modifier.weight(1f).clip(CircleShape)
                            .background(if (selected) MaterialTheme.colorScheme.primary.copy(.13f) else Color.Transparent)
                            .clickable { system = eq }.heightIn(min = 46.dp),
                            horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                            Icon(if (eq) Icons.Rounded.Equalizer else Icons.Rounded.Headphones,null,Modifier.size(19.dp),color)
                            Text(if (eq) "  EQ hệ thống" else "  Hiệu ứng",fontSize=14.sp,color=color)
                        }
                    }
                }
                if (system) SystemEqualizer(settings, vm)
                else Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp,16.dp,16.dp,80.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    StageControls(settings, track, vm, comparing)
                    if (track == null) Text("Cấu hình chung. Bài có tùy chỉnh riêng sẽ giữ thiết lập của bài đó.",
                        color = AppColors.TextSecondary, fontSize = 13.sp)
                }
            }
        }
    }
}

private val stageHighlight: Color
    @Composable get() {
        val scheme = MaterialTheme.colorScheme
        return remember(scheme.primary, scheme.secondary, scheme.surface) {
            readableTint(lerp(scheme.primary, scheme.secondary, .72f), scheme.surface)
        }
    }
private val stageText = AppColors.TextPrimary
private val labels = listOf("Âm sắc", "Sân khấu", "Không gian", "Độ lớn")
private val hz = listOf("31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k")

@Composable
private fun StageGlyph(index: Int, stage: FlowStage) {
    val accent = flowAccent
    val highlight = stageHighlight
    Box(Modifier.fillMaxWidth().height(68.dp), contentAlignment = Alignment.BottomCenter) {
        Canvas(Modifier.fillMaxSize().padding(horizontal = 4.dp, vertical = 6.dp)) {
            val brush = Brush.horizontalGradient(listOf(lerp(accent, Color.White, .38f), accent, highlight))
            val w = size.width
            val h = size.height
            val stroke = Stroke(2.dp.toPx(), cap = StrokeCap.Round)
            when (index) {
                0 -> {
                    drawLine(stageText.copy(.25f), Offset(0f,h/2), Offset(w,h/2))
                    val wave = Path()
                    repeat(101) {
                        val x = it / 100f
                        val y = h * (.58f - sin(x * 2.8f * PI.toFloat()) * .13f - stage.tone * .002f * (x - .5f) - stage.bass*.003f*exp(-70*(x-.14f).pow(2)) - stage.presence*.004f*exp(-70*(x-.55f).pow(2)))
                        if (it == 0) wave.moveTo(0f,y) else wave.lineTo(w*x,y)
                    }
                    drawPath(wave, brush, style = stroke)
                }
                1, 2 -> {
                    val center = Offset(w/2, h * .94f)
                    if (index == 2) {
                        drawArc(stageText.copy(.65f),180f,180f,false,Offset(w*.1f,0f),Size(w*.8f,h*1.65f),style=stroke)
                        for (x in listOf(w*.1f,w*.9f)) drawLine(stageText.copy(.65f),Offset(x,h*.825f),Offset(x,h),2.dp.toPx())
                        drawLine(stageText.copy(.65f), Offset(0f,h),Offset(w,h),2.dp.toPx())
                    }
                    repeat(3) { n ->
                        val r = if (index == 1) (.28f + n*.105f)*(.8f+stage.width*.002f) else (.06f+n*.07f+stage.room*.001f)
                        val ry = h*r*1.85f
                        drawArc(brush, if (index == 1) 204f else 180f, if (index == 1) 132f else 180f,
                            false,center - Offset(w*r,ry),Size(w*r*2,ry*2),style=stroke)
                    }
                }
                else -> repeat(19) { n ->
                    val x = w*(n+.5f)/19
                    val a = h*(.12f+.32f*abs(sin(n*.48f)).pow(4))
                    drawLine(stageText.copy(.18f),Offset(x,h/2-a),Offset(x,h/2+a),w*.032f,StrokeCap.Round)
                    val b = if(stage.smartLevel) min(a,h*.25f) else a*(1-stage.night*.005f)
                    drawLine(brush,Offset(x,h/2-b),Offset(x,h/2+b),w*.032f,StrokeCap.Round)
                }
            }
        }
        if (index == 1) Icon(Icons.Rounded.Headphones,null,Modifier.size(24.dp),stageText)
    }
}

@Composable
private fun Scene(stage: FlowStage) {
    val surface = MaterialTheme.colorScheme.surface
    val cyan = Color(0xff53dafa)
    val violet = lerp(Color(0xffab9aff),flowAccent,.10f)
    val pink = Color(0xffff72e7)
    val active = stage.enabled
    val power by androidx.compose.animation.core.animateFloatAsState(if(active) 1f else 0f,label="stage")
    val angle by androidx.compose.animation.core.animateFloatAsState(when {
        !active -> 45f
        stage.surround -> 82f
        else -> (52f+stage.width*.30f-stage.crossfeed*.055f).coerceIn(39f,78f)
    },label="width")
    val depth by androidx.compose.animation.core.animateFloatAsState(if(active) stage.room*.01f else 0f,label="room")
    // One polar coordinate system for the listener, source icons, grid and sound field.
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val radius = minOf((maxWidth.value-82f)/2,116f)
        val cx = maxWidth.value/2
        val cy = radius+39f
        val radians = angle*PI.toFloat()/180f
        val dx = radius*sin(radians)
        val dy = radius*cos(radians)
        val diameter = radius*2
        Box(Modifier.fillMaxWidth().height((diameter+50f).dp)) {
            Canvas(Modifier.fillMaxSize()) {
                val center = Offset(cx.dp.toPx(),cy.dp.toPx())
                val r = radius.dp.toPx()
                val grid = stageText.copy(.20f)
                val dotted = PathEffect.dashPathEffect(floatArrayOf(2.dp.toPx(),4.dp.toPx()))
                val gridStroke = Stroke(.75.dp.toPx(),pathEffect=dotted)
                for(n in 1..3) drawCircle(grid,r*n/3,center,style=gridStroke)
                for(n in 0..11) {
                    val a = n*PI.toFloat()/6
                    val direction = Offset(cos(a),sin(a))
                    drawLine(stageText.copy(.075f),center+direction*(r*.30f),center+direction*r,.7.dp.toPx())
                }
                val bounds = androidx.compose.ui.geometry.Rect(center,r)
                val arc = Path().apply { arcTo(bounds,270f-angle,angle*2,true) }
                val l = center-Offset(dx.dp.toPx(),dy.dp.toPx())
                val h = center+Offset(dx.dp.toPx(),-dy.dp.toPx())
                val contour = Path().apply {
                    moveTo(h.x,h.y)
                    quadraticTo(center.x+r*.47f,center.y-r*.12f,center.x,center.y)
                    quadraticTo(center.x-r*.47f,center.y-r*.12f,l.x,l.y)
                }
                val field = Path().apply {
                    addPath(contour)
                    arcTo(bounds,270f-angle,angle*2,false)
                    close()
                }
                val rim = Brush.horizontalGradient(listOf(cyan,violet,pink),l.x,h.x)
                drawPath(field,Brush.verticalGradient(listOf(violet.copy(.34f*power),
                    violet.copy(.13f*power),Color.Transparent),center.y-r,center.y))
                drawPath(field,rim,alpha=.055f*power)
                drawPath(arc,rim,alpha=.16f*power,style=Stroke(5.dp.toPx()))
                drawPath(arc,rim,alpha=.45f+.55f*power,style=Stroke(1.8.dp.toPx()))
                drawPath(contour,stageText.copy(.65f*power),style=Stroke(1.dp.toPx(),pathEffect=dotted))
                if (depth>.01f) {
                    drawArc(rim,270f-angle,angle*2,false,
                        topLeft=center-Offset(r,r)*(1f-depth*.20f),
                        size=Size(r,r)*(2f-depth*.40f),alpha=depth*.65f,style=gridStroke)
                }
                if (active && stage.surround) {
                    for (i in 1..5) {
                        val a = i*PI.toFloat()/6
                        drawCircle(lerp(pink,cyan,i/6f),3.dp.toPx(),center+Offset(cos(a),sin(a))*r)
                    }
                }
                drawCircle(Brush.radialGradient(listOf(violet.copy(.23f),Color.Transparent),center,49.dp.toPx()),
                    49.dp.toPx(),center)
                drawCircle(Brush.sweepGradient(listOf(pink,violet,cyan,violet,pink),center),
                    31.dp.toPx(),center,alpha=.42f+power*.55f,
                    style=Stroke((1+power*stage.bass*.13f).dp.toPx()))
            }
            fun at(x: Float,y: Float,w: Float,h: Float=w) =
                Modifier.offset((x-w/2).dp,(y-h/2).dp).size(w.dp,h.dp)
            for (i in -1..1) {
                val color = when(i) { -1 -> cyan; 1 -> pink; else -> violet }
                val x = cx+i*dx
                val y = cy-if(i==0) radius else dy
                val diameterDp = if(i==0 && active) 26f+stage.presence*.05f else 26f
                val label = when(i) { -1 -> "Đệm trái"; 1 -> "Đệm phải"; else -> "Giọng hát" }
                Icon(if(i==0) Icons.Rounded.Mic else Icons.Rounded.MusicNote,null,
                    at(x,y,diameterDp).background(if(i==0) violet else color.copy(.15f).compositeOver(surface),CircleShape)
                        .border(1.4.dp,color,CircleShape).padding(5.dp),if(i==0) surface else color)
                Text(label,at(x,y+if(i==0) -26f else 26f,82f,24f),
                    textAlign=androidx.compose.ui.text.style.TextAlign.Center,
                    color=if(i==0) stageText else color,fontSize=11.sp,maxLines=1)
            }
            Icon(Icons.Rounded.Headphones,"Vị trí nghe",at(cx,cy,48f)
                .background(surface,CircleShape).padding(6.dp),stageText)
            Text(if(active && stage.bass>0) "Trầm ${stage.bass}%" else "Bạn",at(cx,cy+45f,96f,25f),color=stageText,fontSize=12.sp,
                textAlign=androidx.compose.ui.text.style.TextAlign.Center)
        }
    }
}

@Composable
private fun Guide(text: String) {
    Text(text,color=AppColors.TextSecondary,fontSize=13.sp,lineHeight=19.sp)
}

@Composable
private fun Spectrum(track: TrackItem?, vm: PlayerViewModel) {
    val state by vm.ui.collectAsState()
    var sample by remember(track?.id) { mutableLongStateOf(0L) }
    DisposableEffect(Unit) {
        StageBus.screenOpen = true
        onDispose { StageBus.screenOpen = false }
    }
    LaunchedEffect(track?.id,state.isPlaying) {
        while (track != null && state.isPlaying) {
            sample = if(StageBus.readingFor==track.id && System.nanoTime()-StageBus.timestamp in 0L..1500000000L) StageBus.reading else 0L
            kotlinx.coroutines.delay(400)
        }
    }
    if(track == null) {
        Guide("Phát một bài stereo để xem dải âm nổi bật và gợi ý chỉnh.")
        return
    }
    Row(verticalAlignment=Alignment.CenterVertically) {
        Text(track.title,Modifier.weight(1f),color=stageText,fontWeight=FontWeight.Bold,maxLines=2)
        IconButton({vm.togglePlayPause()}) {
            Icon(if(state.isPlaying) Icons.Rounded.Pause else Icons.Rounded.PlayArrow,
                if(state.isPlaying) "Tạm dừng" else "Phát",tint=flowAccent)
        }
    }
    if(sample == 0L) {
        Guide(if(state.isPlaying) "Đang chờ tín hiệu stereo…" else "Nhấn phát để phân tích đoạn nhạc.")
        return
    }
    val b = (sample shr 8).toInt() and 255
    val h = sample.toInt() and 255
    val m = 100-b-h
    Text("Ước tính trước hiệu ứng · ${(sample shr 16)/1000.0} kHz",color=flowAccent,fontSize=12.sp)
    Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
        listOf("Trầm" to b,"Trung" to m,"Cao" to h).forEach { (label,v) ->
            Column(Modifier.weight(1f)) {
                Text("$label $v%",color=stageText,fontSize=12.sp)
                Box(Modifier.fillMaxWidth().height(5.dp).background(stageText.copy(.1f),CircleShape)) {
                    Box(Modifier.fillMaxWidth(v*.01f).fillMaxHeight().background(flowAccent,CircleShape))
                }
            }
        }
    }
    Guide(when {
        b>=max(m,h) -> "Đoạn này thiên trầm. Nếu tiếng trống lấn lời, giảm 62–125 Hz khoảng 2 dB."
        h>=max(b,m) -> "Dải cao nổi bật. Nếu tiếng chũm chọe gắt, giảm 8 kHz khoảng 1–2 dB."
        else -> "Dải trung nổi bật. Nếu lời hơi gắt, giảm 2 kHz khoảng 1 dB. Muốn thêm lực, thử tăng nhẹ 62 Hz."
    })
}

private val styles = listOf(
    "Thông minh" to FlowStage(enabled=true,smartTone=true,autoStyle=true),
    "Giọng hát" to FlowStage(enabled=true,presence=65,width=0,room=5),
    "Pop" to popStage,
    "Acoustic" to acousticStage,
    "Ballad" to FlowStage(enabled=true,presence=55,room=27,space=1),
    "Điện tử" to electronicStage,
    "Rock" to FlowStage(enabled=true,bass=40,presence=30,tone=15,room=22),
    "Bản gốc" to FlowStage(enabled=false,width=0,room=0)
)

@Composable
private fun Choices(names: List<String>, selected: Int, showShape: Boolean=false, choose: (Int)->Unit) {
    val accent = flowAccent
    val other = stageHighlight
    names.chunked(2).forEachIndexed { r, row ->
        Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
            row.forEachIndexed { c, name ->
                val i = r*2+c
                FilterChip(selected==i,{choose(i)},{
                    if (showShape) {
                        val preset = styles[i].second
                        Canvas(Modifier.size(29.dp)) {
                            val radius = size.width/2
                            drawCircle(accent.copy(.35f),radius,style=Stroke(1.dp.toPx()))
                            val path = Path().apply {
                                val top=radius*(.68f-preset.presence*.008f)
                                val right=radius*(1.24f+preset.width*.01f)
                                val bottom=radius*(1.28f+preset.bass*.01f)
                                val left=radius*(.75f-preset.room*.017f)
                                moveTo(radius,top)
                                quadraticTo(right,top,right,radius)
                                quadraticTo(right,bottom,radius,bottom)
                                quadraticTo(left,bottom,left,radius)
                                quadraticTo(left,top,radius,top)
                                close()
                            }
                            if (preset.enabled) {
                                drawPath(path,Brush.linearGradient(listOf(accent,other)),alpha=.45f)
                                drawPath(path,accent,style=Stroke(1.dp.toPx()))
                            } else drawCircle(accent,radius*.21f)
                        }
                        Spacer(Modifier.width(6.dp))
                    }
                    Text(name,fontSize=13.sp)
                },Modifier.weight(1f).heightIn(min=if(showShape) 54.dp else 42.dp),
                    colors=FilterChipDefaults.filterChipColors(selectedContainerColor=flowAccent.copy(.14f),selectedLabelColor=flowAccent))
            }
        }
    }
}

@Composable
private fun Option(label: String, on: Boolean, change: (Boolean) -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(label,Modifier.weight(1f),color=stageText)
        Switch(on,change)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun StageControls(settings: AppSettings, track: TrackItem?, vm: PlayerViewModel, comparing: Boolean) {
    val id = track?.id?.takeIf { it.isNotBlank() }
    val custom = id != null && id in settings.songStages
    val saved = settings.songStages[id] ?: settings.flowStage
    val latest by vm.songHint.collectAsState()
    val hint = latest?.takeIf { it.id==id }
    val automatic = saved.autoStyle && saved.enabled
    val stage = if (automatic && hint!=null) hint.preset else saved
    fun save(value: FlowStage) {
        vm.updateSettings { s ->
            if (custom) s.copy(songStages = s.songStages + (id to value.bounded()))
            else s.copy(flowStage = value.bounded())
        }
    }
    var panel by rememberSaveable { mutableIntStateOf(-1) }

    val tint = flowAccent
    val highlight = stageHighlight
    val surface = MaterialTheme.colorScheme.surface
    val hero = Brush.linearGradient(listOf(
        tint.copy(if (stage.enabled && !comparing) .13f else .05f).compositeOver(surface),
        surface, highlight.copy(.05f).compositeOver(surface)))
    Column(Modifier.fillMaxWidth().background(hero,RoundedCornerShape(22.dp)).padding(16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(if (stage.enabled && !comparing) Icons.Rounded.SpatialAudio else Icons.Rounded.Headphones,null, tint=tint)
            Text(if (comparing) "  Đang so sánh" else "  Sân khấu stereo", Modifier.weight(1f),
                fontWeight=FontWeight.Bold, fontSize=18.sp,color=stageText)
            Switch(stage.enabled, { save(saved.copy(enabled = it)) })
        }
        Scene(stage.copy(enabled=stage.enabled && !comparing))
        Text(when {
            comparing || !stage.enabled -> "Bản gốc · Hiệu ứng stereo đang tắt"
            stage.surround -> "Vòm tai nghe · Mô phỏng trễ hai kênh"
            stage.width < 0 -> "Tập trung · Nhạc đệm gần trung tâm"
            else -> "Độ rộng ${stage.width}% · Phản xạ ${stage.room}%"
        },color=tint,fontSize=13.sp)
        if (hint != null) {
            HorizontalDivider(Modifier.padding(vertical=12.dp),color=stageText.copy(.10f))
            Row(verticalAlignment=Alignment.CenterVertically) {
                Icon(Icons.Rounded.AutoAwesome,null,Modifier.size(18.dp),tint)
                Text("  Bài này thiên về ${hint.style}",color=stageText,fontSize=16.sp,fontWeight=FontWeight.Bold)
            }
            Spacer(Modifier.height(6.dp))
            Guide(hint.reason)
            Spacer(Modifier.height(8.dp))
            Text(when {
                comparing -> "Đang nghe bản gốc"
                automatic -> "Đang áp dụng · ${hint.description}"
                else -> "Đề xuất · ${hint.description}"
            },color=tint,fontSize=13.sp)
            if (!automatic) TextButton({ save(styles.first().second) }) {
                Text("Bật Thông minh",color=tint)
            }
        } else if (track != null) Guide("Phát vài giây để nhận gợi ý theo bài. Flow chỉ phân tích phần đã nghe.")

    }
    Column(Modifier.fillMaxWidth().background(surface,RoundedCornerShape(18.dp)).padding(14.dp),
        verticalArrangement=Arrangement.spacedBy(9.dp)) { Spectrum(track,vm) }
    if (id != null) Option("Chỉnh riêng · ${track.title}",custom) { on ->
        vm.updateSettings { s ->
            val entries = s.songStages.toMutableMap()
            if (on) {
                if (entries.size >= 100) entries.remove(entries.keys.first())
                entries[id] = s.flowStage
            } else entries.remove(id)
            s.copy(songStages = entries)
        }
    }
    Text("Phong cách âm thanh",fontWeight=FontWeight.Bold,color=stageText,fontSize=19.sp)
    Guide("Thông minh tự chọn mẫu theo từng bài. Chỉnh tay sẽ giữ mức bạn chọn. EQ hệ thống hoạt động độc lập.")
    Guide("Trên là giọng hát, dưới là trầm, trái là độ vang và phải là độ rộng.")
    Choices(styles.map { it.first },styles.indexOfFirst { it.second == saved },true) { save(styles[it].second) }
    Text("Tự tinh chỉnh",fontWeight=FontWeight.Bold,color=stageText,fontSize=19.sp)
    Guide("Chạm một thẻ để mở bảng chỉnh bên dưới. Thay đổi được lưu tự động.")
    val hints = listOf(
        if(automatic || stage.smartTone) "Thông minh" else if(stage.presence+stage.bass>0) "Trầm ${stage.bass}% · Lời ${stage.presence}%" else if (stage.curve.any { it != 0 }) "EQ tùy chỉnh" else "EQ 10 dải",
        if (stage.surround) "Vòm tai nghe" else if (stage.width < 0) "Tập trung ${-stage.width}%" else "Độ rộng ${stage.width}%",
        if (stage.room == 0) "Không phản xạ" else "Phản xạ ${stage.room}%",
        if (stage.smartLevel) "Thông minh" else if (stage.night == 0) "Tắt" else "Ban đêm ${stage.night}%"
    )
    for (row in 0..1) {
        Row(horizontalArrangement=Arrangement.spacedBy(12.dp)) {
            repeat(2) { column ->
                val n = row*2 + column
                val shape = RoundedCornerShape(18.dp)
                Column(Modifier.weight(1f).clip(shape).background(if (panel==n) tint.copy(.085f).compositeOver(surface) else surface)
                    .border(1.dp, if (panel==n) tint else AppColors.GlassBorder,shape)
                    .clickable { panel = if (panel==n) -1 else n }.padding(12.dp)) {
                    StageGlyph(n,stage)
                    Row(verticalAlignment=Alignment.CenterVertically) {
                        Text(labels[n],Modifier.weight(1f),fontWeight=FontWeight.Bold,color=stageText)
                        Icon(if (panel==n) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore,null,tint=stageText)
                    }
                    Text(hints[n],fontSize=12.sp,color=AppColors.TextSecondary)
                }
            }
        }
        if (panel / 2 == row && panel >= 0) key(panel,id,custom) {
            val reveal = remember { BringIntoViewRequester() }
            LaunchedEffect(panel) {
                withFrameNanos { }
                reveal.bringIntoView()
            }
            Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface,RoundedCornerShape(18.dp))
                .padding(14.dp),verticalArrangement=Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth().bringIntoViewRequester(reveal), verticalAlignment=Alignment.CenterVertically) {
                    Text("Hiệu ứng stereo",Modifier.weight(1f),fontWeight=FontWeight.Bold,color=tint)
                    Switch(stage.enabled, { save(saved.copy(enabled=it)) })
                }
                if (!stage.enabled) Text("Bật sân khấu stereo để nghe thay đổi.",color=flowAccent,fontSize=13.sp)
                when (panel) {
                    0 -> {
                        Guide("Siêu trầm tăng lực cho trống và bass. Giọng hát rõ nét nâng dải trung ở giữa hai kênh. Có thể dùng cùng lúc.")
                        Option("Tự cân bằng theo bài",stage.smartTone) {save(stage.copy(smartTone=it))}
                        StageSlider("Siêu trầm",stage.bass) {save(stage.copy(bass=it))}
                        StageSlider("Giọng hát rõ nét",stage.presence) {save(stage.copy(presence=it))}
                        StageSlider("Trầm / Sáng",stage.tone,-100) { save(stage.copy(tone=it)) }
                        var band by rememberSaveable { mutableIntStateOf(5) }
                        Canvas(Modifier.fillMaxWidth().height(72.dp)) {
                            drawLine(stageText.copy(.2f),Offset(0f,size.height/2),Offset(size.width,size.height/2))
                            var prev: Offset? = null
                            stage.curve.forEachIndexed { i, db ->
                                val p = Offset((i+.5f)*size.width/10,size.height*(.5f-db/22f))
                                prev?.let {
                                    val mid = (it.x+p.x)/2
                                    val segment = Path().apply {
                                        moveTo(it.x,it.y)
                                        cubicTo(mid,it.y,mid,p.y,p.x,p.y)
                                    }
                                    drawPath(segment,tint,style=Stroke(2.dp.toPx()))
                                }
                                drawCircle(if (i==band) highlight else tint,if (i==band) 6.dp.toPx() else 3.dp.toPx(),p)
                                prev=p
                            }
                        }
                        for (r in 0..1) Row {
                            repeat(5) { c ->
                                val i = r*5+c
                                TextButton({band=i},Modifier.weight(1f),contentPadding=PaddingValues(0.dp)) {
                                    Text(hz[i], Modifier.background(if (band==i) tint.copy(.15f) else Color.Transparent,CircleShape).padding(horizontal=9.dp,vertical=5.dp), color=if (band==i) tint else stageText)
                                }
                            }
                        }
                        Guide(when(band) {
                            0,1 -> "Rung sâu và tiếng trống. Giảm nếu bass bị ù."
                            2,3 -> "Độ ấm của bass và giọng. Giảm nếu âm bị đục."
                            4,5 -> "Thân giọng và nhạc cụ. Tăng nhẹ nếu lời mỏng."
                            6,7 -> "Độ rõ của lời và tiếng đàn. Giảm nếu chói."
                            else -> "Độ thoáng, tiếng gió và chũm chọe. Giảm nếu âm xì."
                        })
                        key(band) {
                            StageSlider(if (band < 5) "${hz[band]} Hz" else "${hz[band].dropLast(1)} kHz",stage.curve[band],-9,9," dB") { v ->
                                save(stage.copy(curve=stage.curve.toMutableList().apply { set(band,v) }))
                            }
                        }
                        TextButton({save(stage.copy(curve=List(10){0},tone=0,bass=0,presence=0,smartTone=false))}) { Text("Đặt lại âm sắc",color=flowAccent) }
                    }
                    1 -> {
                        Scene(stage.copy(enabled=!comparing))
                        Guide("Mở rộng để tách nhạc đệm sang hai bên. Tập trung gom âm vào giữa. Trộn chéo giúp nghe tai nghe tự nhiên hơn.")
                        Choices(listOf("Rộng","Tự nhiên","Tập trung","Nguyên bản"),-1) {
                            save(when(it) {
                                0 -> stage.copy(width=55,surround=false)
                                1 -> stage.copy(width=max(0,stage.width),crossfeed=65,surround=false)
                                2 -> stage.copy(width=-65,crossfeed=0,surround=false)
                                else -> stage.copy(width=0,crossfeed=0,surround=false)
                            })
                        }
                        Option("Vòm tai nghe · Thử nghiệm",stage.surround) {save(stage.copy(surround=it))}
                        if (stage.surround) Text("Dùng tai nghe stereo. Mô phỏng bằng độ trễ và phản xạ, thay cho chỉnh độ rộng.",color=AppColors.TextSecondary)
                        else {
                            Option("Tự chỉnh độ rộng",stage.adaptive) {save(stage.copy(adaptive=it))}
                            StageSlider("Tập trung / Rộng",stage.width,-100) {save(stage.copy(width=it,crossfeed=if(it<0) 0 else stage.crossfeed))}
                            if(stage.width>=0) StageSlider("Trộn chéo tai nghe",stage.crossfeed) {save(stage.copy(crossfeed=it))}
                        }
                    }
                    2 -> {
                        StageGlyph(2,stage)
                        Choices(listOf("Sân khấu live","Hòa nhạc","Rạp phim","Không vang"),if(stage.room==0) 3 else stage.space) {
                            save(if(it==3 || (stage.space==it && stage.room>0)) stage.copy(room=0)
                                else stage.copy(space=it,room=if(stage.room>0) stage.room else 25))
                        }
                        Guide(when(stage.space) {
                            1 -> "Phòng hòa nhạc có đuôi vang dài. Hợp với piano và nhạc không lời."
                            2 -> "Rạp phim có phản xạ sớm và sâu. Thử với nhạc phim."
                            else -> "Sân khấu live có tiếng dội ngắn. Hợp với pop và rock."
                        })
                        StageSlider("Phản xạ",stage.room) {save(stage.copy(room=it))}
                    }
                    3 -> {
                        StageGlyph(3,stage)
                        Guide("Ban đêm giảm các đoạn lớn đột ngột. Thông minh tự cân bằng theo mức tín hiệu. Chỉ dùng một chế độ mỗi lần.")
                        Row(verticalAlignment=Alignment.CenterVertically) {
                            Icon(if (stage.smartLevel) Icons.Rounded.AutoAwesome else Icons.Rounded.Bedtime, null,tint=flowAccent)
                            Spacer(Modifier.width(10.dp))
                            Option("Âm lượng thông minh",stage.smartLevel) {save(stage.copy(smartLevel=it))}
                        }
                        if (!stage.smartLevel) StageSlider("Giảm âm lớn ban đêm",stage.night) {save(stage.copy(night=it))}
                        else Text("Tự cân bằng theo tín hiệu stereo. Không dùng đồng thời chế độ đêm.",color=AppColors.TextSecondary)
                    }
                }
            }
        }
    }
    Row(verticalAlignment=Alignment.CenterVertically) {
        Icon(Icons.Rounded.VerifiedUser,null,tint=flowAccent)
        Text("  Chống vỡ tiếng · Giới hạn đỉnh khi bật hiệu ứng",color=stageText,fontSize=13.sp)
    }
}

@Composable
internal fun StageSlider(label: String, value: Int, min: Int = 0, max: Int = 100, unit: String = "%", commit: (Int) -> Unit) {
    var draft by remember(value) { mutableFloatStateOf(value.toFloat()) }
    Column {
        Text("$label   ${draft.roundToInt()}$unit", color = stageText, fontSize = 13.sp)
        Slider(draft, { draft = it }, valueRange = min.toFloat()..max.toFloat(),
            onValueChangeFinished = { commit(draft.roundToInt()) },
            colors = SliderDefaults.colors(thumbColor = flowAccent, activeTrackColor = flowAccent, inactiveTrackColor = flowAccent.copy(.16f)))
    }
}

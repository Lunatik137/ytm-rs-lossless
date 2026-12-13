package com.ytmrs.lossless.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.automirrored.rounded.Redo
import androidx.compose.material.icons.automirrored.rounded.Undo
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.ytmrs.lossless.player.BeatAnalysis
import com.ytmrs.lossless.player.PlayerViewModel
import com.ytmrs.lossless.player.StudioMixConfig
import com.ytmrs.lossless.player.StudioPair
import com.ytmrs.lossless.player.StudioPreset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

@Composable
internal fun StudioDialog(vm: PlayerViewModel, initial: Int, last: Int, accent: Color, dismiss: () -> Unit) {
    var index by remember { mutableIntStateOf(initial) }
    key(index) {
        var pair by remember { mutableStateOf<StudioPair?>(null) }
        var error by remember { mutableStateOf<String?>(null) }
        var config by remember { mutableStateOf(StudioMixConfig()) }
        val undoStack = remember { mutableStateListOf<StudioMixConfig>() }
        val redoStack = remember { mutableStateListOf<StudioMixConfig>() }
        var preview by remember { mutableStateOf<Job?>(null) }
        var previewModeLabel by remember { mutableStateOf<String?>(null) }
        val scope = rememberCoroutineScope()

        fun commitConfig(next: StudioMixConfig) {
            if (next == config) return
            undoStack.add(config)
            if (undoStack.size > 32) undoStack.removeAt(0)
            redoStack.clear()
            config = next
        }

        LaunchedEffect(index) {
            try {
                val loaded = vm.loadStudioPair(index)
                pair = loaded
                config = loaded.savedConfig ?: loaded.config
                undoStack.clear()
                redoStack.clear()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.message
            }
        }

        val loaded = pair
        val editedPlan = loaded?.let { config.toPlan(it.plan, it.maxOverlap, it.maxCue) }
        val bpm = loaded?.plan?.effectiveBBpm ?: loaded?.tail?.bpm
        val meter = loaded?.tail?.rhythm?.meter ?: 4
        val barMs = if (bpm != null && bpm > 40f) (meter * 60_000f / bpm) else 2000f
        val overlapBars = config.overlapMs / barMs

        AlertDialog(
            onDismissRequest = dismiss,
            containerColor = Color(0xFF14161F),
            titleContentColor = Color.White,
            textContentColor = Color.White,
            shape = RoundedCornerShape(20.dp),
            title = { Text("Chỉnh chuyển tiếp", fontSize = 19.sp, fontWeight = FontWeight.SemiBold) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        IconButton(enabled = index > 0 && preview == null, onClick = { index-- }) {
                            Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = "Cặp trước")
                        }
                        Text("${index + 1} / ${last + 1}", color = Color.White.copy(alpha = 0.72f), fontSize = 12.sp)
                        IconButton(enabled = index < last && preview == null, onClick = { index++ }) {
                            Icon(Icons.AutoMirrored.Rounded.ArrowForward, contentDescription = "Cặp sau")
                        }
                        Spacer(Modifier.weight(1f))
                        IconButton(
                            enabled = undoStack.isNotEmpty() && preview == null,
                            onClick = {
                                if (undoStack.isNotEmpty()) {
                                    redoStack.add(config)
                                    config = undoStack.removeAt(undoStack.lastIndex)
                                }
                            }
                        ) { Icon(Icons.AutoMirrored.Rounded.Undo, contentDescription = "Hoàn tác") }
                        IconButton(
                            enabled = redoStack.isNotEmpty() && preview == null,
                            onClick = {
                                if (redoStack.isNotEmpty()) {
                                    undoStack.add(config)
                                    config = redoStack.removeAt(redoStack.lastIndex)
                                }
                            }
                        ) { Icon(Icons.AutoMirrored.Rounded.Redo, contentDescription = "Làm lại") }
                    }
                    HorizontalDivider(Modifier.padding(bottom = 12.dp), color = Color.White.copy(alpha = 0.10f))
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                    if (loaded == null && error == null) CircularProgressIndicator(color = accent)
                    if (loaded != null && editedPlan != null) {
                        Text(loaded.titleA, style = MaterialTheme.typography.titleSmall)
                        val tailLenMs = minOf(16000L, loaded.durationMs).toFloat().coerceAtLeast(1000f)
                        val tailMarker = 1f - (config.overlapMs + config.cueOutOffsetMs) / tailLenMs
                        StudioWaveformTimeline(
                            analysis = loaded.tail,
                            markerFraction = tailMarker,
                            sliceDurationMs = tailLenMs,
                            baseColor = Color(0xff64b5f6)
                        )
                        Text(
                            "Chồng hai bài · ${config.overlapMs} ms (~${String.format("%.1f", overlapBars)} bars)" +
                                if (config.cueOutOffsetMs > 0) " · Cue Out -${config.cueOutOffsetMs} ms" else "",
                            style = MaterialTheme.typography.bodySmall
                        )
                        Slider(
                            value = config.overlapMs.toFloat(),
                            onValueChange = { commitConfig(config.copy(overlapMs = it.roundToInt())) },
                            enabled = preview == null,
                            valueRange = 500f..loaded.maxOverlap.coerceAtLeast(500).toFloat()
                        )
                        Text("Dịch Cue Out · -${config.cueOutOffsetMs} ms", style = MaterialTheme.typography.bodySmall)
                        Slider(
                            value = config.cueOutOffsetMs.toFloat(),
                            onValueChange = { commitConfig(config.copy(cueOutOffsetMs = it.roundToInt())) },
                            enabled = preview == null,
                            valueRange = 0f..minOf(4000, loaded.maxOverlap).toFloat()
                        )

                        Spacer(Modifier.height(4.dp))
                        Text(loaded.titleB, style = MaterialTheme.typography.titleSmall)
                        StudioWaveformTimeline(
                            analysis = loaded.head,
                            markerFraction = config.cueInMs / 12000f,
                            sliceDurationMs = 12000f,
                            baseColor = Color(0xff81c784)
                        )
                        Text("Điểm vào (Cue In) · ${config.cueInMs} ms", style = MaterialTheme.typography.bodySmall)
                        Slider(
                            value = config.cueInMs.toFloat(),
                            onValueChange = { commitConfig(config.copy(cueInMs = it.roundToInt())) },
                            enabled = preview == null,
                            valueRange = 0f..loaded.maxCue.coerceAtLeast(100).toFloat()
                        )

                        Spacer(Modifier.height(6.dp))
                        Text("Kiểu chuyển tiếp", style = MaterialTheme.typography.labelMedium)
                        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            StudioPreset.entries.forEach { preset ->
                                FilterChip(
                                    selected = config.preset == preset,
                                    enabled = preview == null,
                                    onClick = { commitConfig(config.appliedPreset(preset, loaded.plan)) },
                                    label = { Text(preset.label) }
                                )
                            }
                        }

                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Switch(
                                    checked = config.beatSync,
                                    enabled = preview == null && loaded.plan.matched,
                                    onCheckedChange = { commitConfig(config.copy(beatSync = it)) }
                                )
                                Text("Beat Sync", style = MaterialTheme.typography.bodySmall)
                            }
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Switch(
                                    checked = config.pitchLock,
                                    enabled = preview == null && config.beatSync,
                                    onCheckedChange = { commitConfig(config.copy(pitchLock = it)) }
                                )
                                Text("Pitch Lock", style = MaterialTheme.typography.bodySmall)
                            }
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            FilterChip(
                                selected = config.bassSwap,
                                enabled = preview == null,
                                onClick = { commitConfig(config.copy(bassSwap = !config.bassSwap)) },
                                label = { Text("Bass Swap") }
                            )
                            FilterChip(
                                selected = config.filterSweep,
                                enabled = preview == null,
                                onClick = { commitConfig(config.copy(filterSweep = !config.filterSweep)) },
                                label = { Text("Filter") }
                            )
                            FilterChip(
                                selected = config.echoOut,
                                enabled = preview == null,
                                onClick = { commitConfig(config.copy(echoOut = !config.echoOut)) },
                                label = { Text("Echo Out") }
                            )
                        }

                        Spacer(Modifier.height(6.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(onClick = {
                                val playing = preview
                                if (playing != null) {
                                    playing.cancel()
                                } else {
                                    previewModeLabel = "edited"
                                    preview = scope.launch {
                                        try { vm.listenStudio(loaded, editedPlan, config) }
                                        catch (e: CancellationException) { throw e }
                                        catch (e: Exception) { error = e.message }
                                        finally { preview = null; previewModeLabel = null }
                                    }
                                }
                            }) {
                                Text(if (preview != null && previewModeLabel == "edited") "Dừng" else "Nghe bản chỉnh")
                            }
                            OutlinedButton(
                                enabled = preview == null || previewModeLabel == "auto",
                                onClick = {
                                    val playing = preview
                                    if (playing != null) {
                                        playing.cancel()
                                    } else {
                                        previewModeLabel = "auto"
                                        preview = scope.launch {
                                            try { vm.listenStudio(loaded, loaded.plan, null) }
                                            catch (e: CancellationException) { throw e }
                                            catch (e: Exception) { error = e.message }
                                            finally { preview = null; previewModeLabel = null }
                                        }
                                    }
                                }
                            ) {
                                Text(if (preview != null && previewModeLabel == "auto") "Dừng" else "So sánh A/B")
                            }
                        }

                        if (loaded.saved != null || loaded.savedConfig != null) {
                            TextButton(enabled = preview == null, onClick = { vm.saveStudio(loaded, null, null); dismiss() }) {
                                Text("Khôi phục AutoMix")
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = loaded != null && editedPlan != null && preview == null,
                    onClick = {
                        if (loaded != null && editedPlan != null) {
                            vm.saveStudio(loaded, editedPlan, config)
                        }
                        dismiss()
                    }
                ) { Text("Lưu") }
            },
            dismissButton = { TextButton(onClick = dismiss) { Text("Đóng") } }
        )
    }
}

@Composable
private fun StudioWaveformTimeline(
    analysis: BeatAnalysis,
    markerFraction: Float,
    sliceDurationMs: Float,
    baseColor: Color
) {
    val points = analysis.waveform
    val rhythm = analysis.rhythm
    val sliceMs = sliceDurationMs.coerceAtLeast(1000f)
    Canvas(Modifier.fillMaxWidth().height(54.dp)) {
        val middle = size.height / 2f
        val width = size.width / points.size.coerceAtLeast(1)
        points.forEachIndexed { i, amplitude ->
            val height = amplitude * (middle * 0.85f)
            val x = (i + 0.5f) * width
            drawLine(baseColor, Offset(x, middle - height), Offset(x, middle + height), width)
        }
        // Beatgrid ticks
        rhythm?.observedBeatsMs?.forEach { bMs ->
            val bx = (bMs / sliceMs).coerceIn(0f, 1f) * size.width
            drawLine(Color.White.copy(alpha = 0.28f), Offset(bx, size.height * 0.72f), Offset(bx, size.height), 1.dp.toPx())
        }
        // Downbeat bar markers
        rhythm?.downbeatsMs?.forEach { dbMs ->
            val dx = (dbMs / sliceMs).coerceIn(0f, 1f) * size.width
            drawLine(Color(0xFF80D8FF), Offset(dx, 0f), Offset(dx, size.height * 0.35f), 2.dp.toPx())
        }
        // Phrase section boundary markers
        rhythm?.sectionChangesMs?.forEach { pMs ->
            val px = (pMs / sliceMs).coerceIn(0f, 1f) * size.width
            drawLine(Color(0xFFFFD54F), Offset(px, 0f), Offset(px, size.height), 2.2.dp.toPx())
        }
        val markerX = markerFraction.coerceIn(0f, 1f) * size.width
        drawLine(Color.White, Offset(markerX, 0f), Offset(markerX, size.height), 2.5.dp.toPx())
    }
}

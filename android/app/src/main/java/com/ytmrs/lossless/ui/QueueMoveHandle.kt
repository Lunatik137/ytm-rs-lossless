package com.ytmrs.lossless.ui

import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.DragHandle
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

@Composable
internal fun QueueMoveHandle(index: Int, last: Int, revision: Any, move: (Int, Int) -> Unit) {
    val onMove by rememberUpdatedState(move)
    var target by remember(index, revision) { mutableIntStateOf(index) }
    Box(Modifier.size(48.dp).semantics {
        customActions = buildList {
            if (index > 0) add(CustomAccessibilityAction("Di chuyển lên") { onMove(index, index - 1); true })
            if (index < last) add(CustomAccessibilityAction("Di chuyển xuống") { onMove(index, index + 1); true })
        }
    }.pointerInput(index, last, revision) {
        val rowHeight = 64.dp.toPx()
        var offset = 0f
        detectDragGesturesAfterLongPress(onDragStart = { offset = 0f; target = index },
            onDragEnd = {
                if (index != target) onMove(index, target)
                target = index
            }, onDragCancel = { target = index }) { change, delta ->
            change.consume()
            offset += delta.y
            target = (index + (offset / rowHeight).roundToInt()).coerceIn(0, last)
        }
    }, contentAlignment = Alignment.Center) {
        if (target != index) Text((target + 1).toString())
        else Icon(Icons.Rounded.DragHandle, "Giữ và kéo để đổi thứ tự")
    }
}

package com.ytmrs.lossless.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.DragHandle
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

internal val QueueHandleSize = 48.dp

@Composable
internal fun QueueDragGrip(index: Int, last: Int, move: (Int, Int) -> Unit) {
    Box(
        Modifier.size(QueueHandleSize).semantics {
            contentDescription = "Kéo để đổi thứ tự"
            customActions = buildList {
                if (index > 0) add(CustomAccessibilityAction("Di chuyển lên") { move(index, index - 1); true })
                if (index < last) add(CustomAccessibilityAction("Di chuyển xuống") { move(index, index + 1); true })
            }
        },
        contentAlignment = Alignment.Center
    ) {
        Icon(Icons.Rounded.DragHandle, contentDescription = null, tint = Color.White, modifier = Modifier.size(22.dp))
    }
}

@Composable
internal fun QueueMoveHandle(
    index: Int,
    last: Int,
    revision: Any,
    move: (Int, Int) -> Unit,
    tint: Color = Color.White.copy(alpha = 0.72f)
) {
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
        if (target != index) {
            Box(
                modifier = Modifier
                    .size(28.dp)
                    .clip(CircleShape)
                    .background(Color.White.copy(alpha = 0.20f)),
                contentAlignment = Alignment.Center
            ) {
                Text(
                    text = (target + 1).toString(),
                    color = Color.White,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Bold
                )
            }
        } else {
            Icon(
                imageVector = Icons.Rounded.DragHandle,
                contentDescription = "Giữ và kéo để đổi thứ tự",
                tint = tint,
                modifier = Modifier.size(22.dp)
            )
        }
    }
}

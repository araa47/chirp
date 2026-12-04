package dev.chirp.android

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException

/** The selection belongs to this recording; each new recording starts in Transcribe. */
@Composable
internal fun RecordingModeControls(mode: CleanupMode, enabled: Boolean, choose: (CleanupMode) -> Unit, modifier: Modifier = Modifier) {
    val state = stringResource(mode.label)
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        FilterChip(selected = mode == CleanupMode.REWRITE, onClick = { choose(mode.toggled()) }, enabled = enabled,
            label = { Text(stringResource(R.string.cleanup_mode_rewrite)) }, modifier = Modifier.semantics { stateDescription = state })
    }
}

/** Touch starts immediately; holding and sliding upwards explicitly rewrites this recording. */
@Composable
internal fun Modifier.recordingPress(active: Boolean, enabled: Boolean, start: () -> Unit, stop: () -> Unit,
                                     rewrite: () -> Unit, cancel: () -> Unit): Modifier {
    val currentActive = rememberUpdatedState(active)
    val currentEnabled = rememberUpdatedState(enabled)
    val currentStart = rememberUpdatedState(start)
    val currentStop = rememberUpdatedState(stop)
    val currentRewrite = rememberUpdatedState(rewrite)
    val currentCancel = rememberUpdatedState(cancel)
    return pointerInput(Unit) {
        val threshold = 40.dp.toPx()
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            if (!currentEnabled.value) return@awaitEachGesture
            val wasActive = currentActive.value
            down.consume()
            if (!wasActive) currentStart.value()
            var rewritten = false
            var upAt = down.uptimeMillis
            try {
                do {
                    val event = awaitPointerEvent()
                    val change = event.changes.firstOrNull { it.id == down.id } ?: break
                    if (!rewritten && down.position.y - change.position.y >= threshold) {
                        rewritten = true; currentRewrite.value()
                    }
                    upAt = change.uptimeMillis
                    event.changes.forEach { it.consume() }
                } while (event.changes.any { it.id == down.id && it.pressed })
                if (wasActive || rewritten || upAt - down.uptimeMillis >= 300) currentStop.value()
            } catch (cancelled: CancellationException) {
                currentCancel.value()
                throw cancelled
            }
        }
    }
}

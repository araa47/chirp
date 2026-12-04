package dev.chirp.android.ui

import android.content.Context
import android.database.ContentObserver
import android.graphics.Canvas
import android.graphics.Paint
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.View
import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.chirp.android.VoiceLevel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Draws the same centered bars on Views and Compose. Silence is a low row of bars; reduced motion is one steady dot. */
private inline fun voiceBars(
    width: Float,
    height: Float,
    samples: List<Float>,
    animate: Boolean,
    draw: (left: Float, top: Float, right: Float, bottom: Float) -> Unit,
) {
    val count = VoiceLevel.BAR_COUNT
    val step = minOf(width / (count + 1), height / 3)
    val bar = step * .55f
    val x = width / 2
    val y = height / 2
    if (!animate) {
        val radius = minOf(height * .21f, width * .20f)
        draw(x - radius, y - radius, x + radius, y + radius)
        return
    }
    samples.forEachIndexed { index, value ->
        val center = x + (index - count / 2) * step
        val half = (bar + (height * .84f - bar) * value) / 2
        draw(center - bar / 2, y - half, center + bar / 2, y + half)
    }
}

private fun voiceMotion(context: Context) =
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) > 0f

private class VoiceMotionObserver(private val context: Context, private val update: (Boolean) -> Unit) :
    ContentObserver(Handler(Looper.getMainLooper())) {
    fun register() {
        context.contentResolver.registerContentObserver(Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE), false, this)
        onChange(false)
    }

    fun unregister() = context.contentResolver.unregisterContentObserver(this)

    override fun onChange(selfChange: Boolean) = update(voiceMotion(context))
}

@Composable
internal fun VoiceWaveform(
    level: VoiceLevel,
    modifier: Modifier = Modifier,
    color: Color = LocalChirpRoles.current.koiDecor,
) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val animate = remember(context) { mutableStateOf(voiceMotion(context)) }
    DisposableEffect(context) {
        val motion = VoiceMotionObserver(context) { animate.value = it }
        motion.register()
        onDispose { motion.unregister() }
    }
    val motionEnabled = animate.value
    val samples = remember(level, motionEnabled) { mutableStateOf<List<Float>?>(null) }
    LaunchedEffect(level, lifecycle, motionEnabled) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            try { level.observe(motionEnabled) { samples.value = it } }
            finally { samples.value = null }
        }
    }
    Canvas(modifier) {
        val history = samples.value ?: return@Canvas
        voiceBars(size.width, size.height, history, motionEnabled) { left, top, right, bottom ->
            val radius = (right - left) / 2
            drawRoundRect(color, Offset(left, top), Size(right - left, bottom - top), CornerRadius(radius))
        }
    }
}

internal class VoiceWaveformView(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private var samples: List<Float>? = null
    private var animate = voiceMotion(context)
    private var observing: Job? = null
    private val motion = VoiceMotionObserver(context) {
        if (animate != it) { animate = it; observeVisibleLevel() }
    }

    var source: VoiceLevel? = null
        set(value) {
            if (field === value) return
            field = value
            observeVisibleLevel()
        }

    var color: Int
        get() = paint.color
        set(value) { if (paint.color != value) { paint.color = value; invalidate() } }

    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        motion.register()
        observeVisibleLevel()
    }

    override fun onDetachedFromWindow() {
        motion.unregister()
        observing?.cancel()
        observing = null
        samples = null
        super.onDetachedFromWindow()
    }

    override fun onVisibilityAggregated(isVisible: Boolean) {
        super.onVisibilityAggregated(isVisible)
        observeVisibleLevel()
    }

    private fun observeVisibleLevel() {
        observing?.cancel()
        observing = null
        setSamples(null)
        val level = source ?: return
        if (isAttachedToWindow && isShown && windowVisibility == VISIBLE) {
            observing = CoroutineScope(Dispatchers.Main.immediate).launch { level.observe(animate, ::setSamples) }
        }
    }

    private fun setSamples(value: List<Float>?) {
        if (samples == value) return
        samples = value
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val history = samples ?: return
        voiceBars(width.toFloat(), height.toFloat(), history, animate) { left, top, right, bottom ->
            val radius = (right - left) / 2
            canvas.drawRoundRect(left, top, right, bottom, radius, radius, paint)
        }
    }
}

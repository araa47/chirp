package dev.chirp.android

import android.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.core.graphics.ColorUtils
import dev.chirp.android.ui.chirpRoles

/** A row fill with the text colour that reads on it (≥ 4.5:1) and the accent that draws on it (≥ 3:1). */
internal data class StripTint(val fill: Int, val text: Int, val accent: Int)

/** What the strip row is showing; drives tint, leading icon and which controls appear. */
internal enum class StripKind { IDLE, CONNECTING, LISTENING, FINISHING, POLISHING, SUCCESS, NOTICE, ERROR }

/**
 * The state colour model: every tint is derived from the keyboard's own background, ink and accent,
 * so it follows the Gboard-like, Samsung-like and HeliBoard looks. Idle has no tint (HeliBoard's row shows through).
 */
internal data class StripTints(val listening: StripTint, val success: StripTint, val error: StripTint, val warning: StripTint, val solidError: StripTint) {
    fun of(kind: StripKind): StripTint? = when (kind) {
        StripKind.CONNECTING, StripKind.LISTENING, StripKind.FINISHING, StripKind.POLISHING -> listening
        StripKind.SUCCESS -> success
        StripKind.ERROR -> error
        StripKind.IDLE, StripKind.NOTICE -> null
    }

    companion object {
        const val TEXT = 4.5
        const val GRAPHIC = 3.0
        fun derive(background: Int, ink: Int, accent: Int): StripTints {
            val base = background or 0xFF000000.toInt()
            val dark = ColorUtils.calculateLuminance(base) < .5
            val inkColor = ink or 0xFF000000.toInt()
            val listening = tint(base, accent, .20f, inkColor, accent)
            val success = tint(base, inkColor, .10f, inkColor, accent)
            // Error and warning hues are the fixed `record` and `warnInk` roles, whatever keyboard look the row sits on.
            val roles = chirpRoles(dark)
            val errorHue = roles.record.toArgb(); val warningHue = roles.warnInk.toArgb()
            val error = tint(base, errorHue, if (dark) .22f else .16f, inkColor, errorHue)
            val warning = tint(base, warningHue, if (dark) .22f else .16f, inkColor, warningHue)
            // Debug retention: a strong banner that keeps the one palette error colour, text picked for contrast.
            val solid = errorHue or 0xFF000000.toInt()
            return StripTints(listening, success, error, warning, StripTint(solid, readableOn(solid, inkColor), solid))
        }

        private fun tint(base: Int, hue: Int, amount: Float, ink: Int, graphic: Int): StripTint {
            val fill = ColorUtils.blendARGB(base, hue or 0xFF000000.toInt(), amount)
            return StripTint(fill, readableOn(fill, ink), readableOn(fill, graphic, GRAPHIC))
        }

        /** [preferred] if it reads on [fill], else the nearest of black or white that does. */
        fun readableOn(fill: Int, preferred: Int, ratio: Double = TEXT): Int {
            val opaque = preferred or 0xFF000000.toInt()
            if (ColorUtils.calculateContrast(opaque, fill) >= ratio) return opaque
            // Whichever pole contrasts more (a mid-luminance fill such as the dark record red wants black, though it is under 0.5).
            val target = if (ColorUtils.calculateContrast(Color.BLACK, fill) >= ColorUtils.calculateContrast(Color.WHITE, fill)) Color.BLACK else Color.WHITE
            var result = opaque
            for (step in 1..10) {
                result = ColorUtils.blendARGB(opaque, target, step / 10f)
                if (ColorUtils.calculateContrast(result, fill) >= ratio) break
            }
            return result
        }
    }
}

/** m:ss, hours folded into minutes (a dictation never runs that long). */
internal fun elapsedLabel(millis: Long): String {
    val seconds = (millis / 1000).coerceAtLeast(0)
    return "${seconds / 60}:${(seconds % 60).toString().padStart(2, '0')}"
}

/** Spoken form of the timer, e.g. "1 minute 5 seconds". */
internal fun elapsedSpoken(resources: android.content.res.Resources, millis: Long): String {
    val seconds = (millis / 1000).coerceAtLeast(0)
    fun unit(count: Long, plural: Int) = resources.getQuantityString(plural, count.toInt(), count.toInt())
    return when {
        seconds < 60 -> unit(seconds, R.plurals.elapsed_seconds)
        seconds % 60 == 0L -> unit(seconds / 60, R.plurals.elapsed_minutes)
        else -> resources.getString(R.string.elapsed_minutes_seconds, unit(seconds / 60, R.plurals.elapsed_minutes), unit(seconds % 60, R.plurals.elapsed_seconds))
    }
}

internal fun actionSeconds(deadline: Long, now: Long): Int = ((deadline - now + 999) / 1000).toInt().coerceAtLeast(0)

/** Text ticks silently; the stable accessible name announces the offer once. */
internal class ActionCountdown(private val button: android.widget.TextView, private val label: String,
                               private val now: () -> Long = android.os.SystemClock::elapsedRealtime) {
    private var until: Long? = null
    private val handler = android.os.Handler(android.os.Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            val left = until?.let { actionSeconds(it, now()) } ?: return
            button.text = button.resources.getString(R.string.action_countdown, label, left)
            if (left > 0) handler.postDelayed(this, 200)
        }
    }
    init {
        button.fontFeatureSettings = "tnum"
        button.accessibilityLiveRegion = android.view.View.ACCESSIBILITY_LIVE_REGION_NONE
        button.addOnAttachStateChangeListener(object : android.view.View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: android.view.View) { handler.removeCallbacks(tick); if (until != null) tick.run() }
            override fun onViewDetachedFromWindow(v: android.view.View) { handler.removeCallbacks(tick) }
        })
    }
    fun show(available: Boolean, deadline: Long? = null) {
        if (!available) {
            until = null; handler.removeCallbacks(tick); button.text = label; button.contentDescription = label
            return
        }
        val next = deadline ?: until ?: (now() + 5000)
        if (next == until) return
        until = next
        val seconds = actionSeconds(next, now())
        button.contentDescription = button.resources.getQuantityString(R.plurals.action_available, seconds, label, seconds)
        if (button.isAttachedToWindow) button.announceForAccessibility(button.contentDescription)
        handler.removeCallbacks(tick); tick.run()
    }
}

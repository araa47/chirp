package dev.chirp.android

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlin.math.log10

/** Display levels for one microphone, independent of the audio sent to recognition and silence detection. */
internal class VoiceLevel {
    private val samples = MutableStateFlow<List<Float>?>(null)
    private var current: Session? = null
    private var animatedObservers = 0
    private var envelope = 0f

    var suspended = false
        @Synchronized get
        @Synchronized set(value) {
            if (field == value) return
            field = value
            clearHistory()
        }

    /** Each capture gets its own receiver, so a late frame or completion cannot affect the next capture. */
    inner class Session {
        private var closed = false

        fun start() = synchronized(this@VoiceLevel) {
            if (!closed) {
                current = this
                clearHistory()
            }
        }

        fun sample(value: Double) = synchronized(this@VoiceLevel) {
            if (current !== this || suspended || animatedObservers == 0 || !value.isFinite()) return
            val target = value.toFloat().coerceIn(0f, 1f)
            envelope = maxOf(target, envelope * 0.72f).takeIf { it >= 0.02f } ?: 0f
            val history = samples.value ?: return
            if (envelope != 0f || history != BASELINE) samples.value = history.drop(1) + envelope
        }

        fun end() = synchronized(this@VoiceLevel) {
            closed = true
            if (current === this) {
                current = null
                clearHistory()
            }
        }
    }

    private fun clearHistory() {
        envelope = 0f
        samples.value = if (current == null) null else BASELINE
    }

    fun wrapCapture(
        done: (DictationStatus?) -> Unit,
        create: ((Double) -> Unit, (DictationStatus?) -> Unit) -> Capture,
    ): Capture {
        val session = Session()
        val capture = create(session::sample) { error -> session.end(); done(error) }
        return object : Capture by capture {
            override fun start() {
                session.start()
                try {
                    capture.start()
                } catch (error: RuntimeException) {
                    session.end()
                    throw error
                }
            }

            override fun stop() {
                session.end()
                capture.stop()
            }
        }
    }

    /** A reduced-motion observer receives only capture start/end and draws a steady mark. */
    suspend fun observe(animate: Boolean, draw: (List<Float>?) -> Unit) {
        if (animate) synchronized(this) { animatedObservers++ }
        try {
            samples.map { if (animate || it == null) it else BASELINE }.distinctUntilChanged().collect { draw(it) }
        } finally {
            if (animate) synchronized(this) {
                if (--animatedObservers == 0) clearHistory()
            }
        }
    }

    companion object {
        const val FRAME_MS = 40L
        const val BAR_COUNT = 5
        private val BASELINE = List(BAR_COUNT) { 0f }

        // PCM conversations are typically well below full scale. Below −60 dBFS, show silence.
        fun fromPcm(rms: Double): Double = if (rms > 0.0) ((20 * log10(rms) + 60) / 38).coerceIn(0.0, 1.0) else 0.0

        // Android's speech service reports its own dB value, not a fraction of PCM full scale.
        fun fromRecognizer(db: Float): Double = ((db + 2.0) / 12).coerceIn(0.0, 1.0)
    }
}

/** The phone recognizer's callbacks need not arrive on PCM frame boundaries. */
internal class RecognizerLevelCadence {
    private var last: Long? = null

    fun sample(db: Float, now: Long): Double? {
        if (!db.isFinite() || last?.let { now - it < VoiceLevel.FRAME_MS } == true) return null
        last = now
        return VoiceLevel.fromRecognizer(db)
    }
}

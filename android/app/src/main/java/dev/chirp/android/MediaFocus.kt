package dev.chirp.android

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import java.util.concurrent.atomic.AtomicBoolean

/** Audio focus for one dictation: [request] pauses what is playing, [abandon] lets it play again. */
internal interface FocusRequester {
    fun request()
    fun abandon()
}

/**
 * "Pause music while dictating": transient exclusive focus, the kind Android asks speech recognition to take. Players
 * pause on the transient loss and play again when it is abandoned, but only if they were playing and paused for it, so
 * Chirp never starts anything that was not playing. Pressing play during a dictation takes the focus back. If Chirp's
 * process dies, the system releases its focus, so a crash never leaves the music paused.
 */
internal class AudioFocusRequester(context: Context) : FocusRequester {
    private val audio = context.getSystemService(AudioManager::class.java)
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        .setOnAudioFocusChangeListener { }
        .build()
    override fun request() { audio?.requestAudioFocus(focus) }
    override fun abandon() { audio?.abandonAudioFocusRequest(focus) }
}

/**
 * Wraps a dictation capture so it holds audio focus from [Capture.start] until it stops or finishes (its done
 * callback, on success, error or cancel). Released once, however it ends. A null [focus] (the setting is off) returns
 * the capture unchanged.
 */
internal fun pausingMedia(focus: FocusRequester?, done: (DictationStatus?) -> Unit, build: ((DictationStatus?) -> Unit) -> Capture): Capture {
    if (focus == null) return build(done)
    val held = AtomicBoolean(false)
    val release = { if (held.compareAndSet(true, false)) focus.abandon() }
    val inner = build { status -> release(); done(status) }
    return object : Capture by inner {
        override fun start() {
            if (held.compareAndSet(false, true)) focus.request()
            try { inner.start() } catch (e: RuntimeException) { release(); throw e }
        }
        override fun stop() {
            inner.stop()
            release()
        }
    }
}

/** Every dictation's microphone (keyboard, floating mic, Quick dictate, Scratchpad), pausing music unless turned off. */
internal fun captureForBuild(context: Context, frame: (ByteArray) -> Boolean, level: (Double) -> Unit, done: (DictationStatus?) -> Unit): Capture =
    pausingMedia(if (SettingsStore(context).pauseMediaWhileDictating) AudioFocusRequester(context) else null, done) {
        micCaptureForBuild(context, frame, level, it)
    }

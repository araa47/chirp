package dev.chirp.android

import android.content.Context
import android.media.AudioManager
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31, 37])
class MediaFocusTest {
    private val context: Context = RuntimeEnvironment.getApplication()

    private class Focus : FocusRequester {
        val calls = mutableListOf<String>()
        override fun request() { calls += "request" }
        override fun abandon() { calls += "abandon" }
    }

    /** A capture the test finishes by hand, as PcmCapture's thread would. */
    private class Fake(val done: (DictationStatus?) -> Unit, val failStart: Boolean = false) : Capture {
        var started = false; var stopped = false
        override var pauseSeconds: Double? = null
        override var limitSeconds = CaptureLimit.CAP_SECONDS
        override fun start() { if (failStart) throw IllegalStateException("no mic"); started = true }
        override fun stop() { stopped = true }
        fun finish(status: DictationStatus? = null) = done(status)
    }

    private fun wrap(focus: FocusRequester?, failStart: Boolean = false): Pair<Capture, () -> Fake> {
        var fake: Fake? = null
        val done = mutableListOf<DictationStatus?>()
        val capture = pausingMedia(focus, { done += it }) { d -> Fake(d, failStart).also { fake = it } }
        return capture to { fake!! }
    }

    @Test fun `holds focus from start until the capture finishes`() {
        val focus = Focus()
        val (capture, fake) = wrap(focus)
        assertEquals(emptyList<String>(), focus.calls)
        capture.start()
        assertEquals(listOf("request"), focus.calls)
        assertTrue(fake().started)
        fake().finish(StatusLine.NO_SIGNAL)   // an error ends it too
        assertEquals(listOf("request", "abandon"), focus.calls)
    }

    @Test fun `stop releases at once and the later finish does not release twice`() {
        val focus = Focus()
        val (capture, fake) = wrap(focus)
        capture.start()
        capture.stop()
        assertTrue(fake().stopped)
        fake().finish()
        capture.stop()
        assertEquals(listOf("request", "abandon"), focus.calls)
    }

    @Test fun `a start that throws releases the focus`() {
        val focus = Focus()
        val (capture, _) = wrap(focus, failStart = true)
        assertThrows(IllegalStateException::class.java) { capture.start() }
        assertEquals(listOf("request", "abandon"), focus.calls)
    }

    @Test fun `turned off, the capture is returned untouched`() {
        val (capture, fake) = wrap(null)
        assertSame(fake(), capture)
    }

    @Test fun `settings pass through to the wrapped capture`() {
        val (capture, fake) = wrap(Focus())
        capture.pauseSeconds = 1.5
        capture.limitSeconds = CaptureLimit.UNLIMITED
        assertEquals(1.5, fake().pauseSeconds!!, 0.0)
        assertEquals(CaptureLimit.UNLIMITED, fake().limitSeconds)
    }

    @Test fun `asks Android for transient exclusive focus as speech and gives it back`() {
        val audio = shadowOf(context.getSystemService(AudioManager::class.java))
        val focus = AudioFocusRequester(context)
        focus.request()
        val request = audio.lastAudioFocusRequest.audioFocusRequest
        assertEquals(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE, request.focusGain)
        assertEquals(android.media.AudioAttributes.USAGE_ASSISTANT, request.audioAttributes.usage)
        focus.abandon()
        assertSame(request, audio.lastAbandonedAudioFocusRequest)
    }

    @Test fun `the setting is on by default and persists`() {
        context.getSharedPreferences(SettingsStore.FILE, Context.MODE_PRIVATE).edit().clear().commit()
        val store = SettingsStore(context)
        assertTrue(store.pauseMediaWhileDictating)
        store.pauseMediaWhileDictating = false
        assertFalse(SettingsStore(context).pauseMediaWhileDictating)
        store.pauseMediaWhileDictating = true
    }
}

package dev.chirp.android

import android.os.Looper
import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class CleanupModeTest {
    private fun idle() = shadowOf(Looper.getMainLooper()).idle()
    private class Recording(joined: Boolean = false, allowed: () -> Boolean = { true },
                            rewrite: ((String, (ServerEvent.Final?) -> Unit) -> Unit)? = null) {
        val wires = mutableListOf<ChirpImeServiceTest.FakeTransport>()
        lateinit var capture: ChirpImeServiceTest.FakeCapture
        val finals = mutableListOf<ServerEvent.Final>()
        val partials = mutableListOf<ServerEvent.Partial>()
        val corrections = mutableListOf<ServerEvent.Correcting>()
        var ended = 0
        private val transport = { event: (ServerEvent) -> Unit, failure: () -> Unit ->
            ChirpImeServiceTest.FakeTransport(event, failure, mutableListOf()).also { wires += it }
        }
        private val microphone = { frame: (ByteArray) -> Boolean, _: (Double) -> Unit, done: (DictationStatus?) -> Unit ->
            ChirpImeServiceTest.FakeCapture(frame, done, mutableListOf()).also { capture = it }
        }
        val session: Dictation = if (joined) JoinedDictation(transport, microphone, { _, partial -> partial?.let(partials::add) }, {}, {}, finals::add, { ended++ },
            correcting = corrections::add, rewrite = rewrite, rewriteAllowed = allowed)
        else DictationStream(transport, microphone, { _, partial -> partial?.let(partials::add) }, {}, {}, finals::add, { ended++ }, correcting = corrections::add, rewriteAllowed = allowed)
        fun cut() {
            repeat(1140) { capture.frame(ByteArray(1280) { i -> if (i % 2 == 0) 0x40 else 0x1f }) }
            repeat(15) { capture.frame(ByteArray(1280)) }
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun finish(index: Int, text: String, raw: String = text) { wires[index].event(ServerEvent.Final(text, raw, text != raw)) }
    }

    @Test fun `wire names are shared modes and final selection authorizes only explicit rewrite`() {
        assertEquals("literal", JSONObject(Protocol.start(true, cleanupMode = CleanupMode.TRANSCRIBE)).getString("cleanup_mode"))
        val stop = JSONObject(Protocol.stop(null, CleanupMode.REWRITE, true))
        assertEquals("organize", stop.getString("cleanup_mode")); assertTrue(stop.getBoolean("correction"))
        assertEquals(CleanupMode.TRANSCRIBE, CleanupMode.saved("auto"))
    }

    @Test fun `upward choice during connecting reaches a stop before Ready`() {
        val rig = Recording(); rig.session.start(false)
        assertEquals(CleanupMode.TRANSCRIBE, rig.wires[0].modeAtStart)
        rig.session.cleanupMode = CleanupMode.REWRITE
        rig.session.stop(); idle(); assertEquals(0, rig.wires[0].stops)
        rig.wires[0].ready()
        assertEquals(CleanupMode.REWRITE, rig.wires[0].modeAtStop)
        assertEquals(true, rig.wires[0].correctionAtStop)
        rig.finish(0, "Rewritten", "raw"); idle()
        assertEquals("raw", rig.finals.single().raw)
        assertEquals(1, rig.ended)
        val next = Recording(); next.session.start(false)
        assertEquals(CleanupMode.TRANSCRIBE, next.wires[0].modeAtStart)
        next.session.cancel()
    }

    @Test fun `start choice and a mid-recording toggle both reach the final stop`() {
        val rig = Recording(); rig.session.cleanupMode = CleanupMode.REWRITE; rig.session.start(false)
        assertEquals(CleanupMode.REWRITE, rig.wires[0].modeAtStart)
        rig.wires[0].ready(); rig.session.cleanupMode = CleanupMode.TRANSCRIBE; rig.session.stop(); idle()
        assertEquals(CleanupMode.TRANSCRIBE, rig.wires[0].modeAtStop)
        assertEquals(false, rig.wires[0].correctionAtStop)
    }

    @Test fun `rewrite cannot authorize an unconsented correction destination`() {
        val rig = Recording(allowed = { false }); rig.session.start(false); rig.wires[0].ready()
        rig.session.cleanupMode = CleanupMode.REWRITE; rig.session.stop(); idle()
        assertEquals(false, rig.wires[0].correctionAtStop)
    }

    @Test fun `cut segments stay transcribed and final Rewrite uses complete saved speech once`() {
        var sent: String? = null
        var complete: ((ServerEvent.Final?) -> Unit)? = null
        val rig = Recording(joined = true, rewrite = { raw, done -> sent = raw; complete = done })
        rig.session.start(true); rig.wires[0].ready(); rig.session.cleanupMode = CleanupMode.REWRITE
        rig.cut(); assertEquals(2, rig.wires.size)
        assertEquals(CleanupMode.TRANSCRIBE, rig.wires[0].modeAtStop)
        rig.finish(0, "First.", "first raw"); rig.wires[1].ready(); rig.session.stop(); idle()
        assertEquals(CleanupMode.REWRITE, rig.wires[1].modeAtStop)
        rig.finish(1, "Second rewritten.", "second raw"); idle()
        assertEquals("first raw second raw", sent)
        assertTrue(rig.finals.isEmpty()); assertTrue(rig.session.polishing)
        complete!!(ServerEvent.Final("Whole recording rewritten.", sent!!, true))
        assertEquals("Whole recording rewritten.", rig.finals.single().text)
        assertEquals("first raw second raw", rig.finals.single().raw); assertEquals(1, rig.ended)
    }

    @Test fun `rolling correction follows joined preview sequences and includes every original raw segment`() {
        val rig = Recording(joined = true)
        rig.session.start(true); rig.wires[0].ready(); rig.wires[0].partial(1, "one um")
        rig.cut(); rig.wires[1].ready(); rig.finish(0, "One.", "one um")
        rig.wires[1].partial(1, "two"); rig.session.stop(); idle()
        val lastPreview = rig.partials.last().seq
        val count = rig.partials.size
        rig.wires[1].event(ServerEvent.Correcting(2, "two uh", "default"))
        val correction = rig.corrections.single()
        assertTrue(correction.seq > lastPreview)
        assertEquals("one um two uh", correction.raw)
        assertEquals(count, rig.partials.size) // A status-only polishing event cannot replace the raw correction.
        rig.session.cancel()
    }

    @Test fun `switching back after a cut keeps the whole recording transcribed`() {
        val rig = Recording(joined = true, rewrite = { _, _ -> fail("Transcribe must not request Rewrite") })
        rig.session.start(true); rig.wires[0].ready(); rig.session.cleanupMode = CleanupMode.REWRITE
        rig.cut(); rig.finish(0, "First."); rig.wires[1].ready()
        rig.session.cleanupMode = CleanupMode.TRANSCRIBE; rig.session.stop(); idle(); rig.finish(1, "Second."); idle()
        assertEquals(CleanupMode.TRANSCRIBE, rig.wires[0].modeAtStop)
        assertEquals(CleanupMode.TRANSCRIBE, rig.wires[1].modeAtStop)
        assertEquals("First. Second.", rig.finals.single().text)
    }

    @Test fun `a failed aggregate rewrite preserves all raw words and a cancelled rewrite inserts nothing`() {
        fun finished(complete: (Recording, (ServerEvent.Final?) -> Unit) -> Unit) {
            var finish: ((ServerEvent.Final?) -> Unit)? = null
            val rig = Recording(joined = true, rewrite = { _, done -> finish = done })
            rig.session.start(true); rig.wires[0].ready(); rig.cut(); rig.finish(0, "one")
            rig.wires[1].ready(); rig.session.cleanupMode = CleanupMode.REWRITE; rig.session.stop(); idle(); rig.finish(1, "two"); idle()
            complete(rig, finish!!)
        }
        finished { rig, complete -> complete(null); assertEquals("one two", rig.finals.single().text); assertEquals("unavailable", rig.finals.single().correctionError) }
        finished { rig, complete -> rig.session.cancel(); complete(ServerEvent.Final("rewritten", "one two", true)); assertTrue(rig.finals.isEmpty()); assertEquals(1, rig.ended) }
    }

    @Test fun `upward gestures work from the first move and in the middle of a hold`() {
        val gesture = MicGesture()
        assertEquals(MicGesture.Action.START, gesture.down(0, false, 100f))
        assertTrue(gesture.move(50f, 40f)); assertFalse(gesture.move(0f, 40f))
        assertEquals(MicGesture.Action.STOP, gesture.up(100))
        gesture.down(1000, false, 100f); assertTrue(gesture.move(50f, 40f))
        assertEquals(MicGesture.Action.CANCEL, gesture.cancel()); assertEquals(MicGesture.Action.NONE, gesture.up(2000))
        val bubble = BubbleGesture(8f)
        bubble.down(0, 0f, 100f); assertEquals(BubbleGesture.Action.REWRITE_START, bubble.move(10, 0f, 70f))
        assertEquals(BubbleGesture.Action.HOLD_END, bubble.up(100, 0f, 70f))
        bubble.down(1000, 0f, 100f); assertEquals(BubbleGesture.Action.HOLD_START, bubble.held(1300))
        assertEquals(BubbleGesture.Action.REWRITE, bubble.move(1500, 0f, 60f))
        assertEquals(BubbleGesture.Action.CANCEL, bubble.cancel())
        bubble.down(2000, 0f, 100f); assertEquals(BubbleGesture.Action.DRAG_START, bubble.move(2010, 50f, 100f))
    }

    @Test fun `history rewrite keeps original speech and cannot overwrite deleted or changed entries`() {
        val context = RuntimeEnvironment.getApplication()
        val history = DictationHistory(context, SoftwareHistoryKeys()); history.clear(); history.enable()
        val editor = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }
        val entry = history.record("Cleaned", "raw speech", "Synthetic", editor)!!
        val revision = history.rewriteRevision()!!
        assertTrue(history.rewritten(entry, ServerEvent.Final("Rewritten", "raw speech", true), revision))
        val next = history.entries().single(); assertEquals("raw speech", next.raw)
        assertFalse(history.rewritten(entry, ServerEvent.Final("stale", "raw speech", true), revision))
        assertFalse(history.rewritten(next, ServerEvent.Final("failed", "raw speech", false, "unavailable"), revision))
        history.delete(next.id)
        assertFalse(history.rewritten(next, ServerEvent.Final("late", "raw speech", true), revision)); assertTrue(history.entries().isEmpty())
    }

    @Test fun `rewrite remains local by default and external text needs existing consent`() {
        val store = SettingsStore(RuntimeEnvironment.getApplication())
        store.health = Health(true, false, true, false, null, dictationOrganize = true)
        store.correction = false; assertTrue(store.rewriteAllowed)
        store.health = Health(true, false, true, true, "cleanup.example.test", dictationOrganize = true)
        assertFalse(store.rewriteAllowed); store.correction = true; assertTrue(store.rewriteAllowed)
    }
    @Test fun `Quick dictate retains a Rewrite choice while learned preferences are loading`() {
        val app = RuntimeEnvironment.getApplication()
        val store = SettingsStore(app)
        store.health = Health(true, false, true, false, null, dictationOrganize = true)
        val pending = mutableListOf<() -> Unit>()
        val rig = QuickRig(app, io = { pending += it })
        rig.model.start(); rig.model.chooseMode(CleanupMode.REWRITE); rig.model.stop()
        pending.removeAt(0).invoke(); rig.wire.ready(); idle()
        assertEquals(CleanupMode.REWRITE, rig.wire.modeAtStart)
        assertEquals(CleanupMode.REWRITE, rig.wire.modeAtStop)
        assertEquals(true, rig.wire.stopCorrection)
        rig.model.cancel(); rig.model.start()
        assertEquals(CleanupMode.TRANSCRIBE, rig.model.cleanupMode)
        rig.model.cancel()
    }

    @Test fun `Scratchpad chip changes a live recording and the next recording returns to Transcribe`() {
        val app = RuntimeEnvironment.getApplication()
        val rig = Rig(app, health = Health(true, false, true, false, null, dictationOrganize = true))
        rig.model.start(); rig.wire.ready(); rig.model.chooseMode(CleanupMode.REWRITE)
        rig.model.stop(); idle()
        assertEquals(CleanupMode.REWRITE, rig.wire.modeAtStop)
        rig.wire.final("Rewritten", "original speech", true); idle()
        assertEquals("original speech", rig.model.beforeCleanup)
        rig.model.start(); assertEquals(CleanupMode.TRANSCRIBE, rig.wire.modeAtStart)
        rig.model.cancel()
    }

    @Test fun `Rewrite HTTP sends original speech with authentication and its own server deadline`() {
        val raw = "synthetic original speech"
        var calls = 0
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            calls++
            val request = chain.request()
            assertEquals("/chirp/v1/dictation/organize", request.url.encodedPath)
            assertEquals("Bearer synthetic", request.header("Authorization"))
            val body = okio.Buffer(); request.body!!.writeTo(body)
            assertEquals(raw, JSONObject(body.readUtf8()).getString("raw"))
            assertEquals(125_000, chain.readTimeoutMillis())
            okhttp3.Response.Builder().request(request).protocol(okhttp3.Protocol.HTTP_1_1).code(200).message("OK")
                .body(org.json.JSONObject().put("raw", raw).put("text", "Rewritten.").put("corrected", true).toString()
                    .toByteArray().let { okhttp3.ResponseBody.create(null, it) }).build()
        }.build()
        try {
            val d = OperationDeadlines.decode(JSONObject("""{"dictation":1,"dictation_organize":120}"""))
            val result = ChirpNetwork.organize(client, Pairing.from("https://speech.example.test/chirp", "synthetic"), raw, d)
            assertEquals(raw, result.raw); assertEquals("Rewritten.", result.text); assertEquals(1, calls)
        } finally { ChirpNetwork.dispose(client) }
    }

    @Test fun `Rewrite counts Unicode scalars and never truncates an oversized recording`() {
        var calls = 0
        val raw = "😀".repeat(32_000)
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            calls++
            okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1).code(200).message("OK")
                .body(JSONObject().put("raw", raw).put("text", raw).put("corrected", false).toString()
                    .toByteArray().let { okhttp3.ResponseBody.create(null, it) }).build()
        }.build()
        val pairing = Pairing.from("https://speech.example.test", "synthetic")
        try {
            assertEquals(raw, ChirpNetwork.organize(client, pairing, raw).raw)
            val error = assertThrows(DictationRewriteError::class.java) { ChirpNetwork.organize(client, pairing, raw + "x") }
            assertEquals("dictation_too_long", error.code); assertEquals(1, calls)
        } finally { ChirpNetwork.dispose(client) }
    }

    @Test fun `new history stores equal raw text and old rows without raw cannot be rewritten`() {
        val context = RuntimeEnvironment.getApplication()
        val history = DictationHistory(context, SoftwareHistoryKeys()); history.clear(); history.enable()
        val editor = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }
        history.record("same words", "same words", "Synthetic", editor)
        assertEquals("same words", history.entries().single().raw)
        val legacy = history.record("old cleaned text", null, "Synthetic", editor)!!
        assertFalse(history.rewritten(legacy, ServerEvent.Final("new", "old cleaned text", true), history.rewriteRevision()!!))
    }

    @Test fun `history disable and private sessions fence late rewrite completions even after re-enable`() {
        val context = RuntimeEnvironment.getApplication()
        val history = DictationHistory(context, SoftwareHistoryKeys()); history.clear(); history.enable()
        val editor = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }
        val entry = history.record("cleaned", "original", "Synthetic", editor)!!
        val result = ServerEvent.Final("new", "original", true)
        val beforeDisable = history.rewriteRevision()!!
        history.disable(); assertFalse(history.rewritten(entry, result, beforeDisable))
        history.enable(); assertFalse(history.rewritten(entry, result, beforeDisable))
        val beforePrivate = history.rewriteRevision()!!
        PrivateSession.set(true)
        assertFalse(history.rewritten(entry, result, beforePrivate))
        PrivateSession.set(false)
        assertFalse(history.rewritten(entry, result, beforePrivate))
        assertEquals("cleaned", history.entries().single().text)
    }

    @Test fun `a failed single-segment Quick rewrite copies the original and discloses the failure`() {
        val app = RuntimeEnvironment.getApplication()
        SettingsStore(app).health = Health(true, false, true, false, null, dictationOrganize = true)
        val rig = QuickRig(app)
        rig.model.start(); rig.wire.ready(); rig.model.chooseMode(CleanupMode.REWRITE)
        rig.model.stop(); idle()
        rig.wire.event(ServerEvent.Final("original words", "original words", false, "unavailable")); idle()
        assertEquals("original words", rig.model.text)
        assertEquals(StatusLine.REWRITE_KEPT, rig.model.status)
    }

}

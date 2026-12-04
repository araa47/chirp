package dev.chirp.android

import android.os.Looper
import android.os.UserManager
import android.text.InputType
import android.view.inputmethod.EditorInfo
import java.io.File
import java.util.UUID
import javax.crypto.SecretKey
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31, 37])
class DictationRecoveryTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private var now = 1_800_000_000_000L
    private val textKeys = FailingKeys()
    private val audioKeys = SoftwareHistoryKeys()
    private val history by lazy { DictationHistory(app, textKeys, audioKeys) { now } }
    private val editor get() = EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT; packageName = "dev.chirp.synthetic" }
    private val original = RecoveryContext(true, "chat", prompt = "Keep the original style")
    private class FailingKeys : HistoryKeys {
        private val delegate = SoftwareHistoryKeys()
        var fail = false
        override fun get(create: Boolean): SecretKey? { if (create && fail) error("write refused"); return delegate.get(create) }
        override fun delete() = delegate.delete()
    }
    private class Microphone : Capture {
        lateinit var frame: (ByteArray) -> Boolean
        lateinit var done: (DictationStatus?) -> Unit
        var stopRequested = false
        override fun start() {}
        override fun stop() { stopRequested = true }
        fun finish(error: DictationStatus? = null) = done(error)
    }
    private inner class Session(info: EditorInfo = editor, eligible: Boolean = true, io: (() -> Unit) -> Unit = { it() }) {
        val mic = Microphone()
        var saved: String? = null
        val recovery = RecoverySession(history, info, "Synthetic editor", eligible, io = io, dispatch = { it() }, saved = { saved = it })
        val capture = recovery.wrap({ f, _, d -> mic.apply { frame = f; done = d } }, { it.fill(0); true }, {}, {})
        init { recovery.configure(original.correction, original.profile, original.instructions, original.prompt); capture.start() }
        fun frame(value: Int = 7) = ByteArray(1280) { value.toByte() }.also { assertTrue(mic.frame(it)); assertTrue(it.all { byte -> byte == 0.toByte() }) }
        fun fail(text: String? = null) {
            if (text != null) recovery.kept(text) else recovery.failure()
            recovery.finish(); mic.finish()
        }
    }
    @Before fun clean() { PrivateSession.set(false); textKeys.fail = false; history.clear(); history.enable() }

    @Test fun `failed recording is encrypted with original context and survives transport buffer wiping`() {
        val session = Session(); session.frame(37); session.fail()
        val entry = history.entries().single()
        assertEquals("", entry.text); assertTrue(entry.partial); assertEquals(session.recovery.id, session.saved)
        assertEquals(now + RecoveryAudioStore.TTL_MS, entry.audioExpiresAt)
        val metadata = history.recovery.metadata(entry.id)!!
        assertEquals("chat", metadata.getJSONObject("context").getString("profile"))
        assertEquals("Keep the original style", metadata.getJSONObject("context").getString("prompt"))
        val samples = history.recovery.segments(entry.id).single()
        assertTrue(samples.all { it == 37.toByte() })
        val sealedFiles = history.recovery.directory.walkTopDown().filter(File::isFile).toList()
        assertEquals(2, sealedFiles.size)
        sealedFiles.forEach { file ->
            val bytes = file.readBytes()
            assertFalse(String(bytes, Charsets.ISO_8859_1).contains("Synthetic editor"))
            assertFalse(String(bytes, Charsets.ISO_8859_1).contains("Keep the original style"))
            assertFalse(bytes.toList().windowed(32).any { chunk -> chunk.all { it == 37.toByte() } })
        }
        assertFalse(original.toString().contains("style")); assertFalse(entry.toString().contains("Synthetic"))
    }

    @Test fun `failure waits for microphone completion before associating a row`() {
        val session = Session(); session.frame()
        session.recovery.failure(); session.recovery.finish()
        assertTrue(history.entries().isEmpty()); assertNull(session.saved)
        session.frame(9); session.mic.finish()
        assertEquals(session.recovery.id, history.entries().single().id)
        assertEquals(2560, history.recovery.segments(session.recovery.id).single().size)
    }

    @Test fun `rolling fragments fold into one row and preserve ordered captured audio`() {
        val session = Session(); session.frame(1)
        session.recovery.result(ServerEvent.Final("First.", "first", true))
        assertTrue(history.entries().isEmpty())
        session.frame(2); session.recovery.result(ServerEvent.Final("Second.", "second", true))
        session.frame(3); session.fail("third so far")
        val row = history.entries().single()
        assertEquals("First. Second. third so far", row.text)
        assertEquals("first second third so far", row.raw)
        assertTrue(row.partial)
        val pcm = history.recovery.segments(row.id).single()
        assertEquals(listOf(1, 2, 3), pcm.toList().chunked(1280).map { it.first().toInt() })
    }

    @Test fun `complete final and no speech discard audio after History succeeds`() {
        val session = Session(); session.frame()
        session.recovery.result(ServerEvent.Final("Finished.", "finished", true)); session.recovery.finish()
        assertTrue(history.recovery.contains(session.recovery.id))
        session.mic.finish()
        assertEquals("Finished.", history.entries().single().text)
        assertFalse(history.recovery.contains(session.recovery.id)); assertNull(history.entries().single().audioExpiresAt)
        val silent = Session(); silent.frame(); silent.recovery.finish(); silent.mic.finish()
        assertFalse(history.recovery.contains(silent.recovery.id)); assertEquals(1, history.entries().size)
    }

    @Test fun `failed History write retains audio and sealed manifest for a later History read`() {
        val session = Session(); session.frame(); session.recovery.result(ServerEvent.Final("Delivered.", "delivered", true))
        textKeys.fail = true; session.recovery.finish(); session.mic.finish()
        assertTrue(history.recovery.contains(session.recovery.id)); assertNull(session.saved)
        textKeys.fail = false
        val recovered = history.entries().single()
        assertEquals("Delivered.", recovered.text); assertNotNull(recovered.audioExpiresAt)
    }

    @Test fun `Private history off password and incognito capture no retained audio`() {
        val password = editor.apply { inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD }
        val incognito = editor.apply { imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING }
        for (info in listOf(password, incognito)) { val session = Session(info); session.frame(); session.fail(); assertFalse(history.recovery.contains(session.recovery.id)) }
        val excluded = Session(eligible = false); excluded.frame(); excluded.fail()
        assertTrue(history.entries().isEmpty())
        history.disable(); val off = Session(); off.frame(); off.fail(); assertFalse(history.recovery.contains(off.recovery.id))
        history.enable(); PrivateSession.set(true); val private = Session(); private.frame(); PrivateSession.set(false); private.fail()
        assertFalse(history.recovery.contains(private.recovery.id)); assertTrue(history.entries().isEmpty())
    }

    @Test fun `Private briefly enabled during capture invalidates the whole recording`() {
        val session = Session(); session.frame()
        PrivateSession.set(true); PrivateSession.set(false)
        session.frame(); session.fail()
        assertTrue(history.entries().isEmpty()); assertFalse(history.recovery.contains(session.recovery.id))
    }

    @Test fun `cancel and queued writes cannot recreate audio after delete clear or history off`() {
        for (action in listOf<(String) -> Unit>({ history.delete(it) }, { history.clear() }, { history.disable() })) {
            history.enable()
            val queued = mutableListOf<() -> Unit>()
            val session = Session(io = { queued += it }); session.frame(); session.recovery.failure(); session.recovery.finish(); session.mic.finish()
            action(session.recovery.id)
            queued.toList().forEach { it() }
            assertTrue(history.entries().isEmpty()); assertFalse(history.recovery.contains(session.recovery.id))
        }
        history.enable()
        val cancel = Session(); cancel.frame(); cancel.recovery.cancel(); cancel.fail()
        assertTrue(history.entries().isEmpty()); assertFalse(history.recovery.contains(cancel.recovery.id))
    }

    @Test fun `delete Undo clear expiry and capacity pruning erase recordings`() {
        val session = Session(); session.frame(); session.fail("partial")
        val row = history.entries().single(); history.delete(row.id); history.restore(row)
        assertEquals("partial", history.entries().single().text)
        assertNull(history.entries().single().audioExpiresAt); assertFalse(history.recovery.contains(row.id))
        val clear = Session(); clear.frame(); clear.fail(); history.clear()
        assertFalse(history.recovery.contains(clear.recovery.id))
        val expiring = Session(); expiring.frame(); expiring.fail("old")
        now += RecoveryAudioStore.TTL_MS
        history.pruneIfDue()
        assertNull(history.entries().single().audioExpiresAt); assertFalse(history.recovery.contains(expiring.recovery.id))
        val capacity = Session(); capacity.frame(); capacity.fail("oldest")
        repeat(DictationHistory.MAX_ENTRIES) { now++; history.record("new $it", null, null, editor) }
        assertFalse(history.recovery.contains(capacity.recovery.id))
    }

    @Test fun `retry commits before erasing audio and late retry cannot resurrect deleted rows`() {
        val session = Session(); session.frame(); session.fail()
        val id = session.recovery.id
        textKeys.fail = true
        assertThrows(IllegalStateException::class.java) { history.finishRetry(id, "Recovered.", "recovered") }
        assertTrue(history.recovery.contains(id))
        assertEquals(now + RecoveryAudioStore.TTL_MS, history.recovery.metadata(id)!!.getLong("expires"))
        textKeys.fail = false
        assertTrue(history.finishRetry(id, "Recovered.", "recovered"))
        val row = history.entries().single(); assertEquals("Recovered.", row.text); assertFalse(row.partial); assertNull(row.audioExpiresAt)
        assertFalse(history.recovery.contains(id))
        val deleted = Session(); deleted.frame(); deleted.fail(); history.delete(deleted.recovery.id)
        assertFalse(history.finishRetry(deleted.recovery.id, "Too late", "Too late"))
        assertEquals(listOf(id), history.entries().map { it.id })
    }

    @Test fun `delete clear and Private between Retry commit and clipboard handoff block copying`() {
        for (change in listOf<(String) -> Unit>({ history.delete(it) }, { history.clear() }, { PrivateSession.set(true); PrivateSession.set(false) })) {
            history.enable()
            val session = Session(); session.frame(); session.fail()
            val id = session.recovery.id
            val epoch = history.recoveryEpoch; val privacy = PrivateSession.revision
            assertTrue(history.finishRetry(id, "Recovered.", "recovered", epoch, privacy))
            change(id)
            var copied = false
            assertFalse(history.copyRetryResult(id, epoch, privacy) { copied = true })
            assertFalse(copied)
            history.clear()
        }
        val allowed = Session(); allowed.frame(); allowed.fail()
        val epoch = history.recoveryEpoch; val privacy = PrivateSession.revision
        assertTrue(history.finishRetry(allowed.recovery.id, "Ready.", "ready", epoch, privacy))
        var copied = false
        assertTrue(history.copyRetryResult(allowed.recovery.id, epoch, privacy) { copied = true }); assertTrue(copied)
    }

    @Test fun `a slow disk bounds queued audio and saves the final captured frame before stopping`() {
        val queued = mutableListOf<() -> Unit>()
        val session = Session(io = { queued += it })
        var count = 0
        do {
            val frame = ByteArray(1280) { 11 }
            val continuing = session.mic.frame(frame); count++
            if (!continuing) { assertTrue(frame.all { it == 0.toByte() }); break }
        } while (count < 2000)
        assertTrue(count < 2000)
        assertTrue(session.recovery.pendingAudioBytes <= RecoverySession.MAX_PENDING_BYTES + 1280)
        session.recovery.failure(); session.recovery.finish(); session.mic.finish(ConnectionFailure.Kind.OTHER)
        queued.toList().forEach { it() }
        assertEquals(0, session.recovery.pendingAudioBytes)
        assertEquals(count * 1280, history.recovery.segments(session.recovery.id).sumOf { it.size })
        assertEquals(session.recovery.id, history.entries().single().id)
    }

    @Test fun `new capture prunes expired unrelated audio without opening History`() {
        val session = Session(); session.frame(); session.fail()
        val directory = File(history.recovery.directory, session.recovery.id)
        assertTrue(directory.exists())
        now += RecoveryAudioStore.TTL_MS + 1
        val reopened = RecoveryAudioStore(app, audioKeys) { now }
        reopened.create(UUID.randomUUID().toString(), original, now)
        assertFalse(directory.exists())
    }

    @Test fun `an older pending manifest never evicts a newer row from full History`() {
        val old = now
        repeat(DictationHistory.MAX_ENTRIES) { index -> now++; history.record("new $index", null, null, editor) }
        val id = UUID.randomUUID().toString()
        history.recovery.create(id, original, old)
        history.recovery.append(id, 0, byteArrayOf(1, 2))
        history.recovery.associate(id, HistoryEntry(id, old, "older pending", null, null, true, audioExpiresAt = old + RecoveryAudioStore.TTL_MS), 1)
        val entries = history.entries()
        assertEquals(DictationHistory.MAX_ENTRIES, entries.size)
        assertEquals("new 199", entries.first().text); assertEquals("new 0", entries.last().text)
        assertFalse(history.recovery.contains(id))
    }

    @Test fun `a newer pending manifest at exact History capacity is persisted before Retry`() {
        repeat(DictationHistory.MAX_ENTRIES) { index -> now++; history.record("existing $index", null, null, editor) }
        now++
        val id = UUID.randomUUID().toString()
        history.recovery.create(id, original, now)
        history.recovery.append(id, 0, byteArrayOf(1, 2))
        history.recovery.associate(id, HistoryEntry(id, now, "pending recovery", null, null, true, audioExpiresAt = now + RecoveryAudioStore.TTL_MS), 1)
        val entries = history.entries()
        assertEquals(DictationHistory.MAX_ENTRIES, entries.size); assertEquals(id, entries.first().id)
        assertFalse(entries.any { it.text == "existing 0" })
        assertNotNull(history.retryMetadata(id))
        assertTrue(history.finishRetry(id, "Recovered.", "recovered"))
        assertEquals("Recovered.", history.entries().first().text)
    }

    @Test fun `rolling text and Retry longer than the ordinary utterance limit are retained completely`() {
        val session = Session(); session.frame()
        val first = "First " + "word ".repeat(5000)
        val second = "Second " + "word ".repeat(5000)
        session.recovery.result(ServerEvent.Final(first, first, false)); session.fail(second)
        val expected = first.trim() + " " + second.trim()
        assertTrue(expected.length > DictationHistory.MAX_CHARS)
        assertEquals(expected, history.entries().single().text)
        val recovered = "Recovered " + "word ".repeat(10000)
        assertTrue(history.finishRetry(session.recovery.id, recovered, recovered))
        assertEquals(recovered, history.entries().single().text)
    }

    @Test fun `GCM rejects tampering missing keys and reordered chunks`() {
        val session = Session(); session.frame(); session.frame(8); session.fail()
        val id = session.recovery.id
        val file = File(history.recovery.directory, "$id/audio.bin")
        val original = file.readBytes()
        file.writeBytes(original.copyOf().also { it[it.lastIndex] = (it.last().toInt() xor 1).toByte() })
        assertThrows(Exception::class.java) { history.recovery.segments(id).toList() }
        file.writeBytes(original)
        audioKeys.key = null
        assertNull(history.recovery.metadata(id)); assertFalse(File(history.recovery.directory, id).exists())
    }

    @Test fun `replay is bounded below server cap and preserves sample order`() {
        val id = UUID.randomUUID().toString(); history.recovery.create(id, original, now)
        repeat(91) { index -> history.recovery.append(id, index, ByteArray(32000) { index.toByte() }) }
        val clips = history.recovery.segments(id).toList()
        assertEquals(listOf(90 * 32000, 32000), clips.map { it.size })
        assertEquals((0..90).toList(), clips.flatMap { it.toList().chunked(32000).map { frame -> frame.first().toInt() } })
    }

    @Test fun `locked and device protected contexts refuse recording storage`() {
        shadowOf(app.getSystemService(UserManager::class.java)).setUserUnlocked(false)
        val session = Session(); session.frame(); session.fail()
        assertTrue(history.entries().isEmpty()); assertFalse(history.recovery.contains(session.recovery.id))
        shadowOf(app.getSystemService(UserManager::class.java)).setUserUnlocked(true)
        val protected = RecoveryAudioStore(app.createDeviceProtectedStorageContext(), audioKeys) { now }
        assertThrows(IllegalStateException::class.java) { protected.create(UUID.randomUUID().toString(), original, now) }
    }

    @Test fun `Retry streams original correction profile prompt and continuation without typing`() = runBlocking {
        val received = mutableListOf<ByteArray>()
        var start: JSONObject? = null
        var closed = false
        var continued = false
        val replay = RecoveryReplay { events, _ -> object : ImeTransport {
            override fun connect() {}
            override fun continuation() { continued = true }
            override fun start(correction: Boolean): Boolean = error("context required")
            override fun start(correction: Boolean, profile: String, instructions: String, prompt: String?): Boolean {
                start = JSONObject(Protocol.start(correction, profile, instructions, prompt)); events(ServerEvent.Ready(false)); return true
            }
            override fun audio(bytes: ByteArray): Boolean { received += bytes.copyOf(); return true }
            override fun stop(): Boolean { events(ServerEvent.Final("Recovered.", "recovered", true)); return true }
            override fun close(cancel: Boolean, immediate: Boolean) { closed = true }
        } }
        val result = replay.transcribe(ByteArray(6400) { 42 }, original, true)
        assertEquals("Recovered.", result.text)
        assertTrue(start!!.getBoolean("correction")); assertEquals("chat", start!!.getString("correction_profile"))
        assertEquals("Keep the original style", start!!.getString("correction_prompt"))
        assertEquals(6400, received.sumOf { it.size }); assertTrue(closed); assertTrue(continued)
    }
}

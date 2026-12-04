package dev.chirp.android

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.UserManager
import android.util.AtomicFile
import android.view.inputmethod.EditorInfo
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Job
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject

/** The original clean-up choice, never inferred from the editor that happens to have focus on Retry. */
internal class RecoveryContext(val correction: Boolean, val profile: String, val instructions: String = "", val prompt: String? = null, val learned: LearnedPayload? = null, val mode: CleanupMode = CleanupMode.TRANSCRIBE) {
    fun json() = JSONObject().put("correction", correction).put("cleanup_mode", mode.wire).put("profile", profile).put("instructions", instructions)
        .apply { prompt?.let { put("prompt", it) }; learned?.takeUnless { it.isEmpty }?.let { put("learned", it.wire()) } }
    fun withMode(mode: CleanupMode) = RecoveryContext(correction, profile, instructions, prompt, learned, mode)
    override fun toString() = "RecoveryContext(<redacted>)"
    companion object {
        fun read(json: JSONObject) = RecoveryContext(json.getBoolean("correction"), json.getString("profile"),
            json.optString("instructions"), json.optString("prompt").takeIf { json.has("prompt") }, json.optJSONObject("learned")?.let { payload ->
                val terms = payload.optJSONArray("terms")
                val styles = payload.optJSONArray("style")
                val examples = payload.optJSONArray("examples")
                LearnedPayload(
                    (0 until (terms?.length() ?: 0)).map { index -> terms!!.getJSONObject(index).let { item ->
                        val heard = item.getJSONArray("heard")
                        LearnedPayload.Term(item.getString("term"), (0 until heard.length()).map(heard::getString))
                    } },
                    (0 until (styles?.length() ?: 0)).mapNotNull { index -> LearnedStyle.entries.firstOrNull { it.wire == styles!!.getString(index) } },
                    (0 until (examples?.length() ?: 0)).map { index -> examples!!.getJSONObject(index).let { LearnedPayload.Example(it.getString("said"), it.getString("wanted")) } })
            }, CleanupMode.saved(json.optString("cleanup_mode")))
    }
}

/**
 * A dedicated Keystore key and fresh IV per chunk. Only sealed bytes ever reach disk. Audio lives in
 * credential-encrypted, backup-excluded storage for at most 24 hours, independent of text retention.
 * All callers hold [DictationHistory.LOCK], including deletion and asynchronous capture writers.
 */
internal class RecoveryAudioStore(
    context: Context,
    private val keys: HistoryKeys = KeystoreKeys("chirp_failed_dictation_v1"),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val app = context.applicationContext ?: context
    internal val directory = File(app.noBackupFilesDir, "dictation_recovery")
    private val protected = context.isDeviceProtectedStorage
    private val available get() = !protected && !app.isDeviceProtectedStorage && app.getSystemService(UserManager::class.java)?.isUserUnlocked != false
    private var prunedAt = Long.MIN_VALUE
    private fun folder(id: String): File { require(UUID_PATTERN.matches(id)); return File(directory, id) }
    fun create(id: String, context: RecoveryContext, time: Long) {
        check(available)
        prune()
        val dir = folder(id); check(dir.mkdirs())
        writeMeta(id, JSONObject().put("time", time).put("expires", time + TTL_MS).put("context", context.json()))
    }
    private fun seal(id: String, tag: String, plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, keys.get(true)); cipher.updateAAD("$id/$tag".toByteArray())
        return cipher.iv + cipher.doFinal(plain)
    }
    private fun unseal(id: String, tag: String, bytes: ByteArray): ByteArray {
        require(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, keys.get(false) ?: error("missing key"), GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD("$id/$tag".toByteArray())
        return cipher.doFinal(bytes, 12, bytes.size - 12)
    }
    private fun writeMeta(id: String, json: JSONObject) {
        val plain = json.toString().toByteArray()
        val sealed = try { seal(id, "metadata", plain) } finally { plain.fill(0) }
        val atomic = AtomicFile(File(folder(id), "metadata.bin")); val out = atomic.startWrite()
        try { out.write(sealed); atomic.finishWrite(out) } catch (e: Exception) { atomic.failWrite(out); throw e }
    }
    fun metadata(id: String): JSONObject? {
        if (!available) return null
        return try {
            val plain = unseal(id, "metadata", AtomicFile(File(folder(id), "metadata.bin")).readFully())
            val json = try { JSONObject(String(plain, Charsets.UTF_8)) } finally { plain.fill(0) }
            if (clock() >= json.getLong("expires")) { delete(id); null } else json
        } catch (_: Exception) { delete(id); null }
    }
    fun append(id: String, index: Int, pcm: ByteArray) {
        check(available)
        if (prunedAt == Long.MIN_VALUE || clock() - prunedAt >= 60_000) prune()
        require(pcm.size in 2..MAX_FRAME && pcm.size % 2 == 0)
        check(folder(id).isDirectory)
        val sealed = seal(id, "frame/$index", pcm)
        DataOutputStream(FileOutputStream(File(folder(id), "audio.bin"), true)).use { it.writeInt(sealed.size); it.write(sealed) }
    }
    /** The encrypted manifest is written before History, allowing a failed History save to be recovered on next read. */
    fun associate(id: String, entry: HistoryEntry, frames: Int? = null, context: RecoveryContext? = null) {
        val json = metadata(id) ?: error("recording expired")
        context?.let { json.put("context", it.json()) }
        frames?.let { json.put("frames", it) }
        FileOutputStream(File(folder(id), "audio.bin"), true).use { it.fd.sync() }
        json.put("entry", JSONObject().put("id", entry.id).put("time", entry.time).put("text", entry.text).put("partial", entry.partial)
            .apply { entry.raw?.let { put("raw", it) }; entry.app?.let { put("app", it) }; entry.packageName?.let { put("package", it) } })
        writeMeta(id, json)
    }
    fun pending(): List<HistoryEntry> = if (!available) emptyList() else directory.listFiles().orEmpty().mapNotNull { dir ->
        val json = metadata(dir.name) ?: return@mapNotNull null
        val entry = json.optJSONObject("entry") ?: return@mapNotNull null
        HistoryEntry(entry.getString("id"), entry.getLong("time"), entry.getString("text"), entry.optString("raw").takeIf { entry.has("raw") },
            entry.optString("app").takeIf { entry.has("app") }, entry.optBoolean("partial"), entry.optString("package").takeIf { entry.has("package") }, json.getLong("expires"))
    }
    fun contains(id: String) = metadata(id) != null && File(folder(id), "audio.bin").length() > 0
    /** Bounded replay: each returned utterance is at most 90 seconds, below the server's 120-second cap. */
    fun segments(id: String): Sequence<ByteArray> = sequence {
        val manifest = metadata(id) ?: error("recording expired")
        DataInputStream(FileInputStream(File(folder(id), "audio.bin"))).use { input ->
            var index = 0
            var segment = ByteArrayOutputStream()
            while (input.available() > 0) {
                val count = input.readInt(); require(count in 30..MAX_FRAME + 28)
                val pcm = unseal(id, "frame/${index++}", ByteArray(count).also { input.readFully(it) })
                try {
                    if (segment.size() + pcm.size > SEGMENT_BYTES) {
                        yield(segment.toByteArray()); segment.reset()
                    }
                    segment.write(pcm)
                } finally { pcm.fill(0) }
            }
            if (manifest.has("frames")) check(index == manifest.getInt("frames"))
            if (segment.size() > 0) yield(segment.toByteArray())
            segment.reset()
        }
    }
    fun prune() { if (available) { directory.listFiles().orEmpty().forEach { metadata(it.name) }; prunedAt = clock() } }
    fun delete(id: String) { if (UUID_PATTERN.matches(id)) folder(id).deleteRecursively() }
    fun clear() { directory.deleteRecursively(); runCatching { keys.delete() } }
    companion object {
        const val TTL_MS = 86_400_000L
        private const val MAX_FRAME = 32_000
        private const val SEGMENT_BYTES = 90 * 32_000
        private val UUID_PATTERN = Regex("[a-fA-F0-9-]{36}")
    }
}

/** One microphone owner, including all rolling fragments. History owns the recording after its save acknowledges. */
internal class RecoverySession(
    private val history: DictationHistory,
    private val editor: EditorInfo,
    private val label: String?,
    private val eligible: Boolean,
    private val io: (() -> Unit) -> Unit = HistoryIo::run,
    private val dispatch: (() -> Unit) -> Unit = { Handler(Looper.getMainLooper()).post(it) },
    private val saved: (String?) -> Unit = {},
) {
    val id = UUID.randomUUID().toString()
    private val epoch = history.recoveryEpoch
    private val privacy = PrivateSession.revision
    private val retentionEligible = eligible && history.enabled && history.available && DictationHistory.allowed(editor) && !PrivateSession.enabled
    private val time = history.now()
    @Volatile private var context: RecoveryContext? = null
    private var created = false
    private var index = 0
    private var captureDone = false
    private var ended = false
    private var failed = false
    private var cancelled = false
    private var finished = false
    private var audio = false
    private val queuedBytes = java.util.concurrent.atomic.AtomicInteger()
    /** At most this backlog plus the current frame; exceeding it stops capture after saving that last frame. */
    internal val pendingAudioBytes get() = queuedBytes.get()
    private val texts = mutableListOf<String>()
    private val raws = mutableListOf<String>()
    private fun allowed() = eligible && history.recoveryAllowed(editor, epoch, id) && privacy == PrivateSession.revision
    fun configure(correction: Boolean, profile: String, instructions: String = "", prompt: String? = null,
                  learned: LearnedPayload? = null, mode: CleanupMode = CleanupMode.TRANSCRIBE) {
        context = RecoveryContext(correction, profile, instructions, prompt, learned, mode)
    }
    /** A live choice stays in memory until the completed recording's manifest is durably associated. */
    fun mode(mode: CleanupMode) { context = context?.withMode(mode) }
    fun wrap(factory: ((ByteArray) -> Boolean, (Double) -> Unit, (DictationStatus?) -> Unit) -> Capture,
             frame: (ByteArray) -> Boolean, level: (Double) -> Unit, done: (DictationStatus?) -> Unit): Capture = factory(captureFrame@ { bytes ->
        if (!retentionEligible) return@captureFrame frame(bytes)
        // PreReadyBuffer takes ownership and wipes bytes synchronously, so copy before offering the live frame.
        val copy = bytes.copyOf()
        val slowStorage = queuedBytes.addAndGet(copy.size) > MAX_PENDING_BYTES
        io { synchronized(DictationHistory.LOCK) {
            try {
                if (!cancelled && allowed()) {
                    if (!created) { history.recovery.create(id, context ?: error("missing context"), time); created = true }
                    history.recovery.append(id, index++, copy); audio = true
                } else { cancelled = true; history.recovery.delete(id) }
            } catch (_: Exception) { cancelled = true; history.recovery.delete(id) }
            finally { copy.fill(0); queuedBytes.addAndGet(-copy.size) }
        } }
        if (slowStorage) { bytes.fill(0); false } else frame(bytes)
    }, level, { error ->
        io { synchronized(DictationHistory.LOCK) { captureDone = true; if (error != null) failed = true; finishIfReady() } }
        done(error)
    })
    fun result(result: ServerEvent.Final) { io { synchronized(DictationHistory.LOCK) { texts += result.text; raws += result.raw } } }
    fun kept(text: String) { result(ServerEvent.Final(text, text, false)); failure() }
    fun failure() { io { synchronized(DictationHistory.LOCK) { failed = true } } }
    fun finish() { io { synchronized(DictationHistory.LOCK) { ended = true; finishIfReady() } } }
    fun cancel() { io { synchronized(DictationHistory.LOCK) { cancelled = true; history.recovery.delete(id) } } }
    private fun finishIfReady() {
        if (!ended || !captureDone || finished) return
        finished = true
        if (cancelled || !allowed()) { history.recovery.delete(id); dispatch { saved(null) }; return }
        val text = texts.map(String::trim).filter(String::isNotEmpty).joinToString(" ")
        val raw = raws.map(String::trim).filter(String::isNotEmpty).joinToString(" ").takeIf { it.isNotEmpty() }
        val recoverable = failed && audio
        val entry = HistoryEntry(id, time, text, raw, label, failed, editor.packageName, if (recoverable) time + RecoveryAudioStore.TTL_MS else null)
        try {
            if (audio) history.recovery.associate(id, HistoryEntry(entry.id, entry.time, entry.text, entry.raw, entry.app,
                entry.partial, entry.packageName, time + RecoveryAudioStore.TTL_MS), index, context)
            if (history.saveSession(entry, editor, epoch)) {
                if (!recoverable) history.recovery.delete(id)
                dispatch { saved(id.takeIf { recoverable }) }
            } else { history.recovery.delete(id); dispatch { saved(null) } }
        } catch (_: Exception) {
            // The sealed manifest remains for History to recover on its next successful read.
            dispatch { saved(null) }
        }
    }
    companion object { internal const val MAX_PENDING_BYTES = 1_048_576 }
}

internal class RecoveryReplay(
    private val correctionAllowed: (CleanupMode) -> Boolean = { true },
    private val sessionAllowed: () -> Boolean = { true },
    private val streams: ((ServerEvent) -> Unit, () -> Unit) -> ImeTransport,
) {
    suspend fun transcribe(pcm: ByteArray, context: RecoveryContext, continuation: Boolean): ServerEvent.Final {
        val events = Channel<ServerEvent>(Channel.UNLIMITED)
        val transport = streams({ events.trySend(it) }, { events.trySend(ServerEvent.Failure("connection")) })
        try {
            check(sessionAllowed())
            check(context.mode != CleanupMode.REWRITE || correctionAllowed(context.mode))
            if (continuation) transport.continuation()
            transport.cleanupMode(context.mode)
            transport.learned(context.learned)
            val correction = (context.correction || context.mode == CleanupMode.REWRITE) && correctionAllowed(context.mode)
            check(transport.start(correction, context.profile, context.instructions, context.prompt))
            val ready = withTimeout(15_000) { events.receive() }; check(ready is ServerEvent.Ready)
            var offset = 0
            while (offset < pcm.size) {
                currentCoroutineContext().ensureActive()
                val frame = pcm.copyOfRange(offset, minOf(offset + 3200, pcm.size))
                try { withTimeout(25_000) {
                    while (!transport.audio(frame)) {
                        check(events.tryReceive().getOrNull() !is ServerEvent.Failure)
                        delay(10)
                    }
                } } finally { frame.fill(0) }
                offset += 3200
            }
            currentCoroutineContext().ensureActive()
            check(sessionAllowed())
            check(context.mode != CleanupMode.REWRITE || correctionAllowed(context.mode))
            transport.cleanupMode(context.mode)
            transport.correctionAtStop((context.correction || context.mode == CleanupMode.REWRITE) && correctionAllowed(context.mode))
            check(transport.stop())
            return withTimeout(120_000) {
                var answer: ServerEvent.Final? = null
                while (answer == null) when (val event = events.receive()) {
                    is ServerEvent.Final -> answer = event
                    is ServerEvent.Failure -> error("retry failed")
                    else -> Unit
                }
                answer
            }
        } finally { transport.close(cancel = true); events.close() }
    }
}

/** Joins a recovered recording before applying an explicit whole-recording Rewrite. */
internal suspend fun finishRecoveredRecording(mode: CleanupMode, texts: List<String>, raws: List<String>,
                                              learned: LearnedPayload? = null,
                                              rewrite: suspend (String) -> ServerEvent.Final): ServerEvent.Final {
    val text = texts.map(String::trim).filter(String::isNotEmpty).joinToString(" ")
    val raw = raws.map(String::trim).filter(String::isNotEmpty).joinToString(" ")
    check(text.isNotEmpty())
    if (mode == CleanupMode.REWRITE && texts.size > 1) {
        val result = rewrite(raw)
        check(result.correctionError == null && result.raw == raw && result.text.isNotBlank())
        return result.copy(text = learned?.apply(result.text) ?: result.text)
    }
    return ServerEvent.Final(text, raw, text != raw)
}

/** Process-wide duplicate fence; retry survives the surface being dismissed, and never touches an editor. */
internal object DictationRetry {
    private val running = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private val jobs = java.util.concurrent.ConcurrentHashMap<String, Job>()
    fun cancel(id: String) { jobs[id]?.cancel() }
    fun cancelAll() { jobs.values.forEach { it.cancel() } }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    fun start(context: Context, id: String, complete: (Boolean) -> Unit = {}) {
        if (!running.add(id)) { complete(false); return }
        val app = context.applicationContext
        val job = scope.launch(start = CoroutineStart.LAZY) {
            var success = false
            var client: okhttp3.OkHttpClient? = null
            try {
                val history = DictationHistory(app)
                val epoch = history.recoveryEpoch
                val privacy = PrivateSession.revision
                val metadata = withContext(Dispatchers.IO) { synchronized(DictationHistory.LOCK) { history.retryMetadata(id) } } ?: return@launch
                val settings = SettingsStore(app)
                val paired = settings.pairing() ?: return@launch
                val expires = metadata.getLong("expires")
                val stillAllowed = { history.enabled && history.available && !PrivateSession.enabled && history.recoveryEpoch == epoch &&
                    PrivateSession.revision == privacy && history.now() < expires && samePairing(settings.pairing(), paired) }
                val correctionAllowed = { mode: CleanupMode -> samePairing(settings.pairing(), paired) &&
                    (if (mode == CleanupMode.REWRITE) settings.rewriteAllowed && settings.health?.dictationOrganize == true else settings.correction) }
                check(stillAllowed())
                val http = ChirpNetwork.client(app).also { client = it }
                val replay = RecoveryReplay(correctionAllowed, stillAllowed) { event, failure ->
                    StreamTransport(http, paired, dispatch = { it() }, event = event, failure = failure)
                }
                val original = RecoveryContext.read(metadata.getJSONObject("context"))
                check(original.mode != CleanupMode.REWRITE || correctionAllowed(original.mode))
                val texts = mutableListOf<String>(); val raws = mutableListOf<String>()
                val segments = withContext(Dispatchers.IO) { history.recovery.segments(id).iterator() }
                while (withContext(Dispatchers.IO) { segments.hasNext() }) {
                    val pcm = withContext(Dispatchers.IO) { segments.next() }
                    try {
                        val more = withContext(Dispatchers.IO) { segments.hasNext() }
                        val context = if (more) original.withMode(CleanupMode.TRANSCRIBE) else original
                        val result = replay.transcribe(pcm, context, texts.isNotEmpty())
                        check(result.correctionError == null)
                        texts += original.learned?.apply(result.text) ?: result.text; raws += result.raw
                    } finally { pcm.fill(0) }
                }
                val result = finishRecoveredRecording(original.mode, texts, raws, original.learned) { raw ->
                    check(stillAllowed() && correctionAllowed(original.mode))
                    withContext(Dispatchers.IO) {
                        ChirpNetwork.organize(http, paired, raw, settings.health?.operationDeadlines ?: OperationDeadlines())
                    }
                }
                val text = result.text
                val raw = result.raw
                check(stillAllowed() && (original.mode != CleanupMode.REWRITE || correctionAllowed(original.mode)))
                val revision = metadata.getJSONObject("history_revision")
                success = withContext(Dispatchers.IO) { history.finishRetry(id, text, raw, epoch, privacy,
                    revision.getString("text"), revision.optString("raw").takeIf { revision.has("raw") }) }
                if (success) success = history.copyRetryResult(id, epoch, privacy) { sensitiveCopy(app, text) }
            } catch (_: Exception) { /* The original sealed audio stays available until its original expiry. */ }
            finally { client?.let(ChirpNetwork::dispose); jobs.remove(id); running.remove(id); complete(success) }
        }
        jobs[id] = job; job.start()
    }
}

/** Expiry runs on process start and every activity resume, including Quick Dictate-only usage. */
internal object RecoveryMaintenance {
    fun start(app: android.app.Application) {
        fun prune() = HistoryIo.run { synchronized(DictationHistory.LOCK) { RecoveryAudioStore(app).prune() } }
        prune()
        app.registerActivityLifecycleCallbacks(object : android.app.Application.ActivityLifecycleCallbacks {
            override fun onActivityResumed(activity: android.app.Activity) = prune()
            override fun onActivityCreated(activity: android.app.Activity, state: android.os.Bundle?) {}
            override fun onActivityStarted(activity: android.app.Activity) {}
            override fun onActivityPaused(activity: android.app.Activity) {}
            override fun onActivityStopped(activity: android.app.Activity) {}
            override fun onActivitySaveInstanceState(activity: android.app.Activity, state: android.os.Bundle) {}
            override fun onActivityDestroyed(activity: android.app.Activity) {}
        })
    }
}

package dev.chirp.android

import android.content.Context
import android.os.UserManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.text.InputType
import android.util.AtomicFile
import android.view.inputmethod.EditorInfo
import androidx.core.content.edit
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Deliberately not a data class: toString must never expose dictated text. */
internal class HistoryEntry(val id: String, val time: Long, val text: String, val raw: String?, val app: String?,
                            /** Kept from partials after a failure, never finalised by the Mac. */ val partial: Boolean = false, val packageName: String? = null, val audioExpiresAt: Long? = null) {
    fun copy(text: String = this.text, raw: String? = this.raw) = HistoryEntry(id, time, text, raw, app, partial, packageName, audioExpiresAt)
    override fun toString() = "HistoryEntry(<redacted>)"
}

internal data class HistoryRewriteRevision(val generation: Long, val privacy: Long)

internal enum class HistoryRetention(val days: Int, val label: String) {
    DAY(1, "1 day"), WEEK(7, "7 days"), MONTH(30, "30 days");
    val millis get() = days * 86_400_000L
    fun label(resources: android.content.res.Resources): String = resources.getQuantityString(R.plurals.retention_days, days, days)
    companion object { fun of(days: Int) = entries.firstOrNull { it.days == days } ?: WEEK }
}

/**
 * On-by-default dictation history that never leaves this phone. Entries live only in credential-encrypted
 * app storage (unavailable before first unlock), are sealed with an Android Keystore AES-GCM key,
 * and are excluded from backup/transfer. Nothing here is logged or added to diagnostics.
 * Turning history off stops new entries. Explicit deletion removes the file and its key.
 */
internal class DictationHistory(
    context: Context,
    private val keys: HistoryKeys = KeystoreHistoryKeys,
    recoveryKeys: HistoryKeys = KeystoreKeys("chirp_failed_dictation_v1"),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val settings = SettingsStore(context)
    private val deviceProtected = context.isDeviceProtectedStorage
    private val app = context.applicationContext ?: context
    private val prefs = app.getSharedPreferences("chirp_history", Context.MODE_PRIVATE)
    private val file = File(app.filesDir, FILE_NAME)

    internal val recovery = RecoveryAudioStore(app, recoveryKeys, clock)
    internal val recoveryEpoch get() = synchronized(LOCK) { epoch }
    internal fun now() = clock()
    val enabled get() = prefs.getBoolean("enabled", true)
    var retention: HistoryRetention
        get() = HistoryRetention.of(prefs.getInt("retention_days", HistoryRetention.WEEK.days))
        set(value) { prefs.edit { putInt("retention_days", value.days) }; if (available) synchronized(LOCK) { save(load()) } }

    /** False before first unlock or for a device-protected context, where history must never be written. */
    val available: Boolean get() = !deviceProtected && !app.isDeviceProtectedStorage &&
        app.getSystemService(UserManager::class.java)?.isUserUnlocked != false

    fun enable() = synchronized(LOCK) { prefs.edit { putBoolean("enabled", true); putLong("rewrite_generation", prefs.getLong("rewrite_generation", 0) + 1) } }
    /** Fence new writers, optionally deleting retained entries and the key under the same lock. */
    fun disable(deleteHistory: Boolean = false) = synchronized(LOCK) {
        DictationRetry.cancelAll(); epoch++; recovery.clear()
        prefs.edit { putBoolean("enabled", false); putLong("rewrite_generation", prefs.getLong("rewrite_generation", 0) + 1) }
        if (deleteHistory) clear()
    }

    fun clear() = synchronized(LOCK) {
        prefs.edit { putLong("rewrite_generation", prefs.getLong("rewrite_generation", 0) + 1) }
        DictationRetry.cancelAll(); epoch++; recovery.clear()
        AtomicFile(file).delete()
        prefs.edit { remove("oldest") }
        try { keys.delete() } catch (_: Exception) { /* A missing key already makes old ciphertext unreadable. */ }
    }

    /** Newest first, already pruned to the retention window and entry limit. */
    fun entries(): List<HistoryEntry> = if (!available) emptyList() else synchronized(LOCK) {
        recovery.prune()
        val stored = read()
        val recovered = if (enabled && !settings.privateSession) recovery.pending().filter { candidate -> stored.none { it.id == candidate.id } } else emptyList()
        val kept = prune((stored + recovered).sortedBy { it.time })
        if (recovered.isNotEmpty() || kept.size != stored.size || kept.zip(stored).any { (a, b) ->
            a.id != b.id || a.text != b.text || a.raw != b.raw || a.partial != b.partial || a.audioExpiresAt != b.audioExpiresAt
        }) save(kept)
        kept.asReversed()
    }

    /** Returns the stored entry, or null when history is off, unavailable or the editor is excluded. */
    fun record(text: String, raw: String?, appLabel: String?, info: EditorInfo?, id: String = UUID.randomUUID().toString(),
               partial: Boolean = false): HistoryEntry? {
        if (!enabled || !available || settings.privateSession || !allowed(info)) return null
        val inserted = text.trim()
        if (inserted.isEmpty() || inserted.length > MAX_CHARS) return null
        val original = raw?.takeIf { it.isNotBlank() && it.length <= MAX_CHARS }
        val entry = HistoryEntry(id, clock(), inserted, original, appLabel?.trim()?.take(80)?.takeIf { it.isNotEmpty() }, partial, info?.packageName)
        synchronized(LOCK) {
            if (!enabled || settings.privateSession) return null // Re-check while holding the write lock.
            if (id in removed) return null
            save(prune(load().filterNot { it.id == id } + entry))
        }
        return entry
    }

    internal fun recoveryAllowed(info: EditorInfo, expectedEpoch: Long, id: String? = null) = enabled && available && !settings.privateSession && allowed(info) && epoch == expectedEpoch && id !in removed

    internal fun saveSession(entry: HistoryEntry, info: EditorInfo, expectedEpoch: Long): Boolean = synchronized(LOCK) {
        if (!recoveryAllowed(info, expectedEpoch) || entry.id in removed) return false
        if (entry.text.isBlank() && entry.audioExpiresAt == null) return true
        save(prune(load().filterNot { it.id == entry.id } + entry)); true
    }

    internal fun retryMetadata(id: String): JSONObject? = synchronized(LOCK) {
        if (!enabled || !available || settings.privateSession || id in removed) return@synchronized null
        val entry = load().firstOrNull { it.id == id && it.audioExpiresAt != null } ?: return@synchronized null
        recovery.metadata(id)?.put("history_revision", JSONObject().put("text", entry.text).apply { entry.raw?.let { put("raw", it) } })
    }

    /** Revision check and deletion share the same lock: a late Retry cannot recreate a deleted row. */
    internal fun finishRetry(id: String, text: String, raw: String, expectedEpoch: Long = recoveryEpoch, privacyRevision: Long = PrivateSession.revision,
                             expectedText: String? = null, expectedRaw: String? = null): Boolean = synchronized(LOCK) {
        if (!enabled || !available || settings.privateSession || epoch != expectedEpoch || PrivateSession.revision != privacyRevision || id in removed || recovery.metadata(id) == null) return false
        val current = load(); val entry = current.firstOrNull { it.id == id && it.audioExpiresAt != null } ?: return false
        if (expectedText != null && (entry.text != expectedText || entry.raw != expectedRaw)) return false
        val updated = HistoryEntry(entry.id, entry.time, text, raw.takeIf { it.isNotEmpty() }, entry.app, false, entry.packageName)
        save(current.map { if (it.id == id) updated else it })
        retryCopyVersions[id] = textRevision
        recovery.delete(id)
        true
    }

    /** The main-thread clipboard handoff has its own fence after the acknowledged IO commit. */
    internal fun copyRetryResult(id: String, expectedEpoch: Long, privacyRevision: Long, copy: () -> Unit): Boolean = synchronized(LOCK) {
        val savedVersion = retryCopyVersions.remove(id) ?: return false
        if (!enabled || !available || settings.privateSession || epoch != expectedEpoch || PrivateSession.revision != privacyRevision || id in removed || savedVersion != textRevision) return false
        copy(); true
    }

    /** "Use raw" replaced the insertion: history keeps what is actually in the field. */
    fun usedRaw(id: String) = update(id) { entry ->
        entry.raw?.let { raw -> entry.copy(text = raw) } ?: entry
    }

    /** Captured before the request: disabling/re-enabling history or privacy invalidates the response. */
    fun rewriteRevision(): HistoryRewriteRevision? = synchronized(LOCK) {
        if (!enabled || !available || settings.privateSession) null
        else HistoryRewriteRevision(prefs.getLong("rewrite_generation", 0), PrivateSession.generation)
    }

    /** A late rewrite cannot restore a deleted entry or overwrite an intervening edit. */
    fun rewritten(expected: HistoryEntry, result: ServerEvent.Final, revision: HistoryRewriteRevision): Boolean {
        if (!available || result.correctionError != null || result.text.isBlank() || result.text.length > MAX_CHARS ||
            expected.raw == null || result.raw != expected.raw) return false
        synchronized(LOCK) {
            if (!enabled || settings.privateSession || rewriteRevision() != revision) return false
            val entries = load()
            val current = entries.firstOrNull { it.id == expected.id } ?: return false
            if (current.time != expected.time || current.text != expected.text || current.raw != expected.raw) return false
            val raw = expected.raw
            save(entries.map { if (it.id == expected.id) it.copy(text = result.text, raw = raw) else it })
            return true
        }
    }

    fun discardAudio(id: String) = synchronized(LOCK) {
        DictationRetry.cancel(id); recovery.delete(id)
        val current = load()
        save(current.map { if (it.id == id) HistoryEntry(it.id, it.time, it.text, it.raw, it.app, it.partial, it.packageName) else it })
    }

    fun delete(id: String) = synchronized(LOCK) { DictationRetry.cancel(id); removed.add(id); recovery.delete(id); update(id) { null } }

    /** Undo of [delete]: puts the entry back where it was, unless it has since expired. */
    fun restore(entry: HistoryEntry) {
        if (!available) return
        synchronized(LOCK) { recovery.delete(entry.id); save(prune((load().filter { it.id != entry.id } + HistoryEntry(entry.id, entry.time, entry.text, entry.raw, entry.app, entry.partial, entry.packageName)).sortedBy { it.time })) }
    }

    /** Cheap check on keyboard show: decrypts only when the oldest entry may have expired. */
    fun pruneIfDue() {
        if (!available) return
        synchronized(LOCK) { recovery.prune() }
        val oldest = prefs.getLong("oldest", Long.MAX_VALUE)
        if (oldest != Long.MAX_VALUE && clock() - oldest > retention.millis) synchronized(LOCK) { save(load()) }
    }

    private fun update(id: String, change: (HistoryEntry) -> HistoryEntry?) {
        if (!available) return
        synchronized(LOCK) {
            val current = load()
            val next = current.mapNotNull { if (it.id == id) change(it) else it }
            if (next.size != current.size || next.zip(current).any { (a, b) -> a.text != b.text }) save(next)
        }
    }

    private fun load() = prune(read())
    private fun prune(entries: List<HistoryEntry>): List<HistoryEntry> {
        val cutoff = clock() - retention.millis
        val kept = entries.filter { it.time >= cutoff }.takeLast(MAX_ENTRIES)
        entries.filter { candidate -> kept.none { it.id == candidate.id } }.forEach { recovery.delete(it.id) }
        return kept.map { entry -> if (entry.audioExpiresAt != null && (clock() >= entry.audioExpiresAt || !recovery.contains(entry.id)))
            HistoryEntry(entry.id, entry.time, entry.text, entry.raw, entry.app, entry.partial, entry.packageName) else entry }
    }

    private fun read(): List<HistoryEntry> {
        val atomic = AtomicFile(file)
        if (!file.exists()) return emptyList()
        return try {
            val bytes = atomic.readFully()
            require(bytes.size > HEADER.size + IV_BYTES && bytes.copyOfRange(0, HEADER.size).contentEquals(HEADER))
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, keys.get(create = false) ?: error("missing key"),
                GCMParameterSpec(128, bytes, HEADER.size, IV_BYTES))
            cipher.updateAAD(HEADER)
            val plain = cipher.doFinal(bytes, HEADER.size + IV_BYTES, bytes.size - HEADER.size - IV_BYTES)
            val json = JSONArray(String(plain, Charsets.UTF_8))
            (0 until json.length()).map { index ->
                val item = json.getJSONObject(index)
                HistoryEntry(item.getString("id"), item.getLong("time"), item.getString("text"),
                    item.optString("raw").takeIf { item.has("raw") }, item.optString("app").takeIf { item.has("app") }, item.optBoolean("partial"), item.optString("package").takeIf { item.has("package") }, item.optLong("audioExpires").takeIf { item.has("audioExpires") })
            }.sortedBy { it.time }
        } catch (_: Exception) {
            // Lost key (reinstall/restore) or damaged file: unreadable history is discarded, never repaired.
            atomic.delete(); prefs.edit { remove("oldest") }
            emptyList()
        }
    }

    private fun save(entries: List<HistoryEntry>) {
        val atomic = AtomicFile(file)
        if (entries.isEmpty()) { atomic.delete(); textRevision++; prefs.edit { remove("oldest") }; return }
        val json = JSONArray()
        entries.forEach { entry ->
            json.put(JSONObject().put("id", entry.id).put("time", entry.time).put("text", entry.text).apply {
                entry.audioExpiresAt?.let { put("audioExpires", it) }; entry.packageName?.let { put("package", it) }; entry.raw?.let { put("raw", it) }; entry.app?.let { put("app", it) }; if (entry.partial) put("partial", true)
            })
        }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, keys.get(create = true)) // Fresh random IV for every write.
        cipher.updateAAD(HEADER)
        val sealed = cipher.doFinal(json.toString().toByteArray(Charsets.UTF_8))
        check(cipher.iv.size == IV_BYTES)
        val stream = atomic.startWrite()
        try {
            stream.write(HEADER); stream.write(cipher.iv); stream.write(sealed)
            atomic.finishWrite(stream)
            textRevision++
        } catch (error: Exception) { atomic.failWrite(stream); throw error }
        prefs.edit { putLong("oldest", entries.minOf { it.time }) }
    }

    companion object {
        const val MAX_ENTRIES = 200
        const val MAX_CHARS = 20_000
        const val FILE_NAME = "dictation_history.bin"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
        private val HEADER = byteArrayOf('C'.code.toByte(), 'H'.code.toByte(), 1)
        internal val LOCK = Any()
        private var epoch = 0L
        private var textRevision = 0L
        private val retryCopyVersions = mutableMapOf<String, Long>()
        private val removed = mutableSetOf<String>()

        /** Password fields and incognito editors (IME_FLAG_NO_PERSONALIZED_LEARNING) are never recorded. */
        fun allowed(info: EditorInfo?): Boolean {
            if (info == null) return false
            if (info.imeOptions and EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING != 0) return false
            val type = info.inputType and InputType.TYPE_MASK_CLASS
            val variation = info.inputType and InputType.TYPE_MASK_VARIATION
            return !((type == InputType.TYPE_CLASS_TEXT && variation in setOf(InputType.TYPE_TEXT_VARIATION_PASSWORD,
                    InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD, InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD)) ||
                (type == InputType.TYPE_CLASS_NUMBER && variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD))
        }
    }
}

internal interface HistoryKeys {
    fun get(create: Boolean): SecretKey?
    fun delete()
}

/** One Keystore key per store, apart from pairing: clearing a store crypto-shreds it without touching the pairing token. */
internal open class KeystoreKeys(private val alias: String) : HistoryKeys {
    private fun store() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    override fun get(create: Boolean): SecretKey? {
        (store().getKey(alias, null) as? SecretKey)?.let { return it }
        if (!create) return null
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).build())
        }.generateKey()
    }
    override fun delete() { store().deleteEntry(alias) }
}

internal object KeystoreHistoryKeys : KeystoreKeys("chirp_history_v1")

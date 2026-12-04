package dev.chirp.android

import androidx.annotation.StringRes
import kotlinx.coroutines.launch

/** A recording's explicit choice. Older automatic choices become Transcribe. */
enum class CleanupMode(val wire: String, @param:StringRes val label: Int) {
    TRANSCRIBE("literal", R.string.cleanup_mode_transcribe),
    REWRITE("organize", R.string.cleanup_mode_rewrite);

    fun toggled() = if (this == REWRITE) TRANSCRIBE else REWRITE
    companion object {
        fun saved(value: String?) = entries.firstOrNull { it.wire == value } ?: TRANSCRIBE
    }
}

/** One asynchronous aggregate rewrite, with no disk persistence or diagnostic text. */
internal fun rewriteRecording(scope: kotlinx.coroutines.CoroutineScope, client: okhttp3.OkHttpClient, pairing: Pairing,
                              raw: String, deadlines: OperationDeadlines, completed: (ServerEvent.Final?) -> Unit) {
    scope.launchRewrite(client, pairing, raw, deadlines, completed)
}

private fun kotlinx.coroutines.CoroutineScope.launchRewrite(client: okhttp3.OkHttpClient, pairing: Pairing, raw: String,
                                                           deadlines: OperationDeadlines, completed: (ServerEvent.Final?) -> Unit) =
    launch {
        val result = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            try { ChirpNetwork.organize(client, pairing, raw, deadlines) }
            catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (error: DictationRewriteError) { ServerEvent.Final(raw, raw, false, error.code) }
            catch (_: Exception) { null }
        }
        completed(result)
    }

/** Comparison stays in memory; pairing credentials are never rendered. */
internal fun samePairing(current: Pairing?, active: Pairing): Boolean =
    current != null && current.base == active.base && current.token == active.token

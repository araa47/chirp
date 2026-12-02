package dev.chirp.android

import android.app.Activity
import android.content.Context
import android.os.Bundle
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId

/**
 * Debug only: seeds the disposable emulator's notes library with the synthetic board notes for the list-first
 * evidence captures, at fixed local times so the day groups (Today, Yesterday, an older localized date) hold
 * wherever the sweep runs. Never packaged in release; synthetic text only.
 */
class LibrarySeedActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        LibrarySeeder.seed(applicationContext)
        finish()
    }
}

/** The seeding behind [LibrarySeedActivity], factored out so tests can drive it with software keys. */
internal object LibrarySeeder {
    fun seed(context: Context, keys: HistoryKeys = KeystoreKeys("chirp_notes_sessions_v1")) {
        val zone = ZoneId.systemDefault()
        val today = LocalDate.now(zone)
        var time = System.currentTimeMillis()
        val sessions = NotesSessions(context, keys = keys, clock = { time })
        fun at(daysAgo: Long, hour: Int, minute: Int) = today.minusDays(daysAgo).atTime(LocalTime.of(hour, minute)).atZone(zone).toInstant().toEpochMilli()
        fun put(title: String, text: String, transcript: String = "", editedAt: Long, seconds: Double = 732.0) {
            time = editedAt
            val doc = NotesDocument().apply {
                name = title; userEdit(0, 0, text)
                if (transcript.isNotBlank()) append(NotesSegment(0, 0.0, transcript))
            }
            check(sessions.put(doc.uid, doc.toJson().put("elapsed", seconds))) { "seeding $title was refused" }
        }
        put("Courtyard walk", "Move the listening bench under the oak.", editedAt = at(0, 10, 42))
        put("Workshop supplies", "Two felt pads for each stool.", editedAt = at(0, 9, 15))
        put("Window seat", "Try the wider cushion by the window.", editedAt = at(1, 16, 20))
        put("Rain recordings", "Keep the take from the covered steps.", editedAt = at(1, 11, 5))
        // The older group, and the transcript-only search hit: "fountain" appears in no title or note text.
        put("Ideas for the studio", "- A long table by the window\n- [ ] Find a reading lamp",
            transcript = "We can sit by the fountain on the terrace and still hear each other.",
            editedAt = at(6, 12, 0), seconds = 0.0)
    }
}

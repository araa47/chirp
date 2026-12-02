package dev.chirp.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** The debug seeder behind the list-first evidence captures: it fills the library with the synthetic board notes. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [37])
class LibrarySeedTest {
    @Test fun `the seeder fills the library with the board notes and the transcript-only search hit`() {
        // One software key stands in for the keystore's one alias, so writer and reader seal and unseal the same store.
        val keys = SoftwareHistoryKeys()
        LibrarySeeder.seed(RuntimeEnvironment.getApplication(), keys)
        val sessions = NotesSessions(RuntimeEnvironment.getApplication(), keys = keys)
        val titles = sessions.entries().map { it.title }
        assertEquals(listOf("Courtyard walk", "Workshop supplies", "Window seat", "Rain recordings", "Ideas for the studio"), titles)
        assertTrue(sessions.entries().all { !it.recovered })
        // "fountain" is in no title or note text: only the transcript of the oldest note carries it.
        assertEquals("Ideas for the studio", sessions.search("fountain").single().entry.title)
    }
}

package dev.chirp.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import org.junit.Assert.*
import org.junit.Test

class VoiceLevelTest {
    @Test fun `quiet and loud speech are separated on the display scale`() {
        assertEquals(0.0, VoiceLevel.fromPcm(0.0), 0.0)
        assertEquals(0.0, VoiceLevel.fromPcm(.001), 1e-9)
        val quiet = VoiceLevel.fromPcm(.003)
        val loud = VoiceLevel.fromPcm(.03)
        assertTrue(quiet in 0.15..0.35)
        assertTrue(loud in 0.70..0.90)
        assertEquals(1.0, VoiceLevel.fromPcm(1.0), 0.0)
    }

    @Test fun `phone speech uses its own dB range and samples at most every forty milliseconds`() {
        val readings = RecognizerLevelCadence()
        assertEquals(0.0, readings.sample(-10f, 0)!!, 0.0)
        assertNull(readings.sample(9f, 1))
        assertNull(readings.sample(9f, 39))
        assertEquals(.5, readings.sample(4f, 40)!!, 0.0)
        assertNull(readings.sample(Float.NaN, 80))
        assertEquals(1.0, readings.sample(12f, 80)!!, 0.0)
    }

    @Test fun `attack takes one frame while decay takes several and history stays bounded`() {
        val level = VoiceLevel()
        var drawn: List<Float>? = null
        val observing = CoroutineScope(Dispatchers.Unconfined).launch { level.observe(true) { drawn = it } }
        try {
            val session = level.Session().apply { start() }
            assertEquals(baseline, drawn)
            session.sample(.3)
            assertEquals(.3f, drawn!!.last(), 0f)
            session.sample(.9)
            assertEquals(listOf(0f, 0f, 0f, .3f, .9f), drawn)
            session.sample(0.0)
            val falling = drawn!!.last()
            assertTrue(falling > .3f && falling < .9f)
            repeat(24) { session.sample(0.0) }
            assertEquals(baseline, drawn)
        } finally {
            observing.cancel()
        }
    }

    @Test fun `the meter resets and ignores frames and completion from an old capture`() {
        val level = VoiceLevel()
        var drawn: List<Float>? = null
        val observing = CoroutineScope(Dispatchers.Unconfined).launch { level.observe(true) { drawn = it } }
        try {
            val first = level.Session().apply { start(); sample(.8) }
            first.end()
            assertNull(drawn)
            first.sample(1.0)
            assertNull(drawn)

            val second = level.Session().apply { start() }
            first.end()
            first.sample(1.0)
            assertEquals(baseline, drawn)
            second.sample(.4)
            assertEquals(.4f, drawn!!.last(), 0f)
            observing.cancel()

            second.sample(1.0)
            val returning = CoroutineScope(Dispatchers.Unconfined).launch { level.observe(true) { drawn = it } }
            try { assertEquals(baseline, drawn) } finally { returning.cancel() }
        } finally {
            observing.cancel()
        }
    }

    @Test fun `reduced motion receives only capture start and end even alongside an animated meter`() {
        val level = VoiceLevel()
        val static = mutableListOf<List<Float>?>()
        val scope = CoroutineScope(Dispatchers.Unconfined)
        val steady = scope.launch { level.observe(false) { static += it } }
        val animated = scope.launch { level.observe(true) {} }
        try {
            val session = level.Session().apply { start() }
            repeat(10) { session.sample(it / 10.0) }
            session.end()
            assertEquals(listOf(null, baseline, null), static)
        } finally {
            steady.cancel()
            animated.cancel()
        }
    }

    private val baseline = List(VoiceLevel.BAR_COUNT) { 0f }
}

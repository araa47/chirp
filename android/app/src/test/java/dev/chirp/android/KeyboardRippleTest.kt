package dev.chirp.android

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Looper
import android.provider.Settings
import android.view.ContextThemeWrapper
import android.view.View
import android.widget.FrameLayout
import dev.chirp.android.ui.VoiceWaveformView
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(application = ChirpApplication::class, sdk = [37])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class KeyboardRippleTest {
    @Test fun `the keyboard shows quiet and loud levels before any words then clears when capture stops`() =
        withKeyboard { strip, meter, session ->
            val baseline = pixels(meter)
            session.sample(.35)
            idle()
            val quiet = pixels(meter)
            session.sample(.9)
            idle()
            val loud = pixels(meter)
            assertTrue(baseline > 0 && baseline < quiet && quiet < loud)
            assertEquals(View.IMPORTANT_FOR_ACCESSIBILITY_NO, meter.importantForAccessibility)
            session.end()
            session.sample(1.0)
            idle()
            assertEquals(0, pixels(meter))
            strip.show(StatusLine.FINISHING, "", true, true, false, false)
            assertEquals(View.GONE, meter.visibility)
        }

    @Test fun `reduced motion shows a steady mark that ignores further audio frames`() =
        withKeyboard(motion = 0f) { strip, meter, session ->
            val mark = pixels(meter)
            assertTrue("the steady recording mark is visible", mark > 0)
            assertFalse(strip.animating)
            session.sample(.9)
            idle()
            assertEquals(mark, pixels(meter))
            session.end()
            idle()
            assertEquals(0, pixels(meter))
        }

    private fun withKeyboard(motion: Float = 1f, test: (KeyboardStrip, VoiceWaveformView, VoiceLevel.Session) -> Unit) {
        val app = RuntimeEnvironment.getApplication()
        Settings.Global.putFloat(app.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, motion)
        val activity = Robolectric.buildActivity(Activity::class.java).setup()
        try {
            val strip = KeyboardStrip(ContextThemeWrapper(activity.get(), R.style.Theme_Chirp))
            val parent = FrameLayout(activity.get()).apply { addView(strip) }
            activity.get().setContentView(parent)
            val feed = VoiceLevel()
            strip.setVoiceLevel(feed)
            strip.show(StatusLine.CONNECTING, "", true, false, false, false)
            idle()
            val meter = (0 until strip.childCount).map(strip::getChildAt).filterIsInstance<VoiceWaveformView>().single()
            meter.layout(0, 0, 72, 48)
            assertEquals(0, pixels(meter))
            val session = feed.Session().apply { start() }
            idle()
            test(strip, meter, session)
        } finally {
            activity.pause().stop().destroy()
        }
    }

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()

    private fun pixels(meter: View): Int {
        val bitmap = Bitmap.createBitmap(72, 48, Bitmap.Config.ARGB_8888)
        meter.draw(Canvas(bitmap))
        return (0 until bitmap.height).sumOf { y ->
            (0 until bitmap.width).count { x -> (bitmap.getPixel(x, y) ushr 24) > 32 }
        }.also { bitmap.recycle() }
    }
}

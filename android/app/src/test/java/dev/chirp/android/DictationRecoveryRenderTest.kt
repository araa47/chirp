package dev.chirp.android

import android.app.Activity
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Looper
import android.text.InputType
import android.view.ContextThemeWrapper
import android.view.View
import android.view.inputmethod.EditorInfo
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.chirp.android.shell.HistoryScreen
import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Synthetic failed recordings only. Evidence is generated into the ignored build screenshot directory. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [37], qualifiers = "w411dp-h891dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DictationRecoveryRenderTest {
    @get:Rule val compose = createComposeRule()
    private val app get() = RuntimeEnvironment.getApplication()
    private fun write(bitmap: Bitmap, name: String) {
        File(System.getProperty("chirp.screenshots"), "dictation-recovery-$name.png").apply { parentFile.mkdirs() }
            .outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }
    private fun failure(history: DictationHistory, text: String?) {
        val recovery = RecoverySession(history, EditorInfo().apply { inputType = InputType.TYPE_CLASS_TEXT }, "Synthetic editor", true,
            io = { it() }, dispatch = { it() })
        recovery.configure(false, "default")
        lateinit var frame: (ByteArray) -> Boolean
        lateinit var done: (DictationStatus?) -> Unit
        recovery.wrap({ f, _, d -> frame = f; done = d; object : Capture { override fun start() {}; override fun stop() {} } }, { true }, {}, {})
        frame(byteArrayOf(1, 2))
        if (text == null) recovery.failure() else recovery.kept(text)
        recovery.finish(); done(null)
    }
    @Test fun `failed and partial History and app surfaces show recording recovery in light and dark`() {
        PrivateSession.set(false)
        android.provider.Settings.Global.putFloat(app.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
        val dark = mutableStateOf(false)
        val screen = mutableIntStateOf(0)
        val history = DictationHistory(app, SoftwareHistoryKeys(), SoftwareHistoryKeys()).apply { clear(); enable() }
        failure(history, null); failure(history, "Synthetic words received before the connection failed")
        var quick: QuickRig? = null
        var pad: Rig? = null
        compose.setContent { ChirpTheme(dark.value) {
            when (screen.intValue) {
                0 -> HistoryScreen(history)
                1 -> QuickDictateScreen(quick!!.model)
                else -> ScratchpadScreen(pad!!.model, {}, {}, {}, {})
            }
        } }
        compose.waitUntil(5000) { compose.onAllNodesWithText("Retry recording").fetchSemanticsNodes().size == 2 }
        for (night in listOf(false, true)) {
            compose.runOnIdle { dark.value = night }
            compose.onNodeWithText("Dictation failed — no text received").assertExists()
            compose.onNodeWithText("Synthetic words received before the connection failed").assertExists()
            write(compose.onRoot().captureToImage().asAndroidBitmap(), "history-${if (night) "dark" else "light"}")
        }
        compose.runOnIdle {
            quick = QuickRig(app, historyOn = true)
            quick!!.model.start(); quick!!.capture.frame(byteArrayOf(1, 2)); quick!!.wire.event(ServerEvent.Failure("engine"))
            shadowOf(Looper.getMainLooper()).idle(); screen.intValue = 1
        }
        for (night in listOf(false, true)) {
            compose.runOnIdle { dark.value = night }
            compose.onNodeWithText("Retry recording").assertIsDisplayed()
            compose.onNodeWithText("Check again").assertDoesNotExist()
            compose.onNodeWithText("Discard recording").assertIsDisplayed()
            write(compose.onRoot().captureToImage().asAndroidBitmap(), "quick-${if (night) "dark" else "light"}")
        }
        compose.runOnIdle {
            pad = Rig(app, historyOn = true)
            pad!!.model.start(); pad!!.capture.frame(byteArrayOf(1, 2)); pad!!.wire.event(ServerEvent.Failure("engine"))
            shadowOf(Looper.getMainLooper()).idle(); screen.intValue = 2
        }
        for (night in listOf(false, true)) {
            compose.runOnIdle { dark.value = night }
            compose.onNodeWithText("Retry recording").assertIsDisplayed()
            write(compose.onRoot().captureToImage().asAndroidBitmap(), "scratchpad-${if (night) "dark" else "light"}")
        }
    }
    @Test fun `floating panel and keyboard failure keep recovery controls beside the status`() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        for (night in listOf(false, true)) {
            val config = Configuration(app.resources.configuration).apply {
                uiMode = Configuration.UI_MODE_TYPE_NORMAL or if (night) Configuration.UI_MODE_NIGHT_YES else Configuration.UI_MODE_NIGHT_NO
            }
            val context = ContextThemeWrapper(activity.createConfigurationContext(config), R.style.Theme_Chirp)
            val panel = VoicePanel(context).apply {
                render(PanelModel(FloatingState.ERROR, status = ConnectionFailure.Kind.DOWN,
                    text = "Synthetic words received before the connection failed"), recoverable = true)
            }
            assertEquals("Retry recording", panel.retry.text.toString())
            draw(panel, 379, "floating-${if (night) "dark" else "light"}")
            val strip = KeyboardStrip(context).apply {
                show(StatusLine.ENGINE_HICCUP, "", false, false, false, false, notice = true)
                action.visibility = View.VISIBLE; action.text = context.getString(R.string.recovery_retry)
            }
            draw(strip, 411, "keyboard-${if (night) "dark" else "light"}")
        }
        activity.finish()
    }
    private fun draw(view: View, width: Int, name: String) {
        view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        view.layout(0, 0, width, view.measuredHeight)
        write(Bitmap.createBitmap(width, view.measuredHeight.coerceAtLeast(1), Bitmap.Config.ARGB_8888).also { view.draw(Canvas(it)) }, name)
    }
}

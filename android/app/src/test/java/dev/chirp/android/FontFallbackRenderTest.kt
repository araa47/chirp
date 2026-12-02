package dev.chirp.android

import android.graphics.Bitmap
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.unit.dp
import dev.chirp.android.ui.ChirpTheme
import dev.chirp.android.ui.ChirpTokens
import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Inter covers Latin, Greek and Cyrillic; dictated text in other scripts falls back to the system font per glyph.
 * This renders one synthetic note with Latin, Greek, Cyrillic, CJK and Arabic lines in the note styles, light and dark,
 * as PR evidence (the review artifact is gitignored). Robolectric carries only a few system fonts, so missing glyphs
 * here are a limit of the test environment: the emulator sweep is the check for real fallback.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [37], qualifiers = "w411dp-h900dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class FontFallbackRenderTest {
    @get:Rule val compose = createComposeRule()
    private val night = mutableStateOf(false)

    @Test fun `a note with Latin, Greek, Cyrillic, CJK and Arabic lines renders in light and dark`() {
        compose.setContent {
            ChirpTheme(night.value) {
                Surface(Modifier.testTag("note"), color = MaterialTheme.colorScheme.background) {
                    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("Synthetic mixed-script note", style = ChirpTokens.noteTitle)
                        Text("Today", style = ChirpTokens.sectionHeader)
                        Text("Latin: the beta goes to ten design partners on Friday, 12:30.", style = MaterialTheme.typography.bodyLarge)
                        Text("Ελληνικά: η δοκιμή ξεκινά αύριο το πρωί.", style = MaterialTheme.typography.bodyLarge)
                        Text("Кириллица: пробный запуск назначен на пятницу.", style = MaterialTheme.typography.bodyLarge)
                        Text("日本語: 来週の金曜日にベータ版を公開します。", style = MaterialTheme.typography.bodyLarge)
                        Text("中文：测试版将在周五发布给十位设计伙伴。", style = MaterialTheme.typography.bodyLarge)
                        Text("한국어: 베타는 금요일에 출시됩니다.", style = MaterialTheme.typography.bodyLarge)
                        Text("العربية: سيصدر الإصدار التجريبي يوم الجمعة.", style = MaterialTheme.typography.bodyLarge)
                    }
                }
            }
        }
        val out = File(System.getProperty("chirp.screenshots") ?: "build/screenshots").apply { mkdirs() }
        for (dark in listOf(false, true)) {
            compose.runOnIdle { night.value = dark }
            compose.waitForIdle()
            val bitmap = compose.onNodeWithTag("note").captureToImage().asAndroidBitmap()
            assertTrue("render has content", bitmap.width > 0 && bitmap.height > 0)
            File(out, "note-mixed-scripts-${if (dark) "dark" else "light"}.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        }
    }
}

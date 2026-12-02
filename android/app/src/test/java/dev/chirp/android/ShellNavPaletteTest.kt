package dev.chirp.android

import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import dev.chirp.android.shell.AppShell
import dev.chirp.android.shell.ShellTab
import dev.chirp.android.ui.ChirpTheme
import kotlin.math.abs
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Option 1's chrome on the shell's navigation: Notes Home keeps the bottom bar on every display (cover and inner) and
 * it wears the Home chrome (#232322, the tile fill, against the card #161616); other destinations keep the Pond scheme
 * and adapt to the rail. Dark mode here because it separates the two palettes by more than rendering noise.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [37])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ShellNavPaletteTest {
    @get:Rule val compose = createComposeRule()
    private val dark = mutableStateOf(true)
    private val tab = mutableStateOf(ShellTab.Notes)

    private fun start() {
        compose.setContent {
            ChirpTheme(dark.value) {
                AppShell(tab.value, { tab.value = it }) { Text(it.label) }
            }
        }
        compose.waitForIdle()
    }

    private fun assertPixel(x: Int, y: Int, expected: Long, name: String) {
        val pixel = compose.onRoot().captureToImage().asAndroidBitmap().getPixel(x, y).toLong() and 0xFFFFFF
        val error = maxOf(
            abs((pixel shr 16 and 255) - (expected shr 16 and 255)),
            abs((pixel shr 8 and 255) - (expected shr 8 and 255)),
            abs((pixel and 255) - (expected and 255)),
        )
        assertTrue("$name: got ${pixel.toString(16)}, wanted ${expected.toString(16)}", error <= 8)
    }

    private fun bottomBar() {
        start()
        val bar = compose.onRoot().captureToImage().asAndroidBitmap()
        // Just inside the bar's start and bottom edges, clear of every tab's pill and label.
        assertPixel(6, bar.height - 4, 0x232322, "Notes Home chrome")
        compose.runOnIdle { tab.value = ShellTab.History }
        compose.waitForIdle()
        assertPixel(6, bar.height - 4, 0x161616, "History surfaceContainer (card)")
    }

    private fun rail() {
        start()
        val bar = compose.onRoot().captureToImage().asAndroidBitmap()
        // Home keeps the bottom bar even on the inner display: chrome at the bottom edge, plain black background at the start.
        assertPixel(6, bar.height - 4, 0x232322, "Notes Home bottom bar chrome")
        assertPixel(4, bar.height / 2, 0x000000, "no rail beside Home")
        compose.runOnIdle { tab.value = ShellTab.History }
        compose.waitForIdle()
        // History adapts to the rail: the card surface (#161616) down the start edge, and no bar across the bottom.
        assertPixel(4, bar.height / 2, 0x161616, "History rail surface")
        assertPixel(bar.width / 2, bar.height - 4, 0x000000, "no bottom bar under the rail layout")
    }

    @Test @Config(qualifiers = "w411dp-h891dp-mdpi") fun `the bottom bar wears the board chrome on Notes Home and Pond elsewhere`() = bottomBar()

    @Test @Config(qualifiers = "w840dp-h900dp-mdpi") fun `the rail wears the board chrome on Notes Home and Pond elsewhere`() = rail()
}

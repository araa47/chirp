package dev.chirp.android

import android.content.Context
import androidx.core.content.edit
import dev.chirp.android.ui.ChirpRoles
import dev.chirp.android.ui.PondDark
import dev.chirp.android.ui.PondLight
import dev.chirp.android.ui.chirpRoles
import androidx.compose.ui.graphics.toArgb
import dev.chirp.android.ui.ripplePeriod
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.RuntimeEnvironment
import kotlin.math.abs

/** The Pond tokens (spec §C), checked the WCAG way like the Mac suite's theme tests. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [37])
class ChirpThemeTest {
    @Test fun `system bar icons contrast with light and dark app surfaces`() {
        val application = RuntimeEnvironment.getApplication()
        for (night in listOf(false, true)) {
            val configuration = android.content.res.Configuration(application.resources.configuration).apply {
                uiMode = (uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK.inv()) or
                    if (night) android.content.res.Configuration.UI_MODE_NIGHT_YES else android.content.res.Configuration.UI_MODE_NIGHT_NO
            }
            val context = android.view.ContextThemeWrapper(application.createConfigurationContext(configuration), R.style.Theme_Chirp)
            val attributes = context.obtainStyledAttributes(intArrayOf(android.R.attr.windowLightStatusBar, android.R.attr.windowLightNavigationBar))
            try {
                assertEquals("status icons, night=$night", !night, attributes.getBoolean(0, night))
                assertEquals("navigation icons, night=$night", !night, attributes.getBoolean(1, night))
            } finally { attributes.recycle() }
        }
    }

    private fun luminance(argb: Long): Double {
        fun lin(v: Double) = if (v <= 0.03928) v / 12.92 else Math.pow((v + 0.055) / 1.055, 2.4)
        val r = ((argb shr 16) and 0xFF) / 255.0
        val g = ((argb shr 8) and 0xFF) / 255.0
        val b = (argb and 0xFF) / 255.0
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    private fun contrast(a: Long, b: Long): Double {
        val (x, y) = luminance(a) to luminance(b)
        return (maxOf(x, y) + 0.05) / (minOf(x, y) + 0.05)
    }

    /** A translucent wash composited over [under], as an opaque 0xRRGGBB. */
    private fun over(wash: Long, alpha: Double, under: Long): Long {
        fun ch(shift: Int) = Math.round(((wash shr shift) and 0xFF) * alpha + ((under shr shift) and 0xFF) * (1 - alpha)).toLong()
        return (ch(16) shl 16) or (ch(8) shl 8) or ch(0)
    }

    private fun rgb(color: androidx.compose.ui.graphics.Color) = (color.toArgb().toLong() and 0xFFFFFF)

    /** The spec §2.3 pairings, light then dark, on the surfaces each one is measured on. */
    @Test fun `the design-system pairings meet their WCAG ratios in light and dark`() {
        for (night in listOf(false, true)) {
            val scheme = if (night) PondDark else PondLight
            val roles = chirpRoles(night)
            val bg = rgb(scheme.background); val card = rgb(scheme.surface); val tile = rgb(scheme.surfaceContainerHigh)
            val washAlpha = if (night) 0.10 else 0.06
            val washBase = if (night) 0xFFFFFFL else 0x000000L
            val inkWashCard = over(washBase, washAlpha, card); val inkWashBg = over(washBase, washAlpha, bg)
            val tintWash = rgb(scheme.primaryContainer)
            val text = listOf(bg, card, tile, inkWashCard, inkWashBg, tintWash)
            fun check(name: String, fg: Long, min: Double, vararg on: Long) {
                for (surface in on) assertTrue("$name night=$night on ${surface.toString(16)}: ${contrast(fg, surface)}", contrast(fg, surface) >= min)
            }
            check("ink", rgb(scheme.onSurface), 4.5, *text.toLongArray())
            check("body", rgb(roles.body), 4.5, *text.toLongArray())
            check("inkMuted", rgb(scheme.onSurfaceVariant), 4.5, *text.toLongArray())
            check("lily", rgb(roles.lily), 4.5, *text.toLongArray())
            check("record", rgb(roles.record), 4.5, *text.toLongArray())
            check("moon", rgb(roles.moon), 4.5, bg, card, tile, inkWashCard, over(0xC98A10L, 0.15, card))
            check("ink on moonFill", rgb(androidx.compose.ui.graphics.Color(if (night) 0xFFFFFFFF else 0xFF000000)), 4.5, rgb(roles.moonFill))
            check("onMoonFill on moonFill", rgb(roles.onMoonFill), 4.5, rgb(roles.moonFill))
            check("onRecord on record", rgb(roles.onRecord), 4.5, rgb(roles.record))
            check("onPrimary on primary", rgb(scheme.onPrimary), 4.5, rgb(scheme.primary))
            check("warn ink", rgb(roles.warnInk), 4.5, rgb(roles.warnBg))
            check("onErrorContainer", rgb(scheme.onErrorContainer), 4.5, rgb(scheme.errorContainer))
            check("onTertiaryContainer", rgb(scheme.onTertiaryContainer), 4.5, rgb(scheme.tertiaryContainer))
            // Non-text UI needs 3:1: the switch's on-track, control outlines and the record dot.
            check("lily track", rgb(roles.lily), 3.0, card, bg)
            check("outline", rgb(scheme.outline), 3.0, card, bg, tile)
            check("record dot", rgb(roles.record), 3.0, bg, card, tile)
            // Initials on an accent disc use onAccent, ≥4.5:1.
            roles.accents.forEachIndexed { i, accent -> check("onAccent $i", rgb(roles.onAccents[i]), 4.5, rgb(accent)) }
        }
    }

    @Test fun `ink is the single tint and the Black and white schemes carry the table values`() {
        assertEquals(0xFF000000.toInt(), PondLight.primary.toArgb())
        assertEquals(0xFFFFFFFF.toInt(), PondDark.primary.toArgb())
        assertEquals(0xFFEDEDED.toInt(), PondLight.primaryContainer.toArgb())
        assertEquals(0xFF000000.toInt(), PondLight.onPrimaryContainer.toArgb())
        assertEquals(0xFF323232.toInt(), PondDark.primaryContainer.toArgb())
        assertEquals(0xFFFFFFFF.toInt(), PondDark.onPrimaryContainer.toArgb())
        assertEquals(0xFFF3F3F1.toInt(), PondLight.background.toArgb())
        assertEquals(0xFF000000.toInt(), PondDark.background.toArgb())
        assertEquals(0xFFFFFFFF.toInt(), PondLight.surface.toArgb())
        assertEquals(0xFF161616.toInt(), PondDark.surface.toArgb())
        assertEquals(0xFF646462.toInt(), PondLight.onSurfaceVariant.toArgb())
        assertEquals(0xFF9B9B98.toInt(), PondDark.onSurfaceVariant.toArgb())
        assertEquals(0xFFF0F0F0.toInt(), PondLight.secondaryContainer.toArgb())
        assertEquals(0xFF2D2D2D.toInt(), PondDark.secondaryContainer.toArgb())
        assertEquals(androidx.compose.ui.graphics.Color.Transparent, PondLight.surfaceTint)
        assertEquals(androidx.compose.ui.graphics.Color.Transparent, PondDark.surfaceTint)
    }

    @Test fun `brand roles stay fixed per mode and match the scheme's error role`() {
        assertEquals(ChirpRoles.Light, chirpRoles(night = false))
        assertEquals(ChirpRoles.Dark, chirpRoles(night = true))
        assertEquals(ChirpRoles.Light.record.toArgb(), PondLight.error.toArgb())
        assertEquals(ChirpRoles.Dark.record.toArgb(), PondDark.error.toArgb())
        assertEquals(ChirpRoles.Light.onRecord.toArgb(), PondLight.onError.toArgb())
        assertEquals(ChirpRoles.Dark.onRecord.toArgb(), PondDark.onError.toArgb())
        assertEquals(0xFF000000.toInt(), ChirpRoles.Light.koiDecor.toArgb())
        assertEquals(0xFFFFFFFF.toInt(), ChirpRoles.Dark.koiDecor.toArgb())
        assertEquals(0xFF1B6E30.toInt(), ChirpRoles.Light.lily.toArgb())
        assertEquals(0xFF5FD27A.toInt(), ChirpRoles.Dark.lily.toArgb())
        assertEquals(0xFF7A5200.toInt(), ChirpRoles.Light.moon.toArgb())
        assertEquals(0xFFEAD3A4.toInt(), ChirpRoles.Light.moonFill.toArgb())
        assertEquals(0xFF69532A.toInt(), ChirpRoles.Dark.moonFill.toArgb())
        assertEquals(8, ChirpRoles.Light.accents.size); assertEquals(8, ChirpRoles.Dark.accents.size)
        assertEquals(0xFFA46F3C.toInt(), ChirpRoles.Light.accents[0].toArgb())
        assertEquals(0xFFC98A10.toInt(), ChirpRoles.Light.accents[7].toArgb())
        assertEquals(0xFF7D95FF.toInt(), ChirpRoles.Dark.accents[3].toArgb())
    }

    @Test fun `speaker slots are accents one to seven, and the eighth is neutral rather than the AI saffron`() {
        for (night in listOf(false, true)) {
            val roles = chirpRoles(night)
            for (slot in 0 until 7) assertEquals(roles.accents[slot], dev.chirp.android.SpeakerColors.of(slot, night))
            assertNotEquals(roles.accents[7], dev.chirp.android.SpeakerColors.of(7, night))
            assertEquals((if (night) PondDark else PondLight).onSurfaceVariant, dev.chirp.android.SpeakerColors.of(7, night))
        }
    }

    @Test fun `type roles use the bundled Inter at the spec sizes, and no note title is serif`() {
        val type = dev.chirp.android.ui.ChirpTokens.typography
        assertEquals(dev.chirp.android.ui.Inter, type.bodyLarge.fontFamily)
        assertEquals(34f, type.displaySmall.fontSize.value); assertEquals(androidx.compose.ui.text.font.FontWeight.Bold, type.displaySmall.fontWeight)
        assertEquals(28f, type.headlineSmall.fontSize.value)
        assertEquals(16f, type.bodyLarge.fontSize.value); assertEquals(23f, type.bodyLarge.lineHeight.value)
        assertEquals(13f, type.bodySmall.fontSize.value)
        assertEquals(dev.chirp.android.ui.Inter, dev.chirp.android.ui.ChirpTokens.noteTitle.fontFamily)
        assertEquals(androidx.compose.ui.text.font.FontWeight.Bold, dev.chirp.android.ui.ChirpTokens.noteTitle.fontWeight)
        assertEquals(dev.chirp.android.ui.Inter, dev.chirp.android.ui.ChirpTokens.sectionHeader.fontFamily)
        assertEquals(0.02, dev.chirp.android.ui.ChirpTokens.eyebrow.letterSpacing.value.toDouble(), 1e-6)
    }

    @Test fun `radii follow the grid`() {
        val tokens = dev.chirp.android.ui.ChirpTokens
        fun dp(shape: androidx.compose.foundation.shape.CornerBasedShape) = shape.topStart.toPx(androidx.compose.ui.geometry.Size(100f, 100f), androidx.compose.ui.unit.Density(1f))
        assertEquals(18f, dp(tokens.group)); assertEquals(14f, dp(tokens.tile)); assertEquals(12f, dp(tokens.field)); assertEquals(22f, dp(tokens.dialog))
        assertEquals(18f, dp(tokens.shapes.large)); assertEquals(14f, dp(tokens.shapes.medium)); assertEquals(12f, dp(tokens.shapes.small)); assertEquals(6f, dp(tokens.shapes.extraSmall))
    }

    @Test fun `absent earlier choice starts on Pond, explicit choices are kept`() {
        val context = RuntimeEnvironment.getApplication()
        val prefs = context.getSharedPreferences(SettingsStore.FILE, Context.MODE_PRIVATE)
        val store = { SettingsStore(context) }
        prefs.edit { clear() }
        assertEquals(AppColour.POND, store().appColour)
        prefs.edit { clear().putBoolean("dynamic_color", true) }
        assertEquals("an explicit wallpaper choice is kept", AppColour.DYNAMIC, store().appColour)
        assertFalse("the pre-Pond key is migrated away", prefs.contains("dynamic_color"))
        prefs.edit { clear().putBoolean("dynamic_color", false) }
        assertEquals("an explicit Chirp-scheme choice becomes Pond", AppColour.POND, store().appColour)
        assertFalse(prefs.contains("dynamic_color"))
        prefs.edit { clear().putString("app_colours", "DYNAMIC") }
        assertEquals(AppColour.DYNAMIC, store().appColour)
    }

    @Test fun `ripple period shrinks from 1,6 s at silence to 0,6 s at peak`() {
        assertTrue(abs(ripplePeriod(0f) - 1.6f) < 1e-6)
        assertTrue(abs(ripplePeriod(1f) - 0.6f) < 1e-6)
        assertTrue(ripplePeriod(0.8f) < ripplePeriod(0.2f))
        assertTrue(abs(ripplePeriod(2f) - 0.6f) < 1e-6)
    }
}

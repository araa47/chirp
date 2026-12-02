package dev.chirp.android.ui

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import android.graphics.Typeface
import androidx.core.content.res.ResourcesCompat
import androidx.compose.ui.res.stringResource
import dev.chirp.android.AppColour
import dev.chirp.android.R
import dev.chirp.android.SettingsStore

/**
 * The Black & white palette (design-system spec §2.2): warm-grey grouped surfaces with white cards (true black and
 * `#161616` in dark), and **ink as the single tint** (`primary`, selection, primary buttons, focus). The names stay
 * `Pond*` because ~200 call sites read them; the values are the new table. Green, red and saffron are roles in
 * [ChirpRoles], never `primary`.
 */
internal val PondDark = darkColorScheme(
    primary = Color(0xFFFFFFFF), onPrimary = Color(0xFF000000),
    primaryContainer = Color(0xFF323232), onPrimaryContainer = Color(0xFFFFFFFF),
    secondary = Color(0xFF9B9B98), onSecondary = Color(0xFF000000),
    secondaryContainer = Color(0xFF2D2D2D), onSecondaryContainer = Color(0xFFFFFFFF),
    tertiary = Color(0xFFF0B74A), onTertiary = Color(0xFF000000),
    tertiaryContainer = Color(0xFF3A2A10), onTertiaryContainer = Color(0xFFFFB65A),
    surface = Color(0xFF161616), onSurface = Color(0xFFFFFFFF),
    surfaceVariant = Color(0xFF232322), onSurfaceVariant = Color(0xFF9B9B98),
    surfaceContainerLowest = Color(0xFF000000), surfaceContainerLow = Color(0xFF000000),
    surfaceContainer = Color(0xFF161616), surfaceContainerHigh = Color(0xFF232322), surfaceContainerHighest = Color(0xFF2E2E2C),
    background = Color(0xFF000000), onBackground = Color(0xFFFFFFFF),
    outline = Color(0xFF9B9B98), outlineVariant = Color(0xFF373737),
    error = Color(0xFFFF6B6B), onError = Color(0xFF000000),
    errorContainer = Color(0xFF3D1416), onErrorContainer = Color(0xFFFF8A8A),
    inverseSurface = Color(0xFFFFFFFF), inverseOnSurface = Color(0xFF000000), inversePrimary = Color(0xFF000000),
    surfaceTint = Color.Transparent,
)
internal val PondLight = lightColorScheme(
    primary = Color(0xFF000000), onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFEDEDED), onPrimaryContainer = Color(0xFF000000),
    secondary = Color(0xFF646462), onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFF0F0F0), onSecondaryContainer = Color(0xFF000000),
    tertiary = Color(0xFF7A5200), onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFFBECD8), onTertiaryContainer = Color(0xFF9A4A00),
    surface = Color(0xFFFFFFFF), onSurface = Color(0xFF000000),
    surfaceVariant = Color(0xFFF3F3F1), onSurfaceVariant = Color(0xFF646462),
    surfaceContainerLowest = Color(0xFFFFFFFF), surfaceContainerLow = Color(0xFFF3F3F1),
    surfaceContainer = Color(0xFFFFFFFF), surfaceContainerHigh = Color(0xFFF3F3F1), surfaceContainerHighest = Color(0xFFE6E6E3),
    background = Color(0xFFF3F3F1), onBackground = Color(0xFF000000),
    outline = Color(0xFF646462), outlineVariant = Color(0xFFE0E0E0),
    error = Color(0xFFC4141F), onError = Color(0xFFFFFFFF),
    errorContainer = Color(0xFFFBE4E2), onErrorContainer = Color(0xFFA8101A),
    inverseSurface = Color(0xFF000000), inverseOnSurface = Color(0xFFFFFFFF), inversePrimary = Color(0xFFFFFFFF),
    surfaceTint = Color.Transparent,
)

/**
 * Roles that stay fixed even under "Match wallpaper" dynamic colour, where the scheme's roles follow the wallpaper
 * (spec §2.2, "Android" column). Token names are the old ones with new meanings:
 * - `record`: the record/stop dot, errors and destructive actions (red); `onRecord` is what sits on it.
 * - `moon`: AI/polish *text* (a darkened saffron in light); `moonFill` the opaque saffron wash behind it with
 *   `onMoonFill` (always ink) on top.
 * - `koiDecor`: the Ripple rings, now ink (drawn at 35% alpha or less).
 * - `lily`: success, Connected, decisions and the switch's on-track (green).
 * - `body` long-form text, `faint` decoration (never text), `track` meters and the switch off-track,
 *   `inkWash` and `border` translucent washes (the scheme's `secondaryContainer`/`outlineVariant` are their opaque values),
 *   `segThumb` the segmented control's thumb, `focus` the focus ring, `glass` the 94%-alpha bar/toast fill,
 *   `warnBg`/`warnInk` the warning banner.
 * - [accents] are category colours in palette order (camel, oxblood, olive, cobalt, blush, sage, stone, saffron):
 *   fills, dots and washes, never text; [onAccents] is what reads on a disc of the same index.
 */
internal data class ChirpRoles(
    val record: Color, val moon: Color, val moonFill: Color, val koiDecor: Color, val lily: Color,
    val onRecord: Color, val onMoonFill: Color, val body: Color, val faint: Color, val track: Color,
    val inkWash: Color, val border: Color, val segThumb: Color, val focus: Color, val glass: Color,
    val warnBg: Color, val warnInk: Color, val accents: List<Color>, val onAccents: List<Color>,
) {
    companion object {
        val Light = ChirpRoles(
            record = Color(0xFFC4141F), moon = Color(0xFF7A5200), moonFill = Color(0xFFEAD3A4),
            koiDecor = Color(0xFF000000), lily = Color(0xFF1B6E30),
            onRecord = Color(0xFFFFFFFF), onMoonFill = Color(0xFF000000), body = Color(0xFF2B2B2B),
            faint = Color(0xFFB3B3B0), track = Color(0xFFE6E6E3),
            inkWash = Color(0x0F000000), border = Color(0x1F000000), segThumb = Color(0xFFFFFFFF),
            focus = Color(0x73000000), glass = Color(0xF0F3F3F1),
            warnBg = Color(0xFFFBECD8), warnInk = Color(0xFF9A4A00),
            accents = listOf(0xFFA46F3C, 0xFF7C1D2B, 0xFF5A6230, 0xFF2446CF, 0xFFD99A8A, 0xFF7F9B78, 0xFF8B8478, 0xFFC98A10).map(::Color),
            onAccents = listOf(0xFF000000, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFF000000, 0xFF000000, 0xFF000000, 0xFF000000).map(::Color))
        val Dark = ChirpRoles(
            record = Color(0xFFFF6B6B), moon = Color(0xFFF0B74A), moonFill = Color(0xFF69532A),
            koiDecor = Color(0xFFFFFFFF), lily = Color(0xFF5FD27A),
            onRecord = Color(0xFF000000), onMoonFill = Color(0xFFFFFFFF), body = Color(0xFFE3E3E1),
            faint = Color(0xFF4A4A48), track = Color(0xFF2E2E2C),
            inkWash = Color(0x1AFFFFFF), border = Color(0x24FFFFFF), segThumb = Color(0xFF3C3C3A),
            focus = Color(0x8CFFFFFF), glass = Color(0xF0000000),
            warnBg = Color(0xFF3A2A10), warnInk = Color(0xFFFFB65A),
            accents = listOf(0xFFD3A271, 0xFFE0697A, 0xFFB1BA74, 0xFF7D95FF, 0xFFF0BFB1, 0xFFA9C3A2, 0xFFB8B0A3, 0xFFF0B74A).map(::Color),
            onAccents = List(8) { Color(0xFF000000) })
    }
}

/** The fixed brand roles for the current dark/light mode; read this, never the scheme, under dynamic colour. */
internal val LocalChirpRoles = staticCompositionLocalOf { ChirpRoles.Light }

/** The fixed brand roles outside Compose (the floating mic panel and the keyboard strip fallback). */
internal fun chirpRoles(night: Boolean): ChirpRoles = if (night) ChirpRoles.Dark else ChirpRoles.Light

/**
 * The Notes Home palette, now aliases over the tokens (spec §4.3): `surface` the card, `chrome` the tile fill, `rule` the
 * hairline (opaque on the card), `ink`, `muted`, and the Record button is the screen's one filled ink button
 * (`record` = ink, `onRecord` = on-tint; the red dot lives in its glyph). Scoped to the Notes library, its chrome and the
 * shell navigation in the default theme, so the editor, HUD, recording overlays and the keyboard keep the scheme.
 */
internal data class HomePalette(
    val surface: Color, val chrome: Color, val rule: Color, val ink: Color, val muted: Color,
    val record: Color, val onRecord: Color,
) {
    companion object {
        val Light = HomePalette(
            surface = PondLight.surface, chrome = PondLight.surfaceContainerHigh, rule = PondLight.outlineVariant,
            ink = PondLight.onSurface, muted = PondLight.onSurfaceVariant, record = PondLight.primary, onRecord = PondLight.onPrimary)
        val Dark = HomePalette(
            surface = PondDark.surface, chrome = PondDark.surfaceContainerHigh, rule = PondDark.outlineVariant,
            ink = PondDark.onSurface, muted = PondDark.onSurfaceVariant, record = PondDark.primary, onRecord = PondDark.onPrimary)
    }
}

/** The Home palette for the mounted theme, whatever colour scheme (Pond or wallpaper) the rest of the app carries. */
internal val LocalHomePalette = staticCompositionLocalOf { HomePalette.Light }

@Composable
internal fun homePalette(): HomePalette = if (MaterialTheme.colorScheme.background.luminance() < 0.5f) HomePalette.Dark else HomePalette.Light

/** The live "App colours" choice (Pond or Match wallpaper); "Match wallpaper" keeps the system scheme everywhere. */
internal val LocalAppColour = staticCompositionLocalOf { AppColour.POND }

/**
 * Inter 4.1 (SIL OFL 1.1), bundled as a resource, never downloaded. Each entry pins a weight on the variable font;
 * the same file backs `@font/inter` for Views and the theme. Latin, Greek and Cyrillic are Inter's; other scripts
 * fall back to the system font per glyph.
 */
internal val Inter = FontFamily(
    Font(R.font.inter_variable, FontWeight.Normal, variationSettings = FontVariation.Settings(FontVariation.weight(400))),
    Font(R.font.inter_variable, FontWeight.Medium, variationSettings = FontVariation.Settings(FontVariation.weight(500))),
    Font(R.font.inter_variable, FontWeight.SemiBold, variationSettings = FontVariation.Settings(FontVariation.weight(600))),
    Font(R.font.inter_variable, FontWeight.Bold, variationSettings = FontVariation.Settings(FontVariation.weight(700))),
    Font(R.font.inter_variable_italic, FontWeight.Normal, FontStyle.Italic, variationSettings = FontVariation.Settings(FontVariation.weight(400))),
    Font(R.font.inter_variable_italic, FontWeight.Medium, FontStyle.Italic, variationSettings = FontVariation.Settings(FontVariation.weight(500))),
    Font(R.font.inter_variable_italic, FontWeight.SemiBold, FontStyle.Italic, variationSettings = FontVariation.Settings(FontVariation.weight(600))),
    Font(R.font.inter_variable_italic, FontWeight.Bold, FontStyle.Italic, variationSettings = FontVariation.Settings(FontVariation.weight(700))),
)

/** The Inter [android.graphics.Typeface] at [weight] for View-based surfaces (the floating mic panel, the keyboard strip). */
internal fun Context.interTypeface(weight: Int = 400): Typeface {
    val family = ResourcesCompat.getFont(this, R.font.inter) ?: Typeface.DEFAULT
    return Typeface.create(family, weight, false)
}

/** Shape and type tokens shared by every Chirp screen (spec §3). */
internal object ChirpTokens {
    /** extraSmall = control 6 (keycaps), small = field 12, medium = tile 14, large = card 18, extraLarge = sheet 28. */
    val shapes = Shapes(extraSmall = RoundedCornerShape(6.dp), small = RoundedCornerShape(12.dp),
        medium = RoundedCornerShape(14.dp), large = RoundedCornerShape(18.dp), extraLarge = RoundedCornerShape(28.dp))
    /** Outer corners of a [SettingsGroup] (the card, 18); rows inside keep [Shapes.extraSmall]. */
    val group = RoundedCornerShape(18.dp)
    /** Tiles, selector cards, inset blocks, callouts and banners inside a card: 14. */
    val tile = RoundedCornerShape(14.dp)
    /** Search and text fields, editor boxes: 12. */
    val field = RoundedCornerShape(12.dp)
    /** Custom dialogs and `AlertDialog`: 22. */
    val dialog = RoundedCornerShape(22.dp)
    /** Toasts: 16. */
    val toast = RoundedCornerShape(16.dp)
    private fun style(size: Int, line: Int, weight: FontWeight, tracking: Double = 0.0) =
        TextStyle(fontFamily = Inter, fontSize = size.sp, lineHeight = line.sp, fontWeight = weight, letterSpacing = tracking.em)
    val typography = Typography().run {
        copy(
            displayLarge = displayLarge.copy(fontFamily = Inter), displayMedium = displayMedium.copy(fontFamily = Inter),
            displaySmall = style(34, 40, FontWeight.Bold, -0.025),
            headlineLarge = headlineLarge.copy(fontFamily = Inter), headlineMedium = headlineMedium.copy(fontFamily = Inter),
            headlineSmall = style(28, 34, FontWeight.Bold, -0.02),
            titleLarge = style(20, 26, FontWeight.Bold, -0.01),
            titleMedium = style(17, 22, FontWeight.SemiBold),
            titleSmall = titleSmall.copy(fontFamily = Inter),
            bodyLarge = style(16, 23, FontWeight.Normal),
            bodyMedium = bodyMedium.copy(fontFamily = Inter),
            bodySmall = style(13, 18, FontWeight.Normal),
            labelLarge = style(16, 20, FontWeight.SemiBold),
            labelMedium = style(13, 16, FontWeight.SemiBold),
            labelSmall = labelSmall.copy(fontFamily = Inter),
        )
    }
    /** A note title: Inter bold (spec §3.1; it was the device serif), for note titles. */
    val noteTitle = TextStyle(fontFamily = Inter, fontSize = 28.sp, lineHeight = 34.sp, fontWeight = FontWeight.Bold)
    /** A library section header ("Today", "Recording"): Inter bold. */
    val sectionHeader = TextStyle(fontFamily = Inter, fontSize = 20.sp, lineHeight = 25.sp, fontWeight = FontWeight.Bold)
    /** The group label above a card: 12/16 semibold, +0.02em, muted. Uppercase it in code (`uppercase()`), not here. */
    val eyebrow = TextStyle(fontFamily = Inter, fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.SemiBold, letterSpacing = 0.02.em)
    /** Timer readouts: tabular digits, so the numbers don't jitter as they tick. */
    val timer = TextStyle(fontFamily = Inter, fontSize = 15.sp, lineHeight = 20.sp, fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum")
    val timerSmall = TextStyle(fontFamily = Inter, fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum")
    /** IDs, keys, pairing codes and diagnostics. */
    val mono = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium)
}

/** Pond (the default) or wallpaper colours (minSdk 31, so always available) when "App colours" says so. */
internal fun chirpColorScheme(context: Context, dark: Boolean, colour: AppColour = SettingsStore(context).appColour): ColorScheme = when {
    colour == AppColour.DYNAMIC && dark -> dynamicDarkColorScheme(context)
    colour == AppColour.DYNAMIC -> dynamicLightColorScheme(context)
    dark -> PondDark
    else -> PondLight
}

@Composable
internal fun ChirpTheme(dark: Boolean = isSystemInDarkTheme(), colour: AppColour = rememberAppColour(), content: @Composable () -> Unit) {
    val context = LocalContext.current
    val colors = remember(context, dark, colour) { chirpColorScheme(context, dark, colour) }
    // MotionScheme.expressive() and MaterialExpressiveTheme are not public in material3 1.4.0 (BOM 2026.09.00); standard motion until they are.
    CompositionLocalProvider(LocalChirpRoles provides if (dark) ChirpRoles.Dark else ChirpRoles.Light,
        LocalAppColour provides colour) {
        MaterialTheme(colorScheme = colors, shapes = ChirpTokens.shapes, typography = ChirpTokens.typography, content = content)
    }
}

/** Follows the "App colours" choice live, so switching it restyles the open screen. */
@Composable
private fun rememberAppColour(): AppColour {
    val context = LocalContext.current
    val store = remember(context) { SettingsStore(context) }
    var colour by remember(store) { mutableStateOf(store.appColour) }
    DisposableEffect(store) {
        val prefs = context.getSharedPreferences(SettingsStore.FILE, Context.MODE_PRIVATE)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> colour = store.appColour }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return colour
}

@Composable
internal fun AppColoursSettings() {
    val context = LocalContext.current
    val store = remember { SettingsStore(context) }
    var colour by remember { mutableStateOf(store.appColour) }
    val dynamic = stringResource(R.string.settings_colour_dynamic)
    val pond = stringResource(R.string.settings_colour_pond)
    SettingsGroup(stringResource(R.string.settings_app_colours)) {
        SettingsItem {
            ChoiceChips(listOf(AppColour.POND, AppColour.DYNAMIC), colour, { if (it == AppColour.DYNAMIC) dynamic else pond }) {
                colour = it; store.appColour = it
            }
        }
    }
}

import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// The Pond design system (#151 §C) on iOS: the same token names and values as the Mac's
// `ChirpUI/Theme.swift` and Android's `ui/ChirpTheme.kt`, so the three apps read as one product.
//
// This file imports SwiftUI/UIKit only (never ChirpCore), so the widget extension can compile it in
// directly. The AppKit branch exists only so the package's tests build and run on the Mac host.

/// The Pond colour tokens as dynamic light/dark colours: `Color.chirp.koi`, `Color.chirp.surface`, …
///
/// Black and white with warm-grey surfaces (#404): **ink is the single tint**. `koi` is ink (black in light,
/// white in dark) and is never a status; green (`lily`), red (`record`) and saffron (`moon`) mean signed
/// values, risk and AI/polish; the eight category accents are fills (dots, discs, washes), never text.
/// Token names stay from the orange era, and each doc comment says what the token is now.
///
/// Body text keeps `.primary`/`.secondary`, so Increase Contrast still works; these tokens cover the
/// brand surfaces and accents the system has no equivalent for. System controls pick ink up from the
/// app's `AccentColor` asset.
public enum ChirpColor {
    public typealias RGB = (r: Double, g: Double, b: Double)

    static func hex(_ value: UInt32) -> RGB {
        (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// Every token's light and dark values, so the tests can pin them to the #404 table and check contrast.
    /// Translucent tokens (`border`, `inkWash`, `focus`) list their base colour here and their opacity in
    /// the `…Opacity` pairs; composite them over a surface to measure them.
    public enum Pond {
        /// Screen backgrounds (`--bg`), including Form/List via `.scrollContentBackground(.hidden)`.
        public static let background = (light: ChirpColor.hex(0xF3F3F1), dark: ChirpColor.hex(0x000000))
        /// Cards and list rows (`--card`).
        public static let surface = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x161616))
        /// Tiles, inset blocks, grouped rows used alone (`--tile`). Alias: `tile`.
        public static let surfaceRaised = (light: ChirpColor.hex(0xF3F3F1), dark: ChirpColor.hex(0x232322))
        /// Primary text and the tint (`--ink`): black in light, white in dark.
        public static let ink = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Long-form note text and row values (`--body`).
        public static let body = (light: ChirpColor.hex(0x2B2B2B), dark: ChirpColor.hex(0xE3E3E1))
        /// Snippets and meta text (`--muted`; light is 0x646462, a shade darker than the reference for AA on washes).
        public static let inkMuted = (light: ChirpColor.hex(0x646462), dark: ChirpColor.hex(0x9B9B98))
        /// `inkMuted` under Increase Contrast.
        public static let inkMutedHighContrast = (light: ChirpColor.hex(0x4A4A48), dark: ChirpColor.hex(0xB8B8B5))
        /// Decorative strokes (`--faint`): never text and never the only boundary.
        public static let faint = (light: ChirpColor.hex(0xB3B3B0), dark: ChirpColor.hex(0x4A4A48))
        /// Meters, the switch's off-track, slider rails (`--track`).
        public static let track = (light: ChirpColor.hex(0xE6E6E3), dark: ChirpColor.hex(0x2E2E2C))
        /// The hairline (`--border`): this base colour at `borderOpacity` (`borderOpacityHighContrast` under Increase Contrast).
        public static let border = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        public static let borderOpacity = (light: 0.12, dark: 0.14)
        public static let borderOpacityHighContrast = (light: 0.40, dark: 0.35)
        /// Secondary buttons, chips, the search field, the segmented track (`--ink-wash`): this colour at `inkWashOpacity`.
        public static let inkWash = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        public static let inkWashOpacity = (light: 0.06, dark: 0.10)
        /// The segmented control's thumb (`--seg-thumb`).
        public static let segThumb = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x3C3C3A))
        /// The focus ring on custom controls (`--focus`): this colour at `focusOpacity`.
        public static let focus = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        public static let focusOpacity = (light: 0.45, dark: 0.55)
        /// The tint: primary buttons, selection, links, focus, meters, the done state. Also the app's AccentColor.
        /// Ink, never a status. Alias: `tint`.
        public static let koi = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Ripple rings and large shapes only, never body text (drawn at 35% opacity or less).
        public static let koiDecor = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Selected rows (`--tint-wash`, opaque over the card). Alias: `tintWash`.
        public static let koiContainer = (light: ChirpColor.hex(0xEDEDED), dark: ChirpColor.hex(0x323232))
        public static let onKoiContainer = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Text on the tint fill: white on black in light, black on white in dark.
        public static let onKoi = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x000000))
        /// AI/polish text colour (Organize, Polishing…, Polished, "Edited"): a darkened saffron ink in light…
        public static let moon = (light: ChirpColor.hex(0x7A5200), dark: ChirpColor.hex(0xF0B74A))
        /// …and the saffron wash those come on (opaque; changed words, the polishing mic).
        public static let moonFill = (light: ChirpColor.hex(0xEAD3A4), dark: ChirpColor.hex(0x69532A))
        /// Text on `moonFill`.
        public static let onMoonFill = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Success and decisions (the Connected dot, done checks, the switch's on-track). Alias: `green`.
        public static let lily = (light: ChirpColor.hex(0x1B6E30), dark: ChirpColor.hex(0x5FD27A))
        /// The record/stop dot, Stop, errors, destructive actions. Alias: `red`.
        public static let record = (light: ChirpColor.hex(0xC4141F), dark: ChirpColor.hex(0xFF6B6B))
        /// Text and icons on a `record` fill.
        public static let onRecord = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x000000))
        /// Error banners: a pale red fill…
        public static let errorContainer = (light: ChirpColor.hex(0xFBE4E2), dark: ChirpColor.hex(0x3D1416))
        /// …and the ink on it.
        public static let onErrorContainer = (light: ChirpColor.hex(0xA8101A), dark: ChirpColor.hex(0xFF8A8A))
        /// Warning banners ("Computer offline", "Computer loading"), things that wait for a person: an amber fill…
        public static let warningContainer = (light: ChirpColor.hex(0xFBECD8), dark: ChirpColor.hex(0x3A2A10))
        /// …and the ink on it.
        public static let onWarningContainer = (light: ChirpColor.hex(0x9A4A00), dark: ChirpColor.hex(0xFFB65A))

        /// The eight category accents, in palette order. Fills only (dot, disc, bar, wash); the words beside them are ink.
        public static let camel = (light: ChirpColor.hex(0xA46F3C), dark: ChirpColor.hex(0xD3A271))
        public static let oxblood = (light: ChirpColor.hex(0x7C1D2B), dark: ChirpColor.hex(0xE0697A))
        public static let olive = (light: ChirpColor.hex(0x5A6230), dark: ChirpColor.hex(0xB1BA74))
        public static let cobalt = (light: ChirpColor.hex(0x2446CF), dark: ChirpColor.hex(0x7D95FF))
        public static let blush = (light: ChirpColor.hex(0xD99A8A), dark: ChirpColor.hex(0xF0BFB1))
        public static let sage = (light: ChirpColor.hex(0x7F9B78), dark: ChirpColor.hex(0xA9C3A2))
        public static let stone = (light: ChirpColor.hex(0x8B8478), dark: ChirpColor.hex(0xB8B0A3))
        public static let saffron = (light: ChirpColor.hex(0xC98A10), dark: ChirpColor.hex(0xF0B74A))
        /// Initials on an accent disc, per accent in the order above (black or white, whichever reads ≥4.5:1).
        public static let onAccent: [(light: RGB, dark: RGB)] = [
            (hex(0x000000), hex(0x000000)), (hex(0xFFFFFF), hex(0x000000)), (hex(0xFFFFFF), hex(0x000000)),
            (hex(0xFFFFFF), hex(0x000000)), (hex(0x000000), hex(0x000000)), (hex(0x000000), hex(0x000000)),
            (hex(0x000000), hex(0x000000)), (hex(0x000000), hex(0x000000)),
        ]
        /// The accents in palette order.
        public static let accents = [camel, oxblood, olive, cobalt, blush, sage, stone, saffron]
    }

    #if canImport(UIKit)
    /// A dynamic colour: `light`/`dark` by appearance, optionally translucent, optionally swapped under Increase Contrast.
    static func dynamic(_ light: RGB, _ dark: RGB, opacity: (light: Double, dark: Double) = (1, 1),
                        highContrast: (light: RGB, dark: RGB)? = nil,
                        highContrastOpacity: (light: Double, dark: Double)? = nil) -> UIColor {
        UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let high = traits.accessibilityContrast == .high
            var c = isDark ? dark : light
            var a = isDark ? opacity.dark : opacity.light
            if high, let alt = highContrast { c = isDark ? alt.dark : alt.light }
            if high, let alt = highContrastOpacity { a = isDark ? alt.dark : alt.light }
            return UIColor(red: c.r, green: c.g, blue: c.b, alpha: a)
        }
    }

    static func color(_ light: RGB, _ dark: RGB, opacity: (light: Double, dark: Double) = (1, 1),
                      highContrast: (light: RGB, dark: RGB)? = nil,
                      highContrastOpacity: (light: Double, dark: Double)? = nil) -> Color {
        Color(uiColor: dynamic(light, dark, opacity: opacity, highContrast: highContrast, highContrastOpacity: highContrastOpacity))
    }
    #else
    static func dynamic(_ light: RGB, _ dark: RGB, opacity: (light: Double, dark: Double) = (1, 1),
                        highContrast: (light: RGB, dark: RGB)? = nil,
                        highContrastOpacity: (light: Double, dark: Double)? = nil) -> NSColor {
        NSColor(name: "ChirpPond") { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: isDark ? opacity.dark : opacity.light)
        }
    }

    static func color(_ light: RGB, _ dark: RGB, opacity: (light: Double, dark: Double) = (1, 1),
                      highContrast: (light: RGB, dark: RGB)? = nil,
                      highContrastOpacity: (light: Double, dark: Double)? = nil) -> Color {
        Color(nsColor: dynamic(light, dark, opacity: opacity, highContrast: highContrast, highContrastOpacity: highContrastOpacity))
    }
    #endif

    public static let background = color(Pond.background.light, Pond.background.dark)
    public static let surface = color(Pond.surface.light, Pond.surface.dark)
    public static let surfaceRaised = color(Pond.surfaceRaised.light, Pond.surfaceRaised.dark)
    public static let ink = color(Pond.ink.light, Pond.ink.dark)
    public static let body = color(Pond.body.light, Pond.body.dark)
    public static let inkMuted = color(Pond.inkMuted.light, Pond.inkMuted.dark, highContrast: Pond.inkMutedHighContrast)
    public static let faint = color(Pond.faint.light, Pond.faint.dark)
    public static let track = color(Pond.track.light, Pond.track.dark)
    public static let border = color(Pond.border.light, Pond.border.dark, opacity: Pond.borderOpacity,
                                     highContrastOpacity: Pond.borderOpacityHighContrast)
    public static let inkWash = color(Pond.inkWash.light, Pond.inkWash.dark, opacity: Pond.inkWashOpacity)
    public static let segThumb = color(Pond.segThumb.light, Pond.segThumb.dark)
    public static let focus = color(Pond.focus.light, Pond.focus.dark, opacity: Pond.focusOpacity)
    public static let koi = color(Pond.koi.light, Pond.koi.dark)
    public static let koiDecor = color(Pond.koiDecor.light, Pond.koiDecor.dark)
    public static let koiContainer = color(Pond.koiContainer.light, Pond.koiContainer.dark)
    public static let onKoiContainer = color(Pond.onKoiContainer.light, Pond.onKoiContainer.dark)
    public static let onKoi = color(Pond.onKoi.light, Pond.onKoi.dark)
    public static let moon = color(Pond.moon.light, Pond.moon.dark)
    public static let moonFill = color(Pond.moonFill.light, Pond.moonFill.dark)
    public static let onMoonFill = color(Pond.onMoonFill.light, Pond.onMoonFill.dark)
    public static let lily = color(Pond.lily.light, Pond.lily.dark)
    public static let record = color(Pond.record.light, Pond.record.dark)
    public static let onRecord = color(Pond.onRecord.light, Pond.onRecord.dark)
    public static let errorContainer = color(Pond.errorContainer.light, Pond.errorContainer.dark)
    public static let onErrorContainer = color(Pond.onErrorContainer.light, Pond.onErrorContainer.dark)
    public static let warningContainer = color(Pond.warningContainer.light, Pond.warningContainer.dark)
    public static let onWarningContainer = color(Pond.onWarningContainer.light, Pond.onWarningContainer.dark)
    public static let camel = color(Pond.camel.light, Pond.camel.dark)
    public static let oxblood = color(Pond.oxblood.light, Pond.oxblood.dark)
    public static let olive = color(Pond.olive.light, Pond.olive.dark)
    public static let cobalt = color(Pond.cobalt.light, Pond.cobalt.dark)
    public static let blush = color(Pond.blush.light, Pond.blush.dark)
    public static let sage = color(Pond.sage.light, Pond.sage.dark)
    public static let stone = color(Pond.stone.light, Pond.stone.dark)
    public static let saffron = color(Pond.saffron.light, Pond.saffron.dark)

    // Role aliases from the reference page: new code may use these, existing call sites keep the old names.
    /// The single tint (`koi`).
    public static let tint = koi
    /// The inset fill (`surfaceRaised`).
    public static let tile = surfaceRaised
    /// The selected-row wash (`koiContainer`).
    public static let tintWash = koiContainer
    /// Signed-positive values (`lily`).
    public static let green = lily
    /// Risk, errors, destructive actions (`record`).
    public static let red = record

    #if canImport(UIKit)
    /// The tint for UIKit (the same dynamic colour as `koi`).
    public static let koiAccent = dynamic(Pond.koi.light, Pond.koi.dark)
    #endif
}

public extension Color {
    /// The Pond tokens: `Color.chirp.koi`, `Color.chirp.inkMuted`, …
    static var chirp: ChirpColor.Type { ChirpColor.self }
}

/// The Pond spacing grid (4-point: 4, 8, 12, 16, 24, 32, 48) and the content gutters.
public enum ChirpSpacing {
    public static let s4: CGFloat = 4
    public static let s8: CGFloat = 8
    public static let s12: CGFloat = 12
    public static let s16: CGFloat = 16
    public static let s24: CGFloat = 24
    public static let s32: CGFloat = 32
    public static let s48: CGFloat = 48
    /// The content gutter at compact width (iPhone, slim iPad windows).
    public static let gutterCompact: CGFloat = 16
    /// The content gutter at regular width (iPad).
    public static let gutterRegular: CGFloat = 24

    /// The content gutter for a horizontal size class: 16 on iPhone, 24 at regular width.
    public static func gutter(_ sizeClass: UserInterfaceSizeClass?) -> CGFloat {
        sizeClass == .regular ? gutterRegular : gutterCompact
    }
}

/// The Pond corner radii (pair with `.continuous` corners). Chips, docks and search fields are capsules.
public enum ChirpRadius {
    /// Controls and keycaps.
    public static let control: CGFloat = 6
    /// Rows and callouts.
    public static let row: CGFloat = 10
    /// Grouped list cards, Settings groups, banners on the page, panels (18).
    public static let card: CGFloat = 18
    /// Panels: the same 18 as `card`.
    public static let panel: CGFloat = 18
    /// Tiles, selector cards, inset blocks, callouts, status banners inside a card (14).
    public static let tile: CGFloat = 14
    /// The search field, text fields, editor boxes (12).
    public static let field: CGFloat = 12
    /// Sheets.
    public static let sheet: CGFloat = 28
}

/// The Pond type. System type throughout (SF Pro; no serif): note titles and library section headers are bold
/// in the default design, hero numbers and timers are SF Pro Rounded with tabular digits so they don't jitter
/// as they tick. Every style is a Dynamic Type text style, never a fixed size, so it follows the user's text
/// size up to AX5.
public enum ChirpType {
    /// A note title: title, bold.
    public static let noteTitle: Font = .title.bold()
    /// A library section header ("Today", "Previous 7 days"): title 3, bold.
    public static let sectionHeader: Font = .title3.bold()
    /// A heading inside a note.
    public static let h2: Font = .title3.weight(.semibold)
    /// A library row title.
    public static let listTitle: Font = .headline
    /// A library meta line.
    public static let meta: Font = .footnote
    /// Timer and hero-number text: SF Pro Rounded with tabular digits.
    public static func timer(_ style: Font.TextStyle = .body) -> Font { .system(style, design: .rounded).monospacedDigit() }
}

/// The brand artwork, shipped verbatim in the app's asset catalog (never traced or redrawn).
public enum ChirpBrand {
    /// The round-bird glyph (`ChirpGlyph`, copied from `mac/Assets/ChirpGlyph.png`), template-rendered so
    /// `foregroundStyle` tints it. Size it with `.resizable().scaledToFit().frame(…)`.
    public static var glyph: Image { Image("ChirpGlyph") }
    /// The pond artwork from the app icon (`PondArt`): the welcome hero.
    public static var pond: Image { Image("PondArt") }
}

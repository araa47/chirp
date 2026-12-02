import AppKit
import SwiftUI
import Observation

/// Which design the app draws: Pond (the default: black and white, ink as the one tint) or v2 (Graphite: neutral
/// greys and one blue accent, a hidden dogfood flag).
///
/// Read once at launch from `Preferences.designV2` (`ChirpMac/main.swift`, before `NSApplication.shared`); flipping
/// it needs a relaunch. The dynamic colour providers below run nonisolated whenever AppKit resolves a colour, so the
/// value is a plain global written once before any UI exists and only read after that. The snapshot renderer is the
/// one other writer: it swaps the design on the main actor around a render and puts it back.
public enum ChirpDesign: String, Sendable, CaseIterable {
    case pond
    case v2

    nonisolated(unsafe) public static var current: ChirpDesign = .pond

    /// The design a stored `designV2` preference asks for.
    public static func from(designV2: Bool) -> ChirpDesign { designV2 ? .v2 : .pond }

    /// Runs `body` with `design` as the current design, then restores the previous one. For the snapshot renderer
    /// and tests only: the app sets `current` once at launch.
    @MainActor
    public static func with<T>(_ design: ChirpDesign, _ body: () throws -> T) rethrows -> T {
        let previous = current
        current = design
        defer { current = previous }
        return try body()
    }
}

/// The design system's semantic tokens: the Pond table (the black-and-white design system: warm-grey grouped surfaces,
/// white cards, ink as the single tint and eight category accents) and the v2 Graphite table, with the same keys.
///
/// Colour tokens are dynamic light/dark colours built the way `HUDColors` builds its own (an
/// `NSColor(name:dynamicProvider:)` wrapped in `Color`), so they resolve live with the appearance and the current
/// `ChirpDesign`. Native chrome follows the system; content uses explicit, view-owned text sizing below.
///
/// The token names predate the black-and-white design and stay so the call sites don't churn: `koi` is now ink (the
/// one tint), `moon` the AI/polish saffron, `lily` green and `record` red. New code may use the aliases (`tint`,
/// `tile`, `tintWash`, `green`, `red`).
public enum ChirpColor {
    public typealias RGB = (r: Double, g: Double, b: Double)
    public typealias Pair = (light: RGB, dark: RGB)

    static func hex(_ value: UInt32) -> RGB {
        (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// The appearances a dynamic token tells apart: light or dark, and whether Increase Contrast is on (AppKit reports
    /// it through the high-contrast appearances).
    static func resolve(_ appearance: NSAppearance) -> (dark: Bool, increaseContrast: Bool) {
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
        return (match == .darkAqua || match == .accessibilityHighContrastDarkAqua,
                match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua)
    }

    /// A fixed light/dark colour that ignores the design (the HUD's error red, alpha helpers).
    static func dynamic(_ light: RGB, _ dark: RGB) -> NSColor {
        NSColor(name: "ChirpPond") { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        }
    }

    /// A token that follows the current design as well as the appearance (and Increase Contrast, for the tokens that
    /// have a high-contrast value).
    static func dynamic(_ token: Token, alpha: Double = 1) -> NSColor {
        NSColor(name: "ChirpPond") { appearance in
            let (dark, contrast) = resolve(appearance)
            let pair = token.pair(in: ChirpDesign.current, increaseContrast: contrast)
            let c = dark ? pair.dark : pair.light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: alpha)
        }
    }

    /// One token's light value beside another's dark value (a tile that inverts between the themes).
    static func dynamic(light: Token, dark: Token) -> NSColor {
        NSColor(name: "ChirpPond") { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark.pair(in: ChirpDesign.current).dark : light.pair(in: ChirpDesign.current).light
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        }
    }

    /// The translucent form of a wash token (`border`, `inkWash`, `koiContainer`, `focus`): black at the light alpha,
    /// white at the dark one, so it blends with whatever it sits on. The token's own value is this composited over
    /// `surface`, for code that can't blend and for the contrast tests.
    static func translucent(_ token: Token) -> NSColor {
        NSColor(name: "ChirpPondWash") { appearance in
            let (dark, contrast) = resolve(appearance)
            guard ChirpDesign.current == .pond, let alpha = token.washAlpha(increaseContrast: contrast) else {
                return dynamic(token).resolved(in: appearance)
            }
            return dark ? NSColor(white: 1, alpha: alpha.dark) : NSColor(white: 0, alpha: alpha.light)
        }
    }

    /// A wash token composited over `base` into an opaque colour: the tint wash on the grey sidebar, where a
    /// translucent fill would let the native list selection show through. v2 keeps the token's own value.
    static func wash(_ token: Token, over base: Token) -> NSColor {
        NSColor(name: "ChirpPondWashOver") { appearance in
            let (dark, contrast) = resolve(appearance)
            let c = washRGB(token, over: base, dark: dark, increaseContrast: contrast, in: ChirpDesign.current)
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
        }
    }

    static func washRGB(_ token: Token, over base: Token, dark: Bool, increaseContrast: Bool = false, in design: ChirpDesign) -> RGB {
        guard design == .pond, let alpha = token.washAlpha(increaseContrast: increaseContrast) else {
            let pair = token.pair(in: design)
            return dark ? pair.dark : pair.light
        }
        let b = dark ? base.pair(in: design).dark : base.pair(in: design).light
        let (w, a): (Double, Double) = dark ? (1, alpha.dark) : (0, alpha.light)
        return (w * a + b.r * (1 - a), w * a + b.g * (1 - a), w * a + b.b * (1 - a))
    }

    static func color(_ token: Token) -> Color { Color(nsColor: dynamic(token)) }
    /// A fixed light/dark colour (the speaker hues), the same in both designs.
    static func color(_ light: RGB, _ dark: RGB) -> Color { Color(nsColor: dynamic(light, dark)) }

    /// The token keys, shared by `Pond` and `Graphite`.
    public enum Token: CaseIterable, Sendable {
        case background, surface, surfaceRaised, ink, inkMuted, koi, koiDecor, koiContainer, onKoiContainer, onKoi
        case moon, moonFill, lily, record
        case body, faint, track, border, inkWash, segThumb, focus, onRecord, onMoonFill
        case errorContainer, onErrorContainer, warningContainer, onWarningContainer, nativeAccent
        case camel, oxblood, olive, cobalt, blush, sage, stone, saffron

        /// This token's light and dark values in `design`.
        public func pair(in design: ChirpDesign) -> Pair {
            switch design {
            case .pond: pond
            case .v2: graphite
            }
        }

        /// The value under Increase Contrast: Pond swaps `inkMuted` and `border` for their high-contrast values; every
        /// other token (and every Graphite token) keeps its usual one.
        public func pair(in design: ChirpDesign, increaseContrast: Bool) -> Pair {
            guard increaseContrast, design == .pond else { return pair(in: design) }
            switch self {
            case .inkMuted: return Pond.inkMutedContrast
            case .border: return Pond.borderContrast
            default: return pond
            }
        }

        /// The light and dark alphas of a translucent wash token (black in light, white in dark).
        func washAlpha(increaseContrast: Bool) -> (light: Double, dark: Double)? {
            switch self {
            case .border: increaseContrast ? (0.40, 0.35) : (0.12, 0.14)
            case .inkWash: (0.06, 0.10)
            case .koiContainer: (0.07, 0.12)
            case .focus: (0.45, 0.55)
            default: nil
            }
        }

        private var pond: Pair {
            switch self {
            case .background: Pond.background
            case .surface: Pond.surface
            case .surfaceRaised: Pond.surfaceRaised
            case .ink: Pond.ink
            case .inkMuted: Pond.inkMuted
            case .koi: Pond.koi
            case .koiDecor: Pond.koiDecor
            case .koiContainer: Pond.koiContainer
            case .onKoiContainer: Pond.onKoiContainer
            case .onKoi: Pond.onKoi
            case .moon: Pond.moon
            case .moonFill: Pond.moonFill
            case .lily: Pond.lily
            case .record: Pond.record
            case .body: Pond.body
            case .faint: Pond.faint
            case .track: Pond.track
            case .border: Pond.border
            case .inkWash: Pond.inkWash
            case .segThumb: Pond.segThumb
            case .focus: Pond.focus
            case .onRecord: Pond.onRecord
            case .onMoonFill: Pond.onMoonFill
            case .errorContainer: Pond.errorContainer
            case .onErrorContainer: Pond.onErrorContainer
            case .warningContainer: Pond.warningContainer
            case .onWarningContainer: Pond.onWarningContainer
            case .nativeAccent: Pond.nativeAccent
            case .camel: Pond.camel
            case .oxblood: Pond.oxblood
            case .olive: Pond.olive
            case .cobalt: Pond.cobalt
            case .blush: Pond.blush
            case .sage: Pond.sage
            case .stone: Pond.stone
            case .saffron: Pond.saffron
            }
        }

        private var graphite: Pair {
            switch self {
            case .background: Graphite.background
            case .surface: Graphite.surface
            case .surfaceRaised: Graphite.surfaceRaised
            case .ink: Graphite.ink
            case .inkMuted: Graphite.inkMuted
            case .koi: Graphite.koi
            case .koiDecor: Graphite.koiDecor
            case .koiContainer: Graphite.koiContainer
            case .onKoiContainer: Graphite.onKoiContainer
            case .onKoi: Graphite.onKoi
            case .moon: Graphite.moon
            case .moonFill: Graphite.moonFill
            case .lily: Graphite.lily
            case .record: Graphite.record
            case .nativeAccent: Graphite.nativeAccent
            // v2 never read the tokens added for the black-and-white design, so they carry the Pond values.
            default: pond
            }
        }
    }

    /// The Pond table: every token's light and dark values, so the tests can check contrast against them. These are
    /// the black-and-white design system's values (issue #404 §2.2). Translucent washes are stored composited over
    /// `surface`; `translucent(_:)` gives the blending form.
    public enum Pond {
        /// The grouped page background: warm grey in light, true black in dark.
        public static let background = (light: ChirpColor.hex(0xF3F3F1), dark: ChirpColor.hex(0x000000))
        /// Cards, the editor and grouped-list surfaces.
        public static let surface = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x161616))
        /// Inset fills, sidebars and list containers (alias `tile`).
        public static let surfaceRaised = (light: ChirpColor.hex(0xF3F3F1), dark: ChirpColor.hex(0x232322))
        /// Labels and primary text.
        public static let ink = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0xFFFFFF))
        /// Snippets, captions and meta text (`#646462`, darker than the reference's `#6E6E6C` so it reads on the washes).
        public static let inkMuted = (light: ChirpColor.hex(0x646462), dark: ChirpColor.hex(0x9B9B98))
        /// `inkMuted` under Increase Contrast.
        public static let inkMutedContrast = (light: ChirpColor.hex(0x4A4A48), dark: ChirpColor.hex(0xB8B8B5))
        /// Ink, the single tint (alias `tint`): primary buttons, selection, links, focus, meters. Never a status.
        public static let koi = ink
        /// Ripple rings: ink, drawn at no more than 35% opacity.
        public static let koiDecor = ink
        /// Selected content rows (alias `tintWash`): black 7% / white 12% over the card.
        public static let koiContainer = (light: ChirpColor.hex(0xEDEDED), dark: ChirpColor.hex(0x323232))
        public static let onKoiContainer = ink
        /// Text on the ink fill.
        public static let onKoi = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x000000))
        /// AI/polish text (Organize, Polished, changed words): saffron darkened to read as text…
        public static let moon = (light: ChirpColor.hex(0x7A5200), dark: ChirpColor.hex(0xF0B74A))
        /// …and the opaque saffron wash those come on (ink text on it: `onMoonFill`).
        public static let moonFill = (light: ChirpColor.hex(0xEAD3A4), dark: ChirpColor.hex(0x69532A))
        /// Success and decisions (alias `green`): Connected, Decision callouts, done checks.
        public static let lily = (light: ChirpColor.hex(0x1B6E30), dark: ChirpColor.hex(0x5FD27A))
        /// The record/stop dot, errors and destructive actions (alias `red`).
        public static let record = (light: ChirpColor.hex(0xC4141F), dark: ChirpColor.hex(0xFF6B6B))
        /// Long-form body copy and row values.
        public static let body = (light: ChirpColor.hex(0x2B2B2B), dark: ChirpColor.hex(0xE3E3E1))
        /// Decorative marks only: never text, never the only boundary.
        public static let faint = (light: ChirpColor.hex(0xB3B3B0), dark: ChirpColor.hex(0x4A4A48))
        /// Meters, the switch off-track and slider rails.
        public static let track = (light: ChirpColor.hex(0xE6E6E3), dark: ChirpColor.hex(0x2E2E2C))
        /// Hairlines: black 12% / white 14%.
        public static let border = (light: ChirpColor.hex(0xE0E0E0), dark: ChirpColor.hex(0x373737))
        /// `border` under Increase Contrast: black 40% / white 35%.
        public static let borderContrast = (light: ChirpColor.hex(0x999999), dark: ChirpColor.hex(0x686868))
        /// Secondary buttons, chips, the search field and segmented tracks: black 6% / white 10%.
        public static let inkWash = (light: ChirpColor.hex(0xF0F0F0), dark: ChirpColor.hex(0x2D2D2D))
        /// The segmented control's thumb.
        public static let segThumb = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x3C3C3A))
        /// The focus ring on custom controls: black 45% / white 55%.
        public static let focus = (light: ChirpColor.hex(0x8C8C8C), dark: ChirpColor.hex(0x969696))
        /// Text and glyphs on `record`.
        public static let onRecord = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x000000))
        /// Text on the opaque AI fill.
        public static let onMoonFill = ink
        /// Error banners.
        public static let errorContainer = (light: ChirpColor.hex(0xFBE4E2), dark: ChirpColor.hex(0x3D1416))
        public static let onErrorContainer = (light: ChirpColor.hex(0xA8101A), dark: ChirpColor.hex(0xFF8A8A))
        /// Warnings: things that wait for a person.
        public static let warningContainer = (light: ChirpColor.hex(0xFBECD8), dark: ChirpColor.hex(0x3A2A10))
        public static let onWarningContainer = (light: ChirpColor.hex(0x9A4A00), dark: ChirpColor.hex(0xFFB65A))
        /// The bundle's AccentColor asset and native-control tint. AppKit draws white labels and glyphs on the accent
        /// (checked boxes, switches, default buttons), so dark uses `#737371` (white on it 4.75:1) instead of white ink.
        public static let nativeAccent = (light: ChirpColor.hex(0x000000), dark: ChirpColor.hex(0x737371))
        /// The eight category accents, in palette order. Fills only (dots, discs, bars, washes), never text.
        public static let camel = (light: ChirpColor.hex(0xA46F3C), dark: ChirpColor.hex(0xD3A271))
        public static let oxblood = (light: ChirpColor.hex(0x7C1D2B), dark: ChirpColor.hex(0xE0697A))
        public static let olive = (light: ChirpColor.hex(0x5A6230), dark: ChirpColor.hex(0xB1BA74))
        public static let cobalt = (light: ChirpColor.hex(0x2446CF), dark: ChirpColor.hex(0x7D95FF))
        public static let blush = (light: ChirpColor.hex(0xD99A8A), dark: ChirpColor.hex(0xF0BFB1))
        public static let sage = (light: ChirpColor.hex(0x7F9B78), dark: ChirpColor.hex(0xA9C3A2))
        public static let stone = (light: ChirpColor.hex(0x8B8478), dark: ChirpColor.hex(0xB8B0A3))
        /// Saffron is the AI category: as a fill only (AI text uses `moon`).
        public static let saffron = (light: ChirpColor.hex(0xC98A10), dark: ChirpColor.hex(0xF0B74A))
        /// The accents in palette order.
        public static let accents: [Pair] = [camel, oxblood, olive, cobalt, blush, sage, stone, saffron]
    }

    /// The v2 Graphite table: the same keys as `Pond`. Hand-ported from the `graphite` entry in the v2 prototype
    /// (`prototype/src/palettes.ts`: ice, powder, sky, deep, ink, inkMuted, accent, accentInk, and the dark bg, popover
    /// and muted), as mapped in the ship plan's section 5. The keys keep their `koi` names until Pond is removed;
    /// under Graphite "koi" is the blue accent. `ChirpThemeTests` checks every pair the way it checks Pond. The tokens
    /// added with the black-and-white design read their Pond values here (v2 never used them).
    public enum Graphite {
        /// Ice / the dark page.
        public static let background = (light: ChirpColor.hex(0xEEF1F5), dark: ChirpColor.hex(0x0C111B))
        /// White / the dark popover.
        public static let surface = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x151B28))
        /// Powder / the top of the dark page gradient.
        public static let surfaceRaised = (light: ChirpColor.hex(0xE3E7ED), dark: ChirpColor.hex(0x1A2233))
        public static let ink = (light: ChirpColor.hex(0x0A0E16), dark: ChirpColor.hex(0xEEF1F5))
        public static let inkMuted = (light: ChirpColor.hex(0x475264), dark: ChirpColor.hex(0xA9B3C2))
        /// Accent text, links and focus: accentInk in light, the accent in dark.
        public static let koi = (light: ChirpColor.hex(0x1F58C4), dark: ChirpColor.hex(0x5B9BFF))
        /// Rings and glow only, never body text.
        public static let koiDecor = (light: ChirpColor.hex(0x5B9BFF), dark: ChirpColor.hex(0x5B9BFF))
        /// Selected rows and tonal buttons: sky / deep in light. The dark pair is not in the prototype: a blue-tinted
        /// slate (#1E3A66) that reads as the accent's container beside `surfaceRaised`, with a pale ink that keeps the
        /// sidebar's dimmed snippet and meta lines readable (`sidebarSelectionInk…` tests).
        public static let koiContainer = (light: ChirpColor.hex(0xD3D9E2), dark: ChirpColor.hex(0x1E3A66))
        public static let onKoiContainer = (light: ChirpColor.hex(0x1B2436), dark: ChirpColor.hex(0xDCE6F7))
        /// White on accentInk in light, Graphite ink on the accent in dark.
        public static let onKoi = (light: ChirpColor.hex(0xFFFFFF), dark: ChirpColor.hex(0x0A0E16))
        /// The AI/polish and success colours stay warm and green; the light values darken a step to read on ice.
        public static let moon = (light: ChirpColor.hex(0x7A5200), dark: ChirpColor.hex(0xF5C566))
        public static let moonFill = (light: ChirpColor.hex(0xF5C566), dark: ChirpColor.hex(0xF5C566))
        public static let lily = (light: ChirpColor.hex(0x1F6B45), dark: ChirpColor.hex(0x7CCB9B))
        /// The record/stop dot and errors: Pond's red.
        public static let record = Pond.record
        /// Native controls in v2 keep following the blue accent, as they did before `nativeAccent` existed.
        public static let nativeAccent = koi
    }

    /// The current design's table, for code that needs raw values (alpha blends, CGColors).
    public static func table(_ token: Token) -> Pair { token.pair(in: ChirpDesign.current) }

    public static let background = color(.background)
    public static let surface = color(.surface)
    public static let surfaceRaised = color(.surfaceRaised)
    public static let ink = color(.ink)
    public static let inkMuted = color(.inkMuted)
    public static let koi = color(.koi)
    public static let koiDecor = color(.koiDecor)
    public static let koiContainer = color(.koiContainer)
    public static let onKoiContainer = color(.onKoiContainer)
    public static let onKoi = color(.onKoi)
    public static let moon = color(.moon)
    public static let moonFill = color(.moonFill)
    public static let lily = color(.lily)
    public static let record = color(.record)
    public static let body = color(.body)
    public static let faint = color(.faint)
    public static let track = color(.track)
    public static let border = color(.border)
    public static let inkWash = color(.inkWash)
    public static let segThumb = color(.segThumb)
    public static let focus = color(.focus)
    public static let onRecord = color(.onRecord)
    public static let onMoonFill = color(.onMoonFill)
    public static let errorContainer = color(.errorContainer)
    public static let onErrorContainer = color(.onErrorContainer)
    public static let warningContainer = color(.warningContainer)
    public static let onWarningContainer = color(.onWarningContainer)
    /// The native-control tint (`.tint(...)` on SwiftUI containers whose system controls draw white labels on it).
    public static let nativeAccent = color(.nativeAccent)
    public static let camel = color(.camel)
    public static let oxblood = color(.oxblood)
    public static let olive = color(.olive)
    public static let cobalt = color(.cobalt)
    public static let blush = color(.blush)
    public static let sage = color(.sage)
    public static let stone = color(.stone)
    public static let saffron = color(.saffron)

    /// Aliases with the black-and-white design's role names.
    public static var tint: Color { koi }
    public static var tile: Color { surfaceRaised }
    public static var tintWash: Color { koiContainer }
    public static var green: Color { lily }
    public static var red: Color { record }

    /// The accent for AppKit's custom-drawn accents (the same dynamic colour as `koi`);
    /// system controls pick the accent up from the bundle's AccentColor asset instead.
    public static let koiAccent = dynamic(.koi)

    /// AppKit status colours. Pond uses the tokens (red, green, the warning ink); v2 keeps the system colours it drew
    /// before the black-and-white design.
    public enum Status: Sendable { case error, success, warning }
    public static func status(_ status: Status) -> NSColor {
        switch status {
        case .error: statusError
        case .success: statusSuccess
        case .warning: statusWarning
        }
    }
    private static let statusError = makeStatus(.error)
    private static let statusSuccess = makeStatus(.success)
    private static let statusWarning = makeStatus(.warning)
    private static func makeStatus(_ status: Status) -> NSColor {
        NSColor(name: "ChirpStatus") { appearance in
            let (token, system): (Token, NSColor) = switch status {
            case .error: (.record, .systemRed)
            case .success: (.lily, .systemGreen)
            case .warning: (.onWarningContainer, .systemOrange)
            }
            return (ChirpDesign.current == .v2 ? system : dynamic(token)).resolved(in: appearance)
        }
    }
}

extension NSColor {
    /// This dynamic colour as AppKit resolves it under `appearance`.
    func resolved(in appearance: NSAppearance) -> NSColor {
        var out = self
        appearance.performAsCurrentDrawingAppearance { out = self.usingColorSpace(.sRGB) ?? self }
        return out
    }
}

public extension Color {
    /// The design tokens: `Color.chirp.koi` (ink), `Color.chirp.inkMuted`, …
    static var chirp: ChirpColor.Type { ChirpColor.self }
}

public extension NSColor {
    /// The tint (ink in Pond) for custom-drawn AppKit accents (dots, discs, tints).
    static var chirpKoi: NSColor { ChirpColor.koiAccent }
}

/// The Pond spacing grid (4-point: 4, 8, 12, 16, 24, 32, 48) and the Mac content gutter.
public enum ChirpSpacing {
    public static let s4: CGFloat = 4
    public static let s8: CGFloat = 8
    public static let s12: CGFloat = 12
    public static let s16: CGFloat = 16
    public static let s24: CGFloat = 24
    public static let s32: CGFloat = 32
    public static let s48: CGFloat = 48
    /// The window-content gutter.
    public static let gutter: CGFloat = 20
}

/// The corner radii. Pond and v2 share control, row and sheet radii. Pond rounds cards and panels to 18 (the
/// black-and-white design's card); v2 rounds cards to 18 and panels to 24 (the v2 proposal's "controls 10 · cards 18 ·
/// panels 24"; native controls keep drawing their own corners, so `control` stays 6).
public enum ChirpRadius {
    /// Controls and keycaps.
    public static let control: CGFloat = 6
    /// Rows that stand alone (the sidebar selection pill).
    public static let row: CGFloat = 10
    /// Search fields, text fields and editor boxes.
    public static let field: CGFloat = 12
    /// Tiles, selector cards, inset blocks, callouts and banners inside a card.
    public static let tile: CGFloat = 14
    /// Toasts.
    public static let toast: CGFloat = 16
    /// Custom dialogs and alert-like sheets.
    public static let dialog: CGFloat = 22
    /// Custom-drawn cards (Settings cards, grouped lists, banners on the page): 18 in both designs.
    public static var card: CGFloat { card(in: ChirpDesign.current) }
    /// The HUD and panels: 18 in Pond, 24 in v2.
    public static var panel: CGFloat { panel(in: ChirpDesign.current) }
    /// Sheets.
    public static let sheet: CGFloat = 28

    public static func card(in design: ChirpDesign) -> CGFloat { 18 }
    public static func panel(in design: ChirpDesign) -> CGFloat { design == .v2 ? 24 : 18 }
}

/// The type helpers. Chrome stays native (SF Pro) in both designs. Pond titles use the system display face in bold;
/// v2 keeps the New York serif it had. Timers use SF Pro Rounded with tabular digits so they don't jitter as they tick.
public enum ChirpType {
    /// The note title's font design: SF Pro in Pond, the New York serif in v2 (unchanged).
    public static func noteTitleDesign(in design: ChirpDesign) -> Font.Design {
        switch design {
        case .pond: .default
        case .v2: .serif
        }
    }
    /// The weight display titles (note titles, the library's day headers) take: bold in Pond, semibold in v2.
    public static func displayWeight(in design: ChirpDesign) -> Font.Weight {
        switch design {
        case .pond: .bold
        case .v2: .semibold
        }
    }
    /// The current design's display face and weight, for `pondFont(_:weight:design:)` call sites.
    public static var displayDesign: Font.Design { noteTitleDesign(in: ChirpDesign.current) }
    public static var displayWeight: Font.Weight { displayWeight(in: ChirpDesign.current) }
    /// A note title: 26 bold SF Pro in Pond (26 semibold New York in v2).
    public static func noteTitle(_ size: CGFloat = 26) -> Font {
        .system(size: size, weight: displayWeight, design: displayDesign)
    }
    /// A section header inside a note.
    public static let h2: Font = .system(size: 19, weight: .semibold)
    /// A library list title.
    public static let listTitle: Font = .system(size: 13, weight: .semibold)
    /// A library meta line.
    public static let meta: Font = .system(size: 12)
    /// Body text; pair with `bodyLineSpacing` for the 1.5 line height.
    public static let body: Font = .system(size: 15)
    public static let bodyLineSpacing: CGFloat = 7.5
    /// The timer's face: SF Pro Rounded in Pond, plain SF Pro in v2 (unchanged).
    public static func timerDesign(in design: ChirpDesign) -> Font.Design { design == .pond ? .rounded : .default }
    /// Timer text with tabular digits (SwiftUI).
    public static func timer(_ size: CGFloat = 15, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: timerDesign(in: ChirpDesign.current)).monospacedDigit()
    }
    /// Timer text with tabular digits (AppKit).
    public static func timerFont(_ size: CGFloat = 13, weight: NSFont.Weight = .medium) -> NSFont {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        guard ChirpDesign.current == .pond, let rounded = font.fontDescriptor.withDesign(.rounded) else { return font }
        return NSFont(descriptor: rounded, size: size) ?? font
    }
}

/// The round-bird brand glyph: the operator-approved pixels (`Assets/ChirpGlyph.png`, copied from
/// `android/artwork/chirp-icons/approved-glyph.png` verbatim), shipped as a template image so the
/// system or a koi tint colours it. No redrawn or cut-out version of the bird ships.
public enum ChirpBrand {
    /// The glyph as a template image: tint it with `contentTintColor` (AppKit) or `tinted(_:size:)`.
    @MainActor
    public static func glyph() -> NSImage? {
        let image = Bundle.main.image(forResource: "ChirpGlyph")
            ?? NSImage(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Assets/ChirpGlyph.png"))
        image?.isTemplate = true
        return image
    }

    /// The app icon's pond artwork (the koi-patterned bird on a lily pad under the moon): the welcome hero. From the
    /// bundle's icon when installed, else `Assets/AppIcon.png` (unbundled runs and the snapshots).
    @MainActor
    public static func pond() -> NSImage? {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Assets/AppIcon.png")
        return NSImage(contentsOf: file) ?? NSApp?.applicationIconImage
    }

    /// The glyph pre-tinted for SwiftUI, rendered at 2× so it stays crisp.
    @MainActor
    public static func tinted(_ tint: Color, size: CGFloat) -> NSImage? {
        guard let glyph = glyph(), let cg = glyph.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let tintNS = NSColor(tint).usingColorSpace(.sRGB) else { return nil }
        let scale: CGFloat = 2
        let pixels = Int(size * scale)
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cg, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        context.setBlendMode(.sourceIn)
        context.setFillColor(tintNS.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let tinted = context.makeImage() else { return nil }
        return NSImage(cgImage: tinted, size: NSSize(width: size, height: size))
    }
}

/// Explicit content sizing. Each window/model owns its instance; no shared mutable font state.
@MainActor @Observable
public final class ChirpTextSize {
    public static let steps: [CGFloat] = [1, 1.15, 1.3, 1.5, 1.75, 2]
    public private(set) var factor: CGFloat
    /// Called with the new factor after each change the user makes (never for `restore`): the owner stores it.
    @ObservationIgnored public var onChange: ((CGFloat) -> Void)?
    public init(factor: CGFloat = 1) { self.factor = Self.nearestStep(factor) }
    private static func nearestStep(_ factor: CGFloat) -> CGFloat {
        guard factor.isFinite else { return 1 }
        return steps.min(by: { abs($0 - factor) < abs($1 - factor) }) ?? 1
    }
    public var percent: String { "\(Int((factor * 100).rounded()))%" }
    public var canIncrease: Bool { factor < 2 }
    public var canDecrease: Bool { factor > 1 }
    public func increase() { change(Self.steps.first(where: { $0 > factor }) ?? 2) }
    public func decrease() { change(Self.steps.last(where: { $0 < factor }) ?? 1) }
    public func reset() { change(1) }
    /// Opens at a remembered size without reporting it back as a change.
    public func restore(_ factor: CGFloat) { self.factor = Self.nearestStep(factor) }
    private func change(_ new: CGFloat) {
        guard new != factor else { return }
        factor = new
        onChange?(new)
    }
}

private struct ChirpTextScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
extension EnvironmentValues {
    var chirpTextScale: CGFloat {
        get { self[ChirpTextScaleKey.self] }
        set { self[ChirpTextScaleKey.self] = newValue }
    }
}

/// Content roles retain their hierarchy at every size. Native menu/toolbar control chrome remains native.
enum ChirpTextRole {
    case title, section, body, callout, meta, keycap, caption
    var points: CGFloat {
        switch self { case .title: 26; case .section: 19; case .body: 15; case .callout: 13; case .meta, .keycap, .caption: 12 }
    }
}
private struct PondFont: ViewModifier {
    @Environment(\.chirpTextScale) private var scale
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    let digits: Bool
    func body(content: Content) -> some View {
        let font = Font.system(size: size * scale, weight: weight, design: design)
        content.font(digits ? font.monospacedDigit() : font)
    }
}
extension View {
    func pondFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default, digits: Bool = false) -> some View {
        modifier(PondFont(size: size, weight: weight, design: design, digits: digits))
    }
    func pondFont(_ role: ChirpTextRole, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        pondFont(role.points, weight: weight, design: design)
    }
}

/// The History window's text size (Notes has View ▸ Bigger/Smaller Text): a toolbar menu with the same steps.
struct TextSizeControl: View {
    let size: ChirpTextSize
    var body: some View {
        Menu {
            Text("Text size: " + size.percent)
            Button("Bigger Text", action: size.increase).keyboardShortcut("+", modifiers: .command).disabled(!size.canIncrease)
            Button("Smaller Text", action: size.decrease).keyboardShortcut("-", modifiers: .command).disabled(!size.canDecrease)
            Button("Actual Size", action: size.reset).keyboardShortcut("0", modifiers: .command).disabled(size.factor == 1)
        } label: {
            Label("Text Size", systemImage: "textformat.size")
        }
        .help("Text size: " + size.percent + " (up to 200%)")
        .accessibilityLabel("Text Size")
        .accessibilityValue(size.percent)
    }
}

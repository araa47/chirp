import Foundation
import Testing
@testable import ChirpIOSCore

/// The Pond tokens pinned to the #404 table (the values the Mac's `ChirpUI/Theme.swift` and Android's
/// `ui/ChirpTheme.kt` use), so iOS can't drift from the other two apps, and their WCAG contrast.
@Suite struct PondTests {
    private func hex(_ c: ChirpColor.RGB) -> UInt32 {
        func byte(_ v: Double) -> UInt32 { UInt32((v * 255).rounded()) }
        return byte(c.r) << 16 | byte(c.g) << 8 | byte(c.b)
    }

    private func luminance(_ c: ChirpColor.RGB) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }

    private func contrast(_ a: ChirpColor.RGB, _ b: ChirpColor.RGB) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    typealias Token = (light: ChirpColor.RGB, dark: ChirpColor.RGB)

    private func blend(_ top: ChirpColor.RGB, over bottom: ChirpColor.RGB, _ alpha: Double) -> ChirpColor.RGB {
        (top.r * alpha + bottom.r * (1 - alpha), top.g * alpha + bottom.g * (1 - alpha), top.b * alpha + bottom.b * (1 - alpha))
    }

    @Test func tokensMatchTheSpecTable() {
        let table: [(String, Token, UInt32, UInt32)] = [
            ("background", ChirpColor.Pond.background, 0xF3F3F1, 0x000000),
            ("surface", ChirpColor.Pond.surface, 0xFFFFFF, 0x161616),
            ("surfaceRaised", ChirpColor.Pond.surfaceRaised, 0xF3F3F1, 0x232322),
            ("ink", ChirpColor.Pond.ink, 0x000000, 0xFFFFFF),
            ("body", ChirpColor.Pond.body, 0x2B2B2B, 0xE3E3E1),
            ("inkMuted", ChirpColor.Pond.inkMuted, 0x646462, 0x9B9B98),
            ("inkMutedHighContrast", ChirpColor.Pond.inkMutedHighContrast, 0x4A4A48, 0xB8B8B5),
            ("faint", ChirpColor.Pond.faint, 0xB3B3B0, 0x4A4A48),
            ("track", ChirpColor.Pond.track, 0xE6E6E3, 0x2E2E2C),
            ("border", ChirpColor.Pond.border, 0x000000, 0xFFFFFF),
            ("inkWash", ChirpColor.Pond.inkWash, 0x000000, 0xFFFFFF),
            ("segThumb", ChirpColor.Pond.segThumb, 0xFFFFFF, 0x3C3C3A),
            ("focus", ChirpColor.Pond.focus, 0x000000, 0xFFFFFF),
            ("koi", ChirpColor.Pond.koi, 0x000000, 0xFFFFFF),
            ("koiDecor", ChirpColor.Pond.koiDecor, 0x000000, 0xFFFFFF),
            ("koiContainer", ChirpColor.Pond.koiContainer, 0xEDEDED, 0x323232),
            ("onKoiContainer", ChirpColor.Pond.onKoiContainer, 0x000000, 0xFFFFFF),
            ("onKoi", ChirpColor.Pond.onKoi, 0xFFFFFF, 0x000000),
            ("moon", ChirpColor.Pond.moon, 0x7A5200, 0xF0B74A),
            ("moonFill", ChirpColor.Pond.moonFill, 0xEAD3A4, 0x69532A),
            ("onMoonFill", ChirpColor.Pond.onMoonFill, 0x000000, 0xFFFFFF),
            ("lily", ChirpColor.Pond.lily, 0x1B6E30, 0x5FD27A),
            ("record", ChirpColor.Pond.record, 0xC4141F, 0xFF6B6B),
            ("onRecord", ChirpColor.Pond.onRecord, 0xFFFFFF, 0x000000),
            ("errorContainer", ChirpColor.Pond.errorContainer, 0xFBE4E2, 0x3D1416),
            ("onErrorContainer", ChirpColor.Pond.onErrorContainer, 0xA8101A, 0xFF8A8A),
            ("warningContainer", ChirpColor.Pond.warningContainer, 0xFBECD8, 0x3A2A10),
            ("onWarningContainer", ChirpColor.Pond.onWarningContainer, 0x9A4A00, 0xFFB65A),
            ("camel", ChirpColor.Pond.camel, 0xA46F3C, 0xD3A271),
            ("oxblood", ChirpColor.Pond.oxblood, 0x7C1D2B, 0xE0697A),
            ("olive", ChirpColor.Pond.olive, 0x5A6230, 0xB1BA74),
            ("cobalt", ChirpColor.Pond.cobalt, 0x2446CF, 0x7D95FF),
            ("blush", ChirpColor.Pond.blush, 0xD99A8A, 0xF0BFB1),
            ("sage", ChirpColor.Pond.sage, 0x7F9B78, 0xA9C3A2),
            ("stone", ChirpColor.Pond.stone, 0x8B8478, 0xB8B0A3),
            ("saffron", ChirpColor.Pond.saffron, 0xC98A10, 0xF0B74A),
        ]
        for (name, token, light, dark) in table {
            #expect(hex(token.light) == light, "\(name) light")
            #expect(hex(token.dark) == dark, "\(name) dark")
        }
        #expect(ChirpColor.Pond.borderOpacity == (0.12, 0.14) && ChirpColor.Pond.borderOpacityHighContrast == (0.40, 0.35))
        #expect(ChirpColor.Pond.inkWashOpacity == (0.06, 0.10) && ChirpColor.Pond.focusOpacity == (0.45, 0.55))
        #expect(ChirpColor.Pond.accents.count == 8 && ChirpColor.Pond.onAccent.count == 8)
    }

    /// The surfaces text sits on, as opaque colours per theme: bg, card, tile, ink-wash over card and bg, tint-wash over card.
    private func surfaces(dark: Bool) -> [(String, ChirpColor.RGB)] {
        func pick(_ t: Token) -> ChirpColor.RGB { dark ? t.dark : t.light }
        let wash = dark ? ChirpColor.Pond.inkWashOpacity.dark : ChirpColor.Pond.inkWashOpacity.light
        let bg = pick(ChirpColor.Pond.background), card = pick(ChirpColor.Pond.surface), ink = pick(ChirpColor.Pond.inkWash)
        return [("bg", bg), ("card", card), ("tile", pick(ChirpColor.Pond.surfaceRaised)),
                ("inkWash/card", blend(ink, over: card, wash)), ("inkWash/bg", blend(ink, over: bg, wash)),
                ("tintWash/card", pick(ChirpColor.Pond.koiContainer))]
    }

    @Test func textTokensMeetWCAGAAOnEverySurface() {
        let text: [(String, Token, Bool)] = [
            ("ink", ChirpColor.Pond.ink, true), ("body", ChirpColor.Pond.body, true),
            ("inkMuted", ChirpColor.Pond.inkMuted, true), ("inkMuted IC", ChirpColor.Pond.inkMutedHighContrast, true),
            ("lily", ChirpColor.Pond.lily, true), ("record", ChirpColor.Pond.record, true),
            ("moon", ChirpColor.Pond.moon, false),
        ]
        for dark in [false, true] {
            for (surfaceName, surface) in surfaces(dark: dark) {
                for (name, token, _) in text {
                    // Increase Contrast only ever raises the ratio, so it must clear the same bar.
                    #expect(contrast(dark ? token.dark : token.light, surface) >= 4.5, "\(name) on \(surfaceName) \(dark ? "dark" : "light")")
                }
            }
        }
        // AI text also sits on the saffron wash at 15% over the card.
        for dark in [false, true] {
            let card = dark ? ChirpColor.Pond.surface.dark : ChirpColor.Pond.surface.light
            let saffron = dark ? ChirpColor.Pond.saffron.dark : ChirpColor.Pond.saffron.light
            let moon = dark ? ChirpColor.Pond.moon.dark : ChirpColor.Pond.moon.light
            #expect(contrast(moon, blend(saffron, over: card, 0.15)) >= 4.5, "moon on saffron15/card \(dark)")
        }
    }

    @Test func measuredPairingsMatchTheSpecMinimums() {
        // §2.3: the lowest ratio across every surface, to two decimals, so a drifting hex shows up here.
        func minimum(_ token: Token, dark: Bool) -> Double {
            surfaces(dark: dark).map { contrast(dark ? token.dark : token.light, $0.1) }.min()!
        }
        #expect(minimum(ChirpColor.Pond.ink, dark: false) > 16.5 && minimum(ChirpColor.Pond.ink, dark: true) > 12.8)
        #expect(minimum(ChirpColor.Pond.inkMuted, dark: false) > 4.67 && minimum(ChirpColor.Pond.inkMuted, dark: true) > 4.59)
        #expect(minimum(ChirpColor.Pond.inkMutedHighContrast, dark: false) > 6.99 && minimum(ChirpColor.Pond.inkMutedHighContrast, dark: true) > 6.44)
        #expect(minimum(ChirpColor.Pond.lily, dark: false) > 4.98 && minimum(ChirpColor.Pond.lily, dark: true) > 6.7)
        #expect(minimum(ChirpColor.Pond.record, dark: false) > 4.77 && minimum(ChirpColor.Pond.record, dark: true) > 4.61)
    }

    @Test func filledTokensKeepTheirTextReadable() {
        let pairs: [(String, Token, Token)] = [
            ("onKoi on koi", ChirpColor.Pond.onKoi, ChirpColor.Pond.koi),
            ("onKoiContainer on koiContainer", ChirpColor.Pond.onKoiContainer, ChirpColor.Pond.koiContainer),
            ("onMoonFill on moonFill", ChirpColor.Pond.onMoonFill, ChirpColor.Pond.moonFill),
            ("onRecord on record", ChirpColor.Pond.onRecord, ChirpColor.Pond.record),
            ("onErrorContainer on errorContainer", ChirpColor.Pond.onErrorContainer, ChirpColor.Pond.errorContainer),
            ("onWarningContainer on warningContainer", ChirpColor.Pond.onWarningContainer, ChirpColor.Pond.warningContainer),
        ]
        for (name, ink, fill) in pairs {
            #expect(contrast(ink.light, fill.light) >= 4.5, "\(name) light")
            #expect(contrast(ink.dark, fill.dark) >= 4.5, "\(name) dark")
        }
    }

    @Test func initialsOnAnAccentDiscReadInBothThemes() {
        for (i, accent) in ChirpColor.Pond.accents.enumerated() {
            let on = ChirpColor.Pond.onAccent[i]
            #expect(contrast(on.light, accent.light) >= 4.5, "accent \(i) light")
            #expect(contrast(on.dark, accent.dark) >= 4.5, "accent \(i) dark")
        }
    }

    /// Non-text UI needs 3:1: the record dot, the switch's on-track, the muted control outline.
    @Test func controlsStandOutAsUIComponents() {
        for dark in [false, true] {
            for (name, surface) in surfaces(dark: dark) where ["bg", "card", "tile"].contains(name) {
                for token in [ChirpColor.Pond.record, ChirpColor.Pond.lily, ChirpColor.Pond.inkMuted] {
                    #expect(contrast(dark ? token.dark : token.light, surface) >= 3, "\(name) \(dark)")
                }
            }
        }
    }

    @Test func theTintIsInkAndNeverAStatus() {
        #expect(hex(ChirpColor.Pond.koi.light) == hex(ChirpColor.Pond.ink.light) && hex(ChirpColor.Pond.koi.dark) == hex(ChirpColor.Pond.ink.dark))
        #expect(hex(ChirpColor.Pond.koiDecor.light) == hex(ChirpColor.Pond.ink.light))
        #expect(contrast(ChirpColor.Pond.onKoi.light, ChirpColor.Pond.koi.light) > 20)
    }

    @Test func ripplePeriodShrinksAsSpeechPeaks() {
        #expect(Ripple.period(level: 0) == Ripple.periodAtSilence)
        #expect(Ripple.periodAtSilence == 1.6 && Ripple.periodAtPeak == 0.6)
        #expect(abs(Ripple.period(level: 1) - 0.6) < 1e-9)
        #expect(abs(Ripple.period(level: 0.5) - 1.1) < 1e-9)
        #expect(Ripple.period(level: 0.8) < Ripple.period(level: 0.2))
        #expect(abs(Ripple.period(level: 2) - 0.6) < 1e-9, "levels clamp high")
        #expect(abs(Ripple.period(level: -1) - 1.6) < 1e-9, "levels clamp low")
    }

    @Test func rippleClockPhaseAdvancesWithinOneCycle() {
        let base = Date(timeIntervalSinceReferenceDate: 100)
        for level in [0.0, 0.35, 1.0] {
            let period = Ripple.period(level: level)
            let before = Ripple.clockPhase(at: base, level: level)
            let after = Ripple.clockPhase(at: base.addingTimeInterval(period / 2), level: level)
            #expect((0..<1).contains(before))
            #expect(abs(abs(after - before) - 0.5) < 1e-6, "level \(level)")
        }
    }

    @Test func guttersAndRadiiFollowTheGrid() {
        #expect(ChirpSpacing.gutter(.compact) == 16 && ChirpSpacing.gutter(nil) == 16)
        #expect(ChirpSpacing.gutter(.regular) == 24)
        #expect([ChirpSpacing.s4, ChirpSpacing.s8, ChirpSpacing.s12, ChirpSpacing.s16, ChirpSpacing.s24,
                 ChirpSpacing.s32, ChirpSpacing.s48] == [4, 8, 12, 16, 24, 32, 48])
        #expect([ChirpRadius.control, ChirpRadius.row, ChirpRadius.panel, ChirpRadius.sheet] == [6, 10, 18, 28])
        #expect([ChirpRadius.card, ChirpRadius.tile, ChirpRadius.field] == [18, 14, 12])
    }
}

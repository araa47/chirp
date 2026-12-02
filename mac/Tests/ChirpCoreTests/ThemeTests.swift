import Foundation
import Testing
@testable import ChirpUI

/// The Pond and Graphite tokens' contrast, computed the WCAG way (as `HUDColorsTests` does for the HUD): every
/// text-capable token must read on the surfaces it lands on, in both light and dark.
@Suite struct ChirpThemeTests {
    private func luminance(_ c: ChirpColor.RGB) -> Double {
        func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
    }
    private func contrast(_ a: ChirpColor.RGB, _ b: ChirpColor.RGB) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Both tables, Pond and the v2 Graphite one, meet the same bars.
    @Test(arguments: ChirpDesign.allCases)
    func textTokensMeetWCAGAAOnBackgroundAndSurface(design: ChirpDesign) {
        typealias T = ChirpColor.Token
        for surface in [T.background, .surface].map({ $0.pair(in: design) }) {
            for token in [T.ink, .inkMuted, .koi, .moon, .lily].map({ $0.pair(in: design) }) {
                #expect(contrast(token.light, surface.light) >= 4.5, "\(design): \(token.light) on light \(surface.light)")
                #expect(contrast(token.dark, surface.dark) >= 4.5, "\(design): \(token.dark) on dark \(surface.dark)")
            }
        }
    }

    @Test(arguments: ChirpDesign.allCases)
    func koiFillsKeepTheirTextReadable(design: ChirpDesign) {
        let (koi, onKoi) = (ChirpColor.Token.koi.pair(in: design), ChirpColor.Token.onKoi.pair(in: design))
        let (container, onContainer) = (ChirpColor.Token.koiContainer.pair(in: design), ChirpColor.Token.onKoiContainer.pair(in: design))
        #expect(contrast(onKoi.light, koi.light) >= 4.5)
        #expect(contrast(onKoi.dark, koi.dark) >= 4.5)
        #expect(contrast(onContainer.light, container.light) >= 4.5)
        #expect(contrast(onContainer.dark, container.dark) >= 4.5)
    }

    /// The dark sidebar selection uses koiContainer; its ink dims for the snippet and meta lines but
    /// stays readable at body-text contrast (#303: the meta line is text people read, not a 3:1 UI mark). Graphite's
    /// dark pair is derived (not in the prototype), so this is the test that proves it.
    @Test(arguments: ChirpDesign.allCases)
    func sidebarSelectionInkStaysReadableOnTheKoiPill(design: ChirpDesign) {
        func blend(_ a: ChirpColor.RGB, over b: ChirpColor.RGB, alpha: Double) -> ChirpColor.RGB {
            (r: a.r * alpha + b.r * (1 - alpha), g: a.g * alpha + b.g * (1 - alpha), b: a.b * alpha + b.b * (1 - alpha))
        }
        for dark in [false, true] {
            let pill = ChirpColor.Token.koiContainer.pair(in: design), ink = ChirpColor.Token.onKoiContainer.pair(in: design)
            let (koi, on) = dark ? (pill.dark, ink.dark) : (pill.light, ink.light)
            #expect(contrast(on, koi) >= 4.5, "\(design) dark=\(dark)")
            #expect(contrast(blend(on, over: koi, alpha: RowInk.snippetOnPill), koi) >= 4.5, "\(design) dark=\(dark)")
            #expect(contrast(blend(on, over: koi, alpha: RowInk.metaOnPill), koi) >= 4.5, "\(design) dark=\(dark)")
        }
    }

    /// `record` is the record/stop dot, not body text: WCAG AA for UI components is 3:1.
    @Test(arguments: ChirpDesign.allCases)
    func recordDotStandsOutEnough(design: ChirpDesign) {
        let (record, background) = (ChirpColor.Token.record.pair(in: design), ChirpColor.Token.background.pair(in: design))
        #expect(contrast(record.light, background.light) >= 3)
        #expect(contrast(record.dark, background.dark) >= 3)
    }

    private func blend(_ a: ChirpColor.RGB, over b: ChirpColor.RGB, alpha: Double) -> ChirpColor.RGB {
        (r: a.r * alpha + b.r * (1 - alpha), g: a.g * alpha + b.g * (1 - alpha), b: a.b * alpha + b.b * (1 - alpha))
    }

    /// The surfaces the black-and-white design puts text on (issue #404 §2.3): the page, the card, the tile, the ink
    /// wash over the card and over the page, and the tint wash (a selected row) over the card. The washes are blended
    /// from their real alphas, not the stored opaque stand-ins.
    private func textSurfaces(dark: Bool) -> [(String, ChirpColor.RGB)] {
        let p = ChirpColor.Pond.self
        let (bg, card, tile) = dark ? (p.background.dark, p.surface.dark, p.surfaceRaised.dark)
                                    : (p.background.light, p.surface.light, p.surfaceRaised.light)
        let wash: ChirpColor.RGB = dark ? (1, 1, 1) : (0, 0, 0)
        let ink = ChirpColor.Token.inkWash.washAlpha(increaseContrast: false)!, tint = ChirpColor.Token.koiContainer.washAlpha(increaseContrast: false)!
        return [("bg", bg), ("card", card), ("tile", tile),
                ("inkWash/card", blend(wash, over: card, alpha: dark ? ink.dark : ink.light)),
                ("inkWash/bg", blend(wash, over: bg, alpha: dark ? ink.dark : ink.light)),
                ("tintWash/card", blend(wash, over: card, alpha: dark ? tint.dark : tint.light))]
    }

    /// The §2.3 table: every text token, on every surface it lands on, in light and dark, with the measured minimum
    /// pinned so a hand edit to the table shows up here.
    @Test func pondTextMeetsTheDesignSystemContrastTable() {
        let p = ChirpColor.Pond.self
        let rows: [(String, ChirpColor.Pair, Double, Double)] = [
            ("ink", p.ink, 16.56, 12.83), ("body", p.body, 11.17, 9.98), ("inkMuted", p.inkMuted, 4.68, 4.60),
            ("inkMuted IC", p.inkMutedContrast, 7.00, 6.45), ("lily", p.lily, 4.99, 6.71), ("record", p.record, 4.78, 4.62),
        ]
        for (name, pair, light, dark) in rows {
            let minLight = textSurfaces(dark: false).map { contrast(pair.light, $0.1) }.min()!
            let minDark = textSurfaces(dark: true).map { contrast(pair.dark, $0.1) }.min()!
            #expect(minLight >= 4.5 && minDark >= 4.5, "\(name): \(minLight) / \(minDark)")
            #expect(abs(minLight - light) < 0.01, "\(name) light: \(minLight)")
            #expect(abs(minDark - dark) < 0.01, "\(name) dark: \(minDark)")
        }
        // AI text on its surfaces, including a 15% saffron wash on the card.
        for dark in [false, true] {
            let saffron15 = blend(dark ? p.saffron.dark : p.saffron.light, over: dark ? p.surface.dark : p.surface.light, alpha: 0.15)
            for (name, surface) in textSurfaces(dark: dark).prefix(4) + [("saffron15/card", saffron15)] {
                #expect(contrast(dark ? p.moon.dark : p.moon.light, surface) >= 4.5, "moon on \(name), dark=\(dark)")
            }
        }
    }

    /// Text on the fills: on-tint on ink, ink on the AI fill, on-record on red, and the banner pairs.
    @Test func pondFillsCarryTheirText() {
        let p = ChirpColor.Pond.self
        let pairs: [(String, ChirpColor.Pair, ChirpColor.Pair, Double)] = [
            ("onKoi on koi", p.onKoi, p.koi, 21), ("onMoonFill on moonFill", p.onMoonFill, p.moonFill, 7.31),
            ("onRecord on record", p.onRecord, p.record, 6.05), ("warning", p.onWarningContainer, p.warningContainer, 5.39),
            ("error", p.onErrorContainer, p.errorContainer, 6.28), ("onKoiContainer", p.onKoiContainer, p.koiContainer, 12),
        ]
        for (name, text, fill, minimum) in pairs {
            #expect(contrast(text.light, fill.light) >= minimum, "\(name) light")
            #expect(contrast(text.dark, fill.dark) >= minimum, "\(name) dark")
        }
    }

    /// Non-text UI needs 3:1: the green switch track, `inkMuted` as a control outline, and the record dot.
    @Test func pondControlsStandOffTheirSurfaces() {
        let p = ChirpColor.Pond.self
        for dark in [false, true] {
            let pick = { (pair: ChirpColor.Pair) in dark ? pair.dark : pair.light }
            for surface in [p.surface, p.background].map(pick) { #expect(contrast(pick(p.lily), surface) >= 3, "lily dark=\(dark)") }
            for surface in [p.surface, p.background, p.surfaceRaised].map(pick) {
                #expect(contrast(pick(p.inkMuted), surface) >= 3, "outline dark=\(dark)")
                #expect(contrast(pick(p.record), surface) >= 3, "record dark=\(dark)")
            }
        }
    }

    /// The Mac AccentColor asset (#000000 / #737371): AppKit draws white labels and glyphs on it (checked boxes,
    /// switches, default buttons), so white must read on it, and in dark it must stand off the card.
    @Test func theNativeAccentCarriesWhiteLabels() {
        let white: ChirpColor.RGB = (1, 1, 1), accent = ChirpColor.Pond.nativeAccent
        #expect(contrast(white, accent.light) >= 4.5)
        #expect(contrast(white, accent.dark) >= 4.5)
        #expect(contrast(accent.dark, ChirpColor.Pond.surface.dark) >= 3)
        // The asset in the bundle is the same pair.
        let asset = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Assets.xcassets/AccentColor.colorset/Contents.json")
        if let data = try? Data(contentsOf: asset), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let colors = json["colors"] as? [[String: Any]] {
            let rgb = colors.map { entry -> ChirpColor.RGB in
                let c = (entry["color"] as? [String: Any])?["components"] as? [String: String] ?? [:]
                return (Double(c["red"] ?? "") ?? -1, Double(c["green"] ?? "") ?? -1, Double(c["blue"] ?? "") ?? -1)
            }
            #expect(rgb.count == 2)
            for (got, want) in zip(rgb, [accent.light, accent.dark]) {
                #expect(abs(got.r - want.r) < 0.003 && abs(got.g - want.g) < 0.003 && abs(got.b - want.b) < 0.003, "\(got)")
            }
        }
    }

    /// Increase Contrast swaps `inkMuted` and `border` for their high-contrast values in Pond, and nothing else; v2
    /// keeps its table.
    @Test func increaseContrastSwapsMutedInkAndBorder() {
        typealias T = ChirpColor.Token
        let p = ChirpColor.Pond.self
        #expect(T.inkMuted.pair(in: .pond, increaseContrast: true).light == p.inkMutedContrast.light)
        #expect(T.inkMuted.pair(in: .pond, increaseContrast: true).dark == p.inkMutedContrast.dark)
        #expect(T.border.pair(in: .pond, increaseContrast: true).dark == p.borderContrast.dark)
        for token in T.allCases where token != .inkMuted && token != .border {
            #expect(token.pair(in: .pond, increaseContrast: true).light == token.pair(in: .pond).light, "\(token)")
        }
        for token in T.allCases {
            #expect(token.pair(in: .v2, increaseContrast: true).dark == token.pair(in: .v2).dark, "\(token)")
        }
        #expect(T.border.washAlpha(increaseContrast: true)! == (0.40, 0.35))
        #expect(T.border.washAlpha(increaseContrast: false)! == (0.12, 0.14))
    }

    /// The selected row on the grey sidebar: the tint wash composited over `surfaceRaised`. Its meta text still reads
    /// on it, and it stands apart from the sidebar.
    @Test func theSidebarSelectionWashKeepsMutedTextReadable() {
        let p = ChirpColor.Pond.self
        for dark in [false, true] {
            let pill = ChirpColor.washRGB(.koiContainer, over: .surfaceRaised, dark: dark, in: .pond)
            // Light rows keep the muted ink on the pill; dark rows dim the pill's own ink instead (`RowInk`).
            let meta = dark ? blend(p.onKoiContainer.dark, over: pill, alpha: RowInk.snippetOnPill) : p.inkMuted.light
            #expect(contrast(meta, pill) >= 4.5, "dark=\(dark)")
            #expect(contrast(dark ? p.ink.dark : p.ink.light, pill) >= 7, "dark=\(dark)")
            #expect(contrast(pill, dark ? p.surfaceRaised.dark : p.surfaceRaised.light) > 1.1, "dark=\(dark)")
        }
        #expect(ChirpColor.washRGB(.koiContainer, over: .surfaceRaised, dark: false, in: .v2) == ChirpColor.Graphite.koiContainer.light)
    }

    /// Accents are fills: the speaker chip's name is ink on the hue's wash, which reads on every slot.
    @Test func speakerNamesReadOnEveryAccentWash() {
        let card = ChirpColor.Pond.surface
        for i in 0..<8 {
            let light = blend(SpeakerPalette.light[i], over: card.light, alpha: SpeakerPalette.tint.light)
            let dark = blend(SpeakerPalette.dark[i], over: card.dark, alpha: SpeakerPalette.tint.dark)
            #expect(contrast(ChirpColor.Pond.ink.light, light) >= 12, "slot \(i + 1) light")
            #expect(contrast(ChirpColor.Pond.ink.dark, dark) >= 12, "slot \(i + 1) dark")
        }
        // Slots 1–7 are the accents in palette order; slot 8 is neutral (inkMuted), never the AI saffron.
        for i in 0..<7 { #expect(SpeakerPalette.light[i] == ChirpColor.Pond.accents[i].light) }
        #expect(SpeakerPalette.light[7] == ChirpColor.Pond.inkMuted.light && SpeakerPalette.dark[7] == ChirpColor.Pond.inkMuted.dark)
    }

    /// The numbers the ship plan's section 5 quotes for Graphite, so a hand edit to the table shows up here.
    @Test func graphiteMatchesThePlannedContrast() {
        let g = ChirpColor.Graphite.self
        #expect(abs(contrast(g.ink.light, g.background.light) - 17.05) < 0.01)
        #expect(abs(contrast(g.inkMuted.light, g.background.light) - 6.97) < 0.01)
        #expect(abs(contrast(g.koi.light, g.background.light) - 5.70) < 0.01)
        #expect(abs(contrast(g.koi.dark, g.background.dark) - 6.82) < 0.01)
        #expect(abs(contrast(g.onKoi.light, g.koi.light) - 6.46) < 0.01)
        #expect(abs(contrast(g.onKoi.dark, g.koi.dark) - 6.97) < 0.01)
    }

    /// The PR 5 accent asset (light #2F6FE0, dark #4B86E8): macOS draws white labels on the accent, so white must
    /// read on it (4.5 in light; 3:1 UI-component level in dark). The prototype's #5B9BFF would fail as a fill.
    @Test func theGraphiteAccentFillCarriesWhiteLabels() {
        let white: ChirpColor.RGB = (1, 1, 1)
        #expect(contrast(white, ChirpColor.hex(0x2F6FE0)) >= 4.5)
        #expect(contrast(white, ChirpColor.hex(0x4B86E8)) >= 3)
        #expect(contrast(white, ChirpColor.hex(0x5B9BFF)) < 3)
    }

    /// The HUD's accent (revised words, the word waveform) on its opaque stand-in surface, in either design.
    @Test(arguments: ChirpDesign.allCases)
    func theHUDAccentReadsOnTheHUDSurface(design: ChirpDesign) {
        let (action, surface) = (HUDColors.actionRGB(in: design), HUDColors.surfaceRGB(in: design))
        #expect(contrast(action.light, surface.light) >= 4.5)
        #expect(contrast(action.dark, surface.dark) >= 4.5)
        #expect(contrast(HUDColors.errorDark, surface.dark) >= 4.5)
        #expect(contrast(HUDColors.errorLight, surface.light) >= 4.5)
    }

    @Test func ripplePeriodShrinksAsSpeechPeaks() {
        #expect(Ripple.period(level: 0) == Ripple.periodAtSilence)
        #expect(abs(Ripple.period(level: 1) - Ripple.periodAtPeak) < 1e-9)
        #expect(abs(Ripple.period(level: 0.5) - 1.1) < 1e-9)
        #expect(Ripple.period(level: 0.8) < Ripple.period(level: 0.2))
        #expect(abs(Ripple.period(level: 2) - Ripple.periodAtPeak) < 1e-9, "levels clamp")
    }

    @Test func rippleClockPhaseAdvancesWithinOneCycle() {
        let base = Date(timeIntervalSinceReferenceDate: 100)
        #expect((0..<1).contains(Ripple.clockPhase(at: base, level: 0)))
        // Half a period later the phase is half a cycle on, whatever the level's period is.
        for level in [0.0, 0.35, 1.0] {
            let period = Ripple.period(level: level)
            let before = Ripple.clockPhase(at: base, level: level)
            let after = Ripple.clockPhase(at: base.addingTimeInterval(period / 2), level: level)
            #expect(abs(abs(after - before) - 0.5) < 1e-6, "level \(level)")  // half a cycle on, wrapping either way
        }
    }
}

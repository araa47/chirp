import AppKit

/// The building blocks of a Settings page in the grouped-form style of System Settings: a page title, then sections
/// (a small heading above a rounded card), each card holding rows separated by hairlines. A row is a title with its
/// control at the right and a help line under both, or (for wide controls) the title, the control and the help stacked.
/// Plain AppKit, because the Command Line Tools toolchain has no SwiftUI macro plugins; the colours are the design tokens.
@MainActor
enum SettingsLayout {
    /// The page's content width: the 520 pt detail column less a 20 pt gutter on each side.
    static let pageWidth: CGFloat = 480
    static let cardInset: CGFloat = 14
    /// Room for a control that fills a row: the page width less the card's insets.
    static let rowWidth: CGFloat = pageWidth - 2 * cardInset

    static let card = ChirpColor.dynamic(.surface)
    static let pageBackground = ChirpColor.dynamic(.background)
    static let sidebarBackground = ChirpColor.dynamic(.surfaceRaised)
    static let ink = ChirpColor.dynamic(.ink)
    static let inkMuted = ChirpColor.dynamic(.inkMuted)
    static let koiContainer = ChirpColor.dynamic(.koiContainer)
    static let onKoiContainer = ChirpColor.dynamic(.onKoiContainer)
    /// A small tonal tile (onboarding's feature icons). Pond: the ink wash (black 6% / white 10%). v2: the pale accent
    /// container in light, and in dark an accent fill at 28% over the surface.
    static let tonal = NSColor(name: "ChirpTonal") { appearance in
        let (r, g, b, a) = tonalRGBA(dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, in: ChirpDesign.current)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
    nonisolated static func tonalRGBA(dark: Bool, in design: ChirpDesign) -> (Double, Double, Double, Double) {
        if design == .pond, let wash = ChirpColor.Token.inkWash.washAlpha(increaseContrast: false) {
            return dark ? (1, 1, 1, wash.dark) : (0, 0, 0, wash.light)
        }
        let c = dark ? ChirpColor.Token.koi.pair(in: design).dark : ChirpColor.Token.koiContainer.pair(in: design).light
        return (c.r, c.g, c.b, dark ? 0.28 : 1)
    }
    static let onTonal = ChirpColor.dynamic(.onKoiContainer)

    /// Whether the black-and-white design's Settings recipes apply (v2 keeps its own look).
    static var isPond: Bool { ChirpDesign.current == .pond }

    /// Selected sidebar rows and active onboarding steps: in Pond an ink pill with on-tint text (the reference's tree
    /// view); v2 keeps its container.
    static let selection = NSColor(name: "ChirpSettingsSelection") { appearance in
        (isPondNow ? ChirpColor.dynamic(.koi) : ChirpColor.wash(.koiContainer, over: .surfaceRaised)).resolved(in: appearance)
    }
    static let onSelection = NSColor(name: "ChirpSettingsOnSelection") { appearance in
        ChirpColor.dynamic(isPondNow ? .onKoi : .onKoiContainer).resolved(in: appearance)
    }
    /// The icon tile or step number inside the selected row. On Pond's ink pill it inverts (an on-tint tile with an ink
    /// glyph); v2 keeps a koi tile in light and an ink tile in dark.
    static let selectionTile = NSColor(name: "ChirpSettingsSelectionTile") { appearance in
        (isPondNow ? ChirpColor.dynamic(.onKoi) : ChirpColor.dynamic(light: .koi, dark: .onKoi)).resolved(in: appearance)
    }
    static let onSelectionTile = NSColor(name: "ChirpSettingsOnSelectionTile") { appearance in
        (isPondNow ? ChirpColor.dynamic(.koi) : ChirpColor.dynamic(light: .onKoi, dark: .koi)).resolved(in: appearance)
    }
    static let onKoi = ChirpColor.dynamic(.onKoi)
    /// Row labels: ink in Pond, the system label colour in v2.
    static let label = NSColor(name: "ChirpSettingsLabel") { appearance in
        (isPondNow ? ChirpColor.dynamic(.ink) : NSColor.labelColor).resolved(in: appearance)
    }
    /// Help lines, captions, eyebrows and secondary values: `inkMuted` in Pond (AA on the card and the page), the system
    /// secondary label colour in v2.
    static let secondary = NSColor(name: "ChirpSettingsSecondary") { appearance in
        (isPondNow ? ChirpColor.dynamic(.inkMuted) : NSColor.secondaryLabelColor).resolved(in: appearance)
    }
    /// Hairlines between rows and around dark cards: `border` in Pond, the system separator in v2.
    static let hairline = NSColor(name: "ChirpSettingsHairline") { appearance in
        (isPondNow ? ChirpColor.dynamic(.border) : NSColor.separatorColor).resolved(in: appearance)
    }
    /// The design read inside a colour provider, which AppKit may call off the main actor.
    nonisolated static var isPondNow: Bool { ChirpDesign.current == .pond }

    /// The eyebrow above a group (recipe B1): 11 pt semibold, upper case, +0.22 tracking, muted.
    static func eyebrow(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(string: text.uppercased(with: Locale.current), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .kern: 0.22, .foregroundColor: secondary,
        ])
        label.setAccessibilityLabel(text)
        label.setAccessibilityRole(.staticText)
        return label
    }
}

/// A page title ("General") above the sections.
@MainActor
final class SettingsPageTitle: NSTextField {
    init(_ text: String) {
        super.init(frame: .zero)
        stringValue = text
        isEditable = false; isBordered = false; drawsBackground = false
        // The black-and-white design's page title is bold; v2 keeps its semibold.
        font = .systemFont(ofSize: 22, weight: ChirpDesign.current == .pond ? .bold : .semibold)
        textColor = SettingsLayout.label
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
}

/// One row in a card. `header` holds the title and the control side by side; the help line sits under it, full width.
@MainActor
final class SettingsRow: NSView {
    private let stack = NSStackView()
    private let divider = NSView()
    let title: String?

    /// - Parameters:
    ///   - title: the row's label; nil when the control carries its own (a checkbox).
    ///   - control: at the trailing edge beside the title, or under it when `stacked`.
    init(title: String?, control: NSView?, help: NSTextField? = nil, stacked: Bool = false, below: NSView? = nil) {
        // A Pond switch carries its row's title: the row shows it as the label, with the switch trailing.
        let switchTitle = title == nil ? (control as? SettingsSwitch)?.title : nil
        self.title = title ?? switchTitle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let vertical: CGFloat = SettingsLayout.isPond ? 11 : 10
        stack.edgeInsets = NSEdgeInsets(top: vertical, left: SettingsLayout.cardInset, bottom: vertical, right: SettingsLayout.cardInset)
        addSubview(stack)

        var label: NSTextField?
        if let rowTitle = title ?? switchTitle {
            let l = NSTextField(labelWithString: rowTitle)
            l.font = MenuStyle.font
            l.textColor = SettingsLayout.label
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label = l
        }
        if stacked {
            if let label { stack.addArrangedSubview(label) }
            if let control { stack.addArrangedSubview(control) }
        } else {
            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 12
            if let label {
                header.addArrangedSubview(label)
                let spacer = NSView()
                spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                header.addArrangedSubview(spacer)
            }
            if let control {
                control.setContentHuggingPriority(.required, for: .horizontal)
                header.addArrangedSubview(control)
            }
            stack.addArrangedSubview(header)
            header.widthAnchor.constraint(equalToConstant: SettingsLayout.rowWidth).isActive = true
            if switchTitle != nil {
                // The switch's own accessibility label is the title, so the label is only drawn.
                label?.setAccessibilityElement(false)
                header.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
            }
        }
        if let below { stack.addArrangedSubview(below) }
        if let help {
            help.preferredMaxLayoutWidth = SettingsLayout.rowWidth
            help.font = MenuStyle.secondaryFont
            stack.addArrangedSubview(help)
            help.widthAnchor.constraint(lessThanOrEqualToConstant: SettingsLayout.rowWidth).isActive = true
        }

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.isHidden = true
        addSubview(divider)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsLayout.cardInset),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: SettingsLayout.isPond ? -SettingsLayout.cardInset : 0),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
        if let title { setAccessibilityLabel(title) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// Rows after the first draw a hairline above themselves.
    var showsDivider: Bool {
        get { !divider.isHidden }
        set { divider.isHidden = !newValue }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { divider.layer?.backgroundColor = SettingsLayout.hairline.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance { divider.layer?.backgroundColor = SettingsLayout.hairline.cgColor }
    }

    override func layout() {
        super.layout()
        effectiveAppearance.performAsCurrentDrawingAppearance { divider.layer?.backgroundColor = SettingsLayout.hairline.cgColor }
    }
}

/// A rounded card of rows.
@MainActor
final class SettingsCard: NSView {
    private let stack = NSStackView()
    private(set) var rows: [SettingsRow] = []

    init(rows: [SettingsRow]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // Both designs round the card to 18 now (`ChirpRadius.card`); Pond draws no border in light, a hairline in dark,
        // and the reference's near-invisible card shadow in light. v2 keeps its separator border.
        layer?.cornerRadius = ChirpRadius.card
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        if SettingsLayout.isPond {
            layer?.masksToBounds = false
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowRadius = 10
            layer?.shadowOffset = NSSize(width: 0, height: -6)
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(equalToConstant: SettingsLayout.pageWidth),
        ])
        self.rows = rows
        for (i, row) in rows.enumerated() {
            row.showsDivider = i > 0
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        restyle()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private func restyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = SettingsLayout.card.cgColor
            if SettingsLayout.isPond {
                let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                layer?.borderColor = dark ? SettingsLayout.hairline.cgColor : NSColor.clear.cgColor
                layer?.shadowOpacity = dark ? 0 : 0.05
            } else {
                layer?.borderColor = NSColor.separatorColor.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }
}

/// A section: its heading in secondary grey above the card, with an optional footnote under it.
@MainActor
struct SettingsSection {
    var title: String?
    var rows: [SettingsRow]
    var footnote: NSTextField?

    init(_ title: String? = nil, _ rows: [SettingsRow], footnote: NSTextField? = nil) {
        self.title = title; self.rows = rows; self.footnote = footnote
    }

    func view() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let pond = SettingsLayout.isPond
        if let title {
            if pond {
                // The eyebrow: 6 in from the card's edge, 8 above it.
                let heading = SettingsLayout.eyebrow(title)
                stack.addArrangedSubview(Self.inset(heading))
                stack.setCustomSpacing(8, after: stack.arrangedSubviews.last!)
            } else {
                let heading = NSTextField(labelWithString: title)
                heading.font = .systemFont(ofSize: 12, weight: .semibold)
                heading.textColor = .secondaryLabelColor
                heading.setAccessibilityRole(.staticText)
                stack.addArrangedSubview(heading)
                stack.setCustomSpacing(6, after: heading)
            }
        }
        let card = SettingsCard(rows: rows)
        stack.addArrangedSubview(card)
        if let footnote {
            if pond {
                // The caption: 8 below the card, 6 in, muted.
                footnote.preferredMaxLayoutWidth = SettingsLayout.pageWidth - 12
                footnote.font = MenuStyle.secondaryFont
                footnote.textColor = SettingsLayout.secondary
                stack.setCustomSpacing(8, after: card)
                stack.addArrangedSubview(Self.inset(footnote))
            } else {
                footnote.preferredMaxLayoutWidth = SettingsLayout.pageWidth
                stack.addArrangedSubview(footnote)
            }
        }
        return stack
    }

    /// `view` 6 pt in from the card's leading edge (the eyebrow and caption inset).
    private static func inset(_ view: NSView) -> NSView {
        let row = NSStackView(views: [view])
        row.orientation = .horizontal
        row.alignment = .top
        row.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.widthAnchor.constraint(lessThanOrEqualToConstant: SettingsLayout.pageWidth).isActive = true
        return row
    }
}

/// A settings row that opens a detail page: the title on the left, a chevron on the right, and one button over both.
@MainActor
final class SettingsDisclosure: NSView {
    let button = NSButton()

    init(_ title: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: title)
        label.font = MenuStyle.font
        label.textColor = SettingsLayout.label
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        chevron.setAccessibilityElement(false)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, spacer, chevron])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.title = ""
        button.setAccessibilityLabel(title)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        addSubview(button)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: SettingsLayout.rowWidth),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 14),
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
}

/// A card of rows that fills its container's width (the lists inside Settings pages and the Saved voices page): the
/// `SettingsCard` look, with a hairline between rows inset by the card padding.
@MainActor
final class SettingsListCard: NSView {
    private let stack = NSStackView()

    init(rows: [NSView], padding: CGFloat = SettingsLayout.cardInset) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = ChirpRadius.card
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for (i, row) in rows.enumerated() {
            if i > 0 {
                let line = SettingsHairline()
                stack.addArrangedSubview(line)
                line.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: padding).isActive = true
                line.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -padding).isActive = true
            }
            let box = NSView()
            box.translatesAutoresizingMaskIntoConstraints = false
            row.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(row)
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
                row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
                row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padding),
                row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padding),
            ])
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        restyle()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private func restyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = SettingsLayout.card.cgColor
            layer?.borderColor = (dark ? SettingsLayout.hairline : NSColor.clear).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }
}

/// A 1 pt `border` hairline.
@MainActor
final class SettingsHairline: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        heightAnchor.constraint(equalToConstant: 1).isActive = true
        restyle()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private func restyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = SettingsLayout.hairline.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }
}

extension SettingsLayout {
    /// The Pond look for a scrolling list inside a card row (Never keep, Per-app styles): a tile-filled field with
    /// rounded corners instead of the bezelled white box. v2 keeps the bezel.
    static func styleListScroll(_ scroll: NSScrollView) {
        guard isPond else { return }
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = ChirpColor.dynamic(.surfaceRaised)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = ChirpRadius.field
        scroll.layer?.cornerCurve = .continuous
        scroll.layer?.masksToBounds = true
    }

    /// The red minus that removes a list row (a danger icon button in Pond; v2 keeps the grey filled circle).
    static func styleRemoveButton(_ button: NSButton) {
        guard isPond else { return }
        button.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: button.image?.accessibilityDescription)
        button.contentTintColor = ChirpColor.dynamic(.record)
    }

    /// A hairline between list rows in Pond (none in v2).
    static func listDivider(width: CGFloat) -> NSView? {
        guard isPond else { return nil }
        let line = SettingsHairline()
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return line
    }
}

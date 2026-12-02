import AppKit
import ChirpCore

public struct VoiceProfilesState: Equatable, Sendable {
    public var localServer = true
    public var supported = false
    public var enabled = false
    public var busy = false
    public var error: String?
    public var profiles: [SavedVoice] = []
    public init() {}
}

public enum VoiceProfilesText {
    public static let toggle = "Remember voices of people I name"
    public static func explainer(local: Bool) -> String {
        "Chirp recognises these people in new notes on all your devices. Saved voices stay on \(MacServerCopy.place(local: local)), never uploaded. Each Chirp server has its own library."
    }
    public static let empty = "Name a speaker in a note and Chirp will recognise them next time."
    public static func unsupported(local: Bool) -> String { MacServerCopy.update(local: local, to: "save voices") }
    public static let forgetAll = "Forget All Voices…"
    public static func turnOffTitle(_ n: Int) -> String { "Also forget \(n) saved \(n == 1 ? "voice" : "voices")?" }
    public static func turnOffDetail(local: Bool) -> String {
        "Kept voices stay on \(MacServerCopy.place(local: local)), unused, until you turn this on again or forget them."
    }
    public static func forgetTitle(_ p: SavedVoice) -> String { "Forget \(p.name)?" }
    public static let forgetAllTitle = "Forget all voices?"
    public static func forgetDetail(_ name: String?, local: Bool) -> String {
        "Removes \(name.map { $0 + "’s voice" } ?? "all saved voices") from \(MacServerCopy.place(local: local)) for every device. Names in existing notes stay. This can’t be undone."
    }
    public static func detail(_ p: SavedVoice, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: .current, timeZone: timeZone)
        let dates = "Saved \(p.created.formatted(style))" + (p.updated > p.created ? " · updated \(p.updated.formatted(style))" : "")
        return dates + " · \(Int(p.seconds.rounded())) s" + (p.compatible ? "" : " · name them again to keep")
    }
}

/// The server library's own screen. Callbacks keep destructive confirmations in the window controller.
@MainActor
public final class VoiceProfilesView: NSStackView {
    public let toggle = SettingsToggle.make(VoiceProfilesText.toggle)
    public var onToggle: ((Bool) -> Void)?
    public var onRename: ((SavedVoice) -> Void)?
    public var onForget: ((SavedVoice) -> Void)?
    public var onForgetAll: (() -> Void)?
    public var onRefresh: (() -> Void)?
    public var onResize: (() -> Void)?
    private let list = NSStackView()
    private let status = SettingsForm.help("")
    private let explanation = SettingsForm.help("")
    private let title = NSTextField(labelWithString: "Saved voices")
    private var widthConstraint: NSLayoutConstraint!
    private var contentWidth = SettingsForm.controlWidth
    private let forgetAll = ChirpButton.settings(VoiceProfilesText.forgetAll, kind: .danger)
    public private(set) var shown: [SavedVoice] = []
    /// The settings detail page draws its own title. The standalone sheet keeps this one.
    public var showsTitle: Bool {
        get { !title.isHidden }
        set { title.isHidden = !newValue }
    }

    /// Fills the Settings detail column. The sheet keeps the narrower control width.
    public func fitSettingsPage() {
        contentWidth = SettingsLayout.pageWidth
        widthConstraint.constant = contentWidth
    }

    public init() {
        super.init(frame: .zero)
        widthConstraint = widthAnchor.constraint(equalToConstant: SettingsForm.controlWidth)
        widthConstraint.isActive = true
        orientation = .vertical; alignment = .leading; spacing = 12
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        toggle.target = self; toggle.action = #selector(toggled)
        forgetAll.bezelStyle = .rounded; forgetAll.controlSize = .small
        forgetAll.target = self; forgetAll.action = #selector(forgetAllPressed)
        let refresh = ChirpButton.settings("Refresh")
        refresh.target = self; refresh.action = #selector(refreshed)
        refresh.bezelStyle = .rounded; refresh.controlSize = .small
        let actions = NSStackView(views: [refresh, forgetAll])
        list.orientation = .vertical; list.alignment = .leading; list.spacing = SettingsLayout.isPond ? 0 : 14
        if SettingsLayout.isPond, let toggle = toggle as? SettingsSwitch {
            // The switch row in its own card, the explanation as its caption.
            let label = NSTextField(labelWithString: toggle.title)
            label.font = MenuStyle.font
            label.textColor = SettingsLayout.label
            label.setAccessibilityElement(false)
            let row = NSStackView(views: [label, NSView(), toggle])
            row.orientation = .horizontal; row.alignment = .centerY
            let card = SettingsListCard(rows: [row])
            for view in [title, card, explanation, status, list, actions] { addArrangedSubview(view) }
            card.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
            setCustomSpacing(8, after: card)
        } else {
            for view in [title, toggle, explanation, status, list, actions] { addArrangedSubview(view) }
        }
        list.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        apply(VoiceProfilesState())
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    public func apply(_ state: VoiceProfilesState, locale: Locale = .current, timeZone: TimeZone = .current) {
        explanation.stringValue = VoiceProfilesText.explainer(local: state.localServer)
        toggle.state = state.enabled ? .on : .off
        toggle.isEnabled = state.supported && !state.busy
        status.stringValue = !state.supported ? VoiceProfilesText.unsupported(local: state.localServer) : state.error ?? (state.busy ? "Updating saved voices…" : "")
        status.isHidden = status.stringValue.isEmpty
        status.textColor = state.error == nil ? SettingsLayout.secondary : ChirpColor.status(.warning)
        let changed = shown != state.profiles
        shown = state.profiles
        for view in list.arrangedSubviews { list.removeArrangedSubview(view); view.removeFromSuperview() }
        if state.profiles.isEmpty, state.supported { list.addArrangedSubview(SettingsForm.help(VoiceProfilesText.empty)) }
        var cardRows: [NSView] = []
        for profile in state.profiles {
            let name = NSTextField(labelWithString: profile.name)
            name.font = MenuStyle.semiboldFont
            let detail = NSTextField(wrappingLabelWithString: VoiceProfilesText.detail(profile, locale: locale, timeZone: timeZone))
            detail.font = MenuStyle.secondaryFont
            detail.preferredMaxLayoutWidth = contentWidth - 48
            detail.maximumNumberOfLines = 2
            detail.textColor = profile.compatible ? SettingsLayout.secondary : ChirpColor.status(.warning)
            let text = NSStackView(views: [name, detail])
            text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let menu = ProfileMenu(rename: { [weak self] in self?.onRename?(profile) }, forget: { [weak self] in self?.onForget?(profile) })
            menu.isEnabled = !state.busy
            menu.setAccessibilityLabel("Manage \(profile.name)'s saved voice")
            let row = NSStackView(views: [text, menu])
            row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 12
            if SettingsLayout.isPond {
                // A hairline row in the card: the card's padding comes off the text column.
                cardRows.append(row)
                let inset = 2 * SettingsLayout.cardInset
                detail.preferredMaxLayoutWidth = contentWidth - 48 - inset
                NSLayoutConstraint.activate([
                    menu.widthAnchor.constraint(equalToConstant: 32),
                    text.widthAnchor.constraint(equalToConstant: contentWidth - 44 - inset),
                    detail.widthAnchor.constraint(equalTo: text.widthAnchor)
                ])
                continue
            }
            list.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                menu.widthAnchor.constraint(equalToConstant: 32),
                text.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -44),
                detail.widthAnchor.constraint(equalTo: text.widthAnchor)
            ])
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        if !cardRows.isEmpty {
            let card = SettingsListCard(rows: cardRows)
            list.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        forgetAll.isHidden = state.profiles.isEmpty
        forgetAll.isEnabled = state.supported && !state.busy
        if changed { onResize?() }
    }
    @objc private func toggled() { onToggle?(toggle.state == .on) }
    @objc private func forgetAllPressed() { onForgetAll?() }
    @objc private func refreshed() { onRefresh?() }
}

@MainActor
private final class ProfileMenu: NSButton {
    let rename: () -> Void
    let forget: () -> Void
    init(rename: @escaping () -> Void, forget: @escaping () -> Void) {
        self.rename = rename; self.forget = forget
        super.init(frame: .zero)
        title = "⋯"; bezelStyle = .rounded; controlSize = .small
        target = self; action = #selector(pressed)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func pressed() {
        let menu = NSMenu()
        let rename = menu.addItem(withTitle: "Rename…", action: #selector(renamed), keyEquivalent: "")
        rename.target = self
        let forget = menu.addItem(withTitle: "Forget…", action: #selector(forgotten), keyEquivalent: "")
        forget.target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
    }
    @objc private func renamed() { rename() }
    @objc private func forgotten() { forget() }
}

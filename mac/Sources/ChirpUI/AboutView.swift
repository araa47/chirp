import AppKit

/// What the About window says about the build, from the bundle's Info.plist (nil keys mean a bare `swift run`).
public struct AboutInfo: Equatable, Sendable {
    public var version: String?
    public var build: String?

    public init(version: String? = nil, build: String? = nil) {
        self.version = version
        self.build = build
    }

    public init(infoDictionary: [String: Any]?) {
        self.init(version: infoDictionary?["CFBundleShortVersionString"] as? String,
                  build: infoDictionary?["CFBundleVersion"] as? String)
    }

    /// "Version 0.1.0 (1)", "Version 0.1.0" when the build adds nothing, "Development build" outside the app bundle.
    public var line: String {
        guard let version, !version.isEmpty else { return "Development build" }
        guard let build, !build.isEmpty, build != version else { return "Version \(version)" }
        return "Version \(version) (\(build))"
    }
}

/// Settings › About: the app icon, the name, the version and one line on what Chirp does.
@MainActor
public final class AboutView: NSView {
    static let width: CGFloat = 320

    /// "Third-Party Notices…" (the licences shipped in the app bundle).
    private var onNotices: (() -> Void)?
    /// "Check for Updates…" (the same window as the menu's row).
    private var onCheckUpdates: (() -> Void)?
    public let checkUpdates = ChirpButton.settings("Check for Updates…")

    public init(icon: NSImage?, info: AboutInfo, onNotices: (() -> Void)? = nil, onCheckUpdates: (() -> Void)? = nil) {
        self.onNotices = onNotices
        self.onCheckUpdates = onCheckUpdates
        super.init(frame: .zero)
        let iconView = NSImageView(image: icon ?? NSImage())
        iconView.imageScaling = .scaleProportionallyUpOrDown
        // The brand glyph arrives as a template image; the tint leaves plain images untouched.
        iconView.contentTintColor = .chirpKoi
        iconView.setAccessibilityLabel("Chirp")
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 96), iconView.heightAnchor.constraint(equalToConstant: 96),
        ])

        let name = NSTextField(labelWithString: "Chirp")
        name.font = .systemFont(ofSize: 22, weight: SettingsLayout.isPond ? .bold : .semibold)
        let version = NSTextField(labelWithString: info.line)
        version.font = MenuStyle.secondaryFont
        version.textColor = SettingsLayout.secondary
        version.setAccessibilityIdentifier("about-version")
        let blurb = NSTextField(wrappingLabelWithString: "Dictate into any app with a hotkey. Speech is recognised by your own chirp-server; audio goes nowhere else.")
        blurb.font = MenuStyle.secondaryFont
        blurb.textColor = SettingsLayout.secondary
        blurb.alignment = .center
        blurb.preferredMaxLayoutWidth = Self.width - 72
        let credits = NSTextField(wrappingLabelWithString: "Live Notes speaker labels run on this Mac with FluidAudio (Apache-2.0), NVIDIA Sortformer (CC-BY-4.0) and, for saved voices, pyannote WeSpeaker (CC-BY-4.0).")
        credits.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        credits.textColor = SettingsLayout.isPond ? SettingsLayout.secondary : .tertiaryLabelColor
        credits.alignment = .center
        credits.preferredMaxLayoutWidth = Self.width - 72

        // Pond: a small ghost pill (ink text); v2 keeps the inline bezel.
        let notices: NSButton = SettingsLayout.isPond
            ? ChirpButton(title: "Third-Party Notices…", kind: .ghost, target: self, action: #selector(openNotices))
            : NSButton(title: "Third-Party Notices…", target: self, action: #selector(openNotices))
        notices.bezelStyle = .inline
        notices.controlSize = .small
        notices.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        notices.isHidden = onNotices == nil

        checkUpdates.bezelStyle = .rounded
        checkUpdates.controlSize = .small
        checkUpdates.target = self
        checkUpdates.action = #selector(openCheckUpdates)
        checkUpdates.setAccessibilityIdentifier("about-check-for-updates")
        checkUpdates.isHidden = onCheckUpdates == nil

        let stack = NSStackView(views: [iconView, name, version, checkUpdates, blurb, credits, notices])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.setCustomSpacing(10, after: iconView)
        stack.setCustomSpacing(10, after: version)
        stack.setCustomSpacing(14, after: checkUpdates)
        stack.setCustomSpacing(10, after: blurb)
        stack.setCustomSpacing(8, after: credits)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 26),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func openNotices() { onNotices?() }
    @objc private func openCheckUpdates() { onCheckUpdates?() }
}

import AppKit
import ChirpCore

/// The Check for Updates window: where Chirp stands against GitHub, where the server stands against Chirp, and the
/// buttons that apply (View on GitHub, Retry or Check Again, and the server's Update Server / Restart).
@MainActor
public final class UpdateCheckView: NSView {
    public static let width: CGFloat = 460

    public let gitHub = NSButton(title: UpdateReport.gitHubButtonTitle, target: nil, action: nil)
    /// "Retry" after a failed check, "Check Again" otherwise.
    public let again = NSButton(title: UpdateReport.checkAgainButtonTitle, target: nil, action: nil)
    public let serverFix = NSButton(title: ServerFix.update.buttonTitle, target: nil, action: nil)

    private let appIcon = NSImageView()
    private let appHeadline = NSTextField(wrappingLabelWithString: "")
    private let appDetails = NSTextField(wrappingLabelWithString: "")
    private let appSpinner = NSProgressIndicator()
    private let serverIcon = NSImageView()
    private let serverHeadline = NSTextField(wrappingLabelWithString: "")
    private let serverDetails = NSTextField(wrappingLabelWithString: "")

    public init() {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: "Check for Updates")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let privacy = Self.secondary(Self.privacyNote)
        privacy.textColor = .tertiaryLabelColor

        for button in [gitHub, again, serverFix] { button.bezelStyle = .rounded }
        serverFix.controlSize = .small
        gitHub.setAccessibilityIdentifier("update-view-on-github")
        again.setAccessibilityIdentifier("update-check-again")
        serverFix.setAccessibilityIdentifier("update-server-fix")
        appSpinner.style = .spinning; appSpinner.controlSize = .small; appSpinner.isIndeterminate = true
        appSpinner.isDisplayedWhenStopped = false
        appHeadline.setAccessibilityIdentifier("update-app-headline")
        serverHeadline.setAccessibilityIdentifier("update-server-headline")

        let appRow = Self.row(icon: appIcon, spinner: appSpinner, headline: appHeadline)
        let serverRow = Self.row(icon: serverIcon, spinner: nil, headline: serverHeadline)
        for text in [appDetails, serverDetails] { text.font = MenuStyle.secondaryFont; text.textColor = .secondaryLabelColor }

        let buttons = NSStackView(views: [gitHub, NSView(), again])
        buttons.orientation = .horizontal
        buttons.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 0, right: 0)
        let serverFixRow = NSStackView(views: [serverFix])
        serverFixRow.orientation = .horizontal
        serverFixRow.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)

        let stack = NSStackView(views: [title, Self.section("Chirp"), appRow, appDetails, Self.section("Server"), serverRow, serverDetails,
                                        serverFixRow, buttons, privacy])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(14, after: title)
        stack.setCustomSpacing(18, after: appDetails)
        stack.setCustomSpacing(16, after: serverFixRow)
        stack.setCustomSpacing(12, after: buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let inner = Self.width - 56
        for view in [appRow, appDetails, serverRow, serverDetails, buttons, privacy] as [NSView] {
            view.widthAnchor.constraint(equalToConstant: inner).isActive = true
        }
        for text in [appHeadline, appDetails, serverHeadline, serverDetails, privacy] { text.preferredMaxLayoutWidth = inner - (text === privacy || text === appDetails || text === serverDetails ? 0 : 20) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 22),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// Shown under the buttons and in the docs: what a check sends.
    public static let privacyNote = "Checking sends one request to GitHub, only when you ask, with no account, token or identifier. Nothing is downloaded or installed."

    /// The window's height for the current content.
    public var fittingHeight: CGFloat { layoutSubtreeIfNeeded(); return fittingSize.height }

    public func apply(_ report: UpdateReport) {
        let app = report.app
        appSpinner.isHidden = app.tone != .working
        if app.tone == .working { appSpinner.startAnimation(nil) } else { appSpinner.stopAnimation(nil) }
        appIcon.isHidden = app.tone == .working
        Self.set(appIcon, tone: app.tone)
        appHeadline.stringValue = app.headline
        let lines = report.appDetails
        appDetails.stringValue = lines.joined(separator: "\n")
        appDetails.isHidden = lines.isEmpty

        Self.set(serverIcon, tone: report.server.tone)
        serverHeadline.stringValue = report.server.headline
        let progress = report.serverMessage
        serverDetails.stringValue = progress ?? ""
        serverDetails.isHidden = progress == nil
        if let fix = report.server.fix {
            serverFix.title = fix.buttonTitle
            serverFix.isHidden = false
            serverFix.isEnabled = !report.serverBusy
        } else {
            serverFix.isHidden = true
        }
        // The button's own row collapses when there is no button.
        serverFix.superview?.isHidden = serverFix.isHidden

        gitHub.title = UpdateReport.gitHubButtonTitle
        again.title = app.offersRetry ? UpdateReport.retryButtonTitle : UpdateReport.checkAgainButtonTitle
        again.isEnabled = app.tone != .working
    }

    // MARK: pieces

    private static func secondary(_ string: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: string)
        field.font = MenuStyle.secondaryFont
        field.textColor = .secondaryLabelColor
        return field
    }

    private static func section(_ name: String) -> NSTextField {
        let field = NSTextField(labelWithString: name.uppercased())
        field.font = .systemFont(ofSize: 10, weight: .semibold)
        field.textColor = .tertiaryLabelColor
        return field
    }

    private static func row(icon: NSImageView, spinner: NSProgressIndicator?, headline: NSTextField) -> NSStackView {
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        icon.setAccessibilityElement(false)
        headline.font = MenuStyle.font
        var views: [NSView] = [icon]
        if let spinner { views.append(spinner) }
        views.append(headline)
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 6
        return row
    }

    private static func set(_ icon: NSImageView, tone: AppUpdateState.Tone) {
        switch tone {
        case .ok: icon.image = MenuStyle.symbol("checkmark.circle.fill", tone: .ok)
        case .warning: icon.image = MenuStyle.symbol("exclamationmark.triangle.fill", tone: .warning)
        case .error: icon.image = MenuStyle.symbol("exclamationmark.triangle.fill", tone: .error)
        case .working: icon.image = nil
        }
    }
}

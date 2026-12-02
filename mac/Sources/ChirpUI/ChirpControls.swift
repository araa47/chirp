import AppKit
import QuartzCore

/// An on/off control in a Settings row: an `NSSwitch` in Pond (the black-and-white design's switch row) and the
/// classic checkbox in v2. Both keep the same title, state, target/action and accessibility label, so callers set and
/// read them the same way.
@MainActor
public protocol SettingsToggleControl: NSControl {
    var state: NSControl.StateValue { get set }
    /// The row's label (the checkbox's own title in v2).
    var title: String { get set }
    var allowsMixedState: Bool { get set }
}

extension NSButton: SettingsToggleControl {}

/// The Pond switch: a small `NSSwitch` that carries its row's title, which the row shows as its label and which is the
/// switch's accessibility label. AppKit has no switch tint API, so "on" is the accent colour (ink, `#737371` in dark).
@MainActor
public final class SettingsSwitch: NSSwitch, SettingsToggleControl {
    public var title: String {
        didSet { setAccessibilityLabel(title) }
    }
    /// A switch is never mixed; this keeps `SettingsToggleControl`'s checkbox API.
    public var allowsMixedState: Bool {
        get { false }
        set {}
    }

    public init(title: String) {
        self.title = title
        super.init(frame: .zero)
        controlSize = .small
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }
}

public enum SettingsToggle {
    /// A Settings on/off control for the current design: a switch in Pond, a checkbox in v2.
    @MainActor
    public static func make(_ title: String) -> any SettingsToggleControl {
        ChirpDesign.current == .pond ? SettingsSwitch(title: title) : NSButton(checkboxWithTitle: title, target: nil, action: nil)
    }
}

/// The black-and-white design's pill button (recipe B4), drawn in its layer: `primary` (ink fill, on-tint text; one per
/// card or screen), `secondary` (ink wash, ink text), `danger` (ink wash, red text) and `ghost` (ink text only).
///
/// It is an `NSButton`, so target/action, key equivalents, accessibility and `performClick` work as before. It follows
/// `controlSize` (`.small` is the 28 pt pill, anything else 32 pt; `large` is 40 pt for onboarding and empty-state
/// calls to action) and ignores `bezelStyle`, so the existing `bezelStyle = .rounded` lines leave it alone. Pressing
/// springs it to 97%, or just dims it under Reduce Motion.
@MainActor
public class ChirpButton: NSButton {
    public enum Kind: Sendable { case primary, secondary, danger, ghost }

    public var kind: Kind { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }

    public init(title: String, kind: Kind = .secondary, target: AnyObject? = nil, action: Selector? = nil) {
        self.kind = kind
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        focusRingType = .exterior
        setButtonType(.momentaryPushIn)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// The pill's height for the control size.
    public var pillHeight: CGFloat {
        switch controlSize {
        case .small, .mini: 28
        case .large, .extraLarge: 40
        default: 32
        }
    }

    private var font12or13: NSFont {
        .systemFont(ofSize: controlSize == .small || controlSize == .mini ? 12 : 13, weight: .semibold)
    }

    override public var bezelStyle: NSButton.BezelStyle {
        get { .rounded }
        set {}
    }
    override public var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override public var controlSize: NSControl.ControlSize { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override public var isEnabled: Bool { didSet { needsDisplay = true } }

    private var horizontalPadding: CGFloat { controlSize == .small || controlSize == .mini ? 12 : 16 }

    override public var intrinsicContentSize: NSSize {
        // An icon-only pill is a circle.
        if title.isEmpty, image != nil { return NSSize(width: pillHeight, height: pillHeight) }
        let text = (title as NSString).size(withAttributes: [.font: font12or13])
        let imageWidth = image.map { $0.size.width + 6 } ?? 0
        return NSSize(width: ceil(text.width + imageWidth) + 2 * horizontalPadding, height: pillHeight)
    }

    override public var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override public var isFlipped: Bool { true }

    private func colors() -> (fill: NSColor, text: NSColor) {
        switch kind {
        case .primary: (ChirpColor.dynamic(.koi), ChirpColor.dynamic(.onKoi))
        case .secondary: (ChirpColor.translucent(.inkWash), ChirpColor.dynamic(.ink))
        case .danger: (ChirpColor.translucent(.inkWash), ChirpColor.dynamic(.record))
        case .ghost: (.clear, ChirpColor.dynamic(.ink))
        }
    }

    override public func draw(_ dirtyRect: NSRect) {
        let (fill, text) = colors()
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        let pill = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        fill.withAlphaComponent(fill.alphaComponent * alpha).setFill()
        pill.fill()
        if isHighlighted {
            (kind == .primary ? ChirpColor.dynamic(.onKoi) : ChirpColor.dynamic(.ink)).withAlphaComponent(0.1).setFill()
            pill.fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [.font: font12or13, .foregroundColor: text.withAlphaComponent(alpha)]
        let size = (title as NSString).size(withAttributes: attrs)
        var x = (bounds.width - size.width) / 2
        if let image {
            let side = min(image.size.height, bounds.height - 12)
            let width = image.size.width * side / max(image.size.height, 1)
            x = (bounds.width - size.width - width - 6) / 2
            if title.isEmpty { x = (bounds.width - width) / 2 }
            let tinted = image.copy() as! NSImage
            tinted.isTemplate = false
            tinted.lockFocus()
            text.withAlphaComponent(alpha).set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(x: x, y: (bounds.height - side) / 2, width: width, height: side),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += width + 6
        }
        (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }

    override public var focusRingMaskBounds: NSRect { bounds }
    override public func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }

    override public func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
        guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Scale about the centre: AppKit pins a layer-backed view's anchor at its origin.
        let scale: CGFloat = flag ? 0.97 : 1
        let spring = CASpringAnimation(keyPath: "transform")
        spring.damping = 18
        spring.stiffness = 300
        spring.mass = 1
        spring.duration = spring.settlingDuration
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CATransform3DMakeTranslation(center.x, center.y, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -center.x, -center.y, 0)
        spring.fromValue = layer.presentation()?.transform ?? layer.transform
        spring.toValue = t
        layer.transform = t
        layer.add(spring, forKey: "chirp.press")
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

public extension ChirpButton {
    /// A Settings button for the current design: the pill in Pond, the classic rounded push button in v2.
    @MainActor
    /// Pond rows take the small secondary pill (danger for destructive actions); v2 gets the plain push button it had,
    /// which the caller styles as before.
    static func settings(_ title: String, kind: Kind = .secondary) -> NSButton {
        guard ChirpDesign.current == .pond else { return NSButton(title: title, target: nil, action: nil) }
        let button = ChirpButton(title: title, kind: kind)
        button.controlSize = .small
        return button
    }
}

public extension NSControl {
    /// Whether a Settings toggle (switch or checkbox) sending an action is on.
    @MainActor var isToggleOn: Bool { (self as? any SettingsToggleControl)?.state == .on }
}

/// A pill that runs a closure (rows built on the fly: Revoke…, Activity…).
@MainActor
final class ClosurePill: ChirpButton {
    private let handler: () -> Void

    init(title: String, kind: Kind, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, kind: kind)
        controlSize = .small
        target = self
        action = #selector(pressed)
    }

    @objc private func pressed() { handler() }
}

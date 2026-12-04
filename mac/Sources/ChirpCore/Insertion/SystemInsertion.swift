#if os(macOS)
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The real implementations behind `InsertionEnvironment`.
@MainActor
public enum SystemInsertion {
    public static func environment() -> InsertionEnvironment {
        InsertionEnvironment(
            secureInputEnabled: { IsSecureEventInputEnabled() },
            axTrusted: { AXIsProcessTrusted() },
            frontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            frontmostUsesWebEngine: { NSWorkspace.shared.frontmostApplication.map(usesWebEngine) ?? false },
            axInsert: { await axInsert($0) },
            axReplace: { await axReplace(range: $0, expected: $1, replacement: $2) },
            postPaste: { postCommandKey(CGKeyCode(kVK_ANSI_V)) },
            focusedFieldState: { focusedFieldState() }
        )
    }

    /// Captured before dictation changes focus, also used for the final check before posting Return.
    public static func autoEnterTarget(for app: NSRunningApplication?) -> AutoEnterTarget? {
        guard let app, !app.isTerminated else { return nil }
        return AutoEnterTarget(processID: app.processIdentifier, bundleID: app.bundleIdentifier)
    }

    /// Auto-Return stays in the running app that was focused when dictation began.
    public static func autoEnterEnvironment() -> AutoEnterEnvironment {
        AutoEnterEnvironment(secureInputEnabled: { IsSecureEventInputEnabled() },
                             frontmostTarget: { autoEnterTarget(for: NSWorkspace.shared.frontmostApplication) },
                             postReturn: { postKey(CGKeyCode(kVK_Return), to: $0) })
    }

    // MARK: AX

    fileprivate static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success ? ref : nil
    }

    fileprivate static func range(_ element: AXUIElement) -> CFRange? {
        guard let v = copy(element, "AXSelectedTextRange"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? r : nil
    }

    /// How long one AX call on the focused element may take before it gives up. A busy app (one still digesting a long
    /// paste, a full-screen game, a hung window) would otherwise hold Chirp's main thread for the system's default of
    /// about 6 s per call, freezing the HUD and the hotkeys right after a long dictation.
    static let elementTimeout: Float = 0.25

    fileprivate static func focusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard let focused = copy(system, "AXFocusedUIElement"), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, elementTimeout)
        return element
    }

    /// What an AX write is checked against: the character count and the selection, cheap whatever the field holds, and
    /// the whole value only when the app reports no count. nil when nothing can be read.
    struct Readback: Equatable {
        var count: Int?
        var location: Int?
        var length: Int?
        var value: String?
        var isEmpty: Bool { count == nil && location == nil && value == nil }
    }

    fileprivate static func readback(_ element: AXUIElement) -> Readback? {
        let count = copy(element, "AXNumberOfCharacters") as? Int
        let r = range(element)
        let value = count == nil ? copy(element, "AXValue") as? String : nil
        let read = Readback(count: count, location: r?.location, length: r?.length, value: value)
        return read.isEmpty ? nil : read
    }

    /// The app is built on Chromium or Electron (it ships one of their frameworks). Their web fields can take an AX write
    /// late or not at all, as Chrome and Slack do, so they paste first like the apps `InsertionPolicy` names.
    static func usesWebEngine(_ app: NSRunningApplication) -> Bool {
        guard let path = app.bundleURL?.path else { return false }
        if let known = webEngineCache[path] { return known }
        let frameworks = (try? FileManager.default.contentsOfDirectory(atPath: path + "/Contents/Frameworks")) ?? []
        let found = frameworks.contains { name in
            name == "Electron Framework.framework" || name == "Chromium Embedded Framework.framework"
                || (name.hasSuffix(" Framework.framework") && ["Chrome", "Chromium", "Edge", "Brave", "Vivaldi", "Opera"].contains { name.contains($0) })
        }
        webEngineCache[path] = found
        return found
    }

    private static var webEngineCache: [String: Bool] = [:]

    /// Secure input is on, or the focused field is a password field: history never keeps what goes there.
    public static func focusedFieldIsSecure() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard AXIsProcessTrusted(), let element = focusedElement() else { return false }
        let role = copy(element, "AXRole") as? String, subrole = copy(element, "AXSubrole") as? String
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// A cheap fingerprint of the focused field for checking a paste (its length and selection, else its text): nil
    /// without Accessibility, for a secure field, or when the app does not expose the field (Chromium and Electron web
    /// fields usually don't). A hung app costs at most 0.25 s per read.
    static func focusedFieldState() -> String? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), let element = focusedElement() else { return nil }
        let role = copy(element, "AXRole") as? String, subrole = copy(element, "AXSubrole") as? String
        guard role != "AXSecureTextField", subrole != "AXSecureTextField" else { return nil }
        if let count = copy(element, "AXNumberOfCharacters") as? Int {
            let r = range(element)
            return "\(count):\(r?.location ?? -1):\(r?.length ?? -1)"
        }
        return copy(element, "AXValue") as? String
    }

    private static func selectedTextSettable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, "AXSelectedText" as CFString, &settable) == .success && settable.boolValue
    }

    /// Sets `AXSelectedText` on the focused element and checks that the count, caret or value actually moved.
    /// Some apps apply the write late, the more so the longer the text, so the readback is polled for
    /// `TextInserter.axVerifyWindow(length:)` (150 ms for a word, up to 1 s for a long dictation) before reporting
    /// `.unverified`. The poll is bounded by the clock, not a count, so a slow app's reads cannot stretch it.
    static func axInsert(_ text: String) async -> AXInsertAttempt {
        guard let element = focusedElement() else { return .notAttempted }
        if let role = copy(element, "AXRole") as? String, role == "AXSecureTextField" { return .notAttempted }
        guard selectedTextSettable(element) else { return .notAttempted }

        // If we can't read the field back we can't verify the write, so let paste handle it.
        guard let before = readback(element) else { return .notAttempted }

        guard AXUIElementSetAttributeValue(element, "AXSelectedText" as CFString, text as CFString) == .success else { return .notAttempted }
        let length = text.utf16.count
        let clock = ContinuousClock(), end = clock.now + TextInserter.axVerifyWindow(length: length)
        var interval = Duration.milliseconds(25)
        while clock.now < end {
            try? await Task.sleep(for: interval)
            interval = min(interval * 2, .milliseconds(50))
            // A read that timed out (nil) is no evidence either way.
            guard let after = readback(element) else { continue }
            let changed = (before.count != nil && after.count != nil && before.count != after.count)
                || (before.location != nil && after.location != nil && (before.location != after.location || before.length != after.length))
                || (before.value != nil && after.value != nil && before.value != after.value)
            guard changed else { continue }
            if let b = before.location { return .verified(NSRange(location: b, length: length)) }
            if let a = after.location, after.length == 0, a >= length { return .verified(NSRange(location: a - length, length: length)) }
            return .verified(nil)
        }
        // The set call succeeded but we never saw the change. The app may still apply it: `TextInserter` looks again
        // before it decides whether ⌘V is safe.
        return .unverified
    }

    /// Reselects `range` when it still holds exactly `expected`, then overwrites it with `replacement`.
    static func axReplace(range: NSRange, expected: String, replacement: String) async -> Bool {
        guard let element = focusedElement(), selectedTextSettable(element),
              let value = copy(element, "AXValue") as? String,
              let r = Range(range, in: value), value[r] == expected else { return false }
        var cf = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cf),
              AXUIElementSetAttributeValue(element, "AXSelectedTextRange" as CFString, axRange) == .success,
              AXUIElementSetAttributeValue(element, "AXSelectedText" as CFString, replacement as CFString) == .success else { return false }
        try? await Task.sleep(for: .milliseconds(60))
        return (copy(element, "AXValue") as? String).map { $0 != value } ?? false
    }

    // MARK: Keystroke

    /// Posts ⌘+key using a private event source so a still-held hotkey modifier (⌥) is not merged in.
    static func postCommandKey(_ key: CGKeyCode) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Posts to the original process so a focus change around delivery cannot put Return in a different app.
    /// A private source keeps a still-held hotkey modifier out of the key press.
    static func postKey(_ key: CGKeyCode, to target: AutoEnterTarget) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = []
        up.flags = []
        guard !IsSecureEventInputEnabled(), autoEnterTarget(for: NSWorkspace.shared.frontmostApplication) == target else { return false }
        down.postToPid(target.processID)
        up.postToPid(target.processID)
        return true
    }
}

/// The focused text field Chirp just inserted into, for Learn from my edits: read only while it stays focused, never
/// when it is a password field or secure input is on.
@MainActor
public final class AXWatchedField: WatchedField {
    private let element: AXUIElement

    private init(_ element: AXUIElement) { self.element = element }

    /// The focused element, when Accessibility is granted and it has a readable text value.
    public static func focused() -> AXWatchedField? {
        guard AXIsProcessTrusted(), let element = SystemInsertion.focusedElement(),
              SystemInsertion.copy(element, "AXValue") is String else { return nil }
        return AXWatchedField(element)
    }

    public func value() -> String? { SystemInsertion.copy(element, "AXValue") as? String }

    public func selection() -> NSRange? {
        SystemInsertion.range(element).map { NSRange(location: $0.location, length: $0.length) }
    }

    private static var requested: Set<pid_t> = []

    /// Chromium and Electron apps build their Accessibility tree only for assistive apps, so a field Chirp pasted into
    /// there cannot be read. Ask for it once per process with `AXManualAccessibility` (never `AXEnhancedUserInterface`,
    /// which upsets window managers); other apps ignore the attribute.
    public static func requestAccessibility(pid: pid_t) {
        guard AXIsProcessTrusted(), requested.insert(pid).inserted else { return }
        let app = AXUIElementCreateApplication(pid)
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        chirpLog.info("learn AXManualAccessibility result=\(result.rawValue, privacy: .public)")
    }

    public var isFocused: Bool {
        guard let now = SystemInsertion.focusedElement() else { return false }
        return CFEqual(now, element)
    }

    public var isSecure: Bool {
        if IsSecureEventInputEnabled() { return true }
        let role = SystemInsertion.copy(element, "AXRole") as? String, subrole = SystemInsertion.copy(element, "AXSubrole") as? String
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }
}

#endif

import Foundation

/// "Press Return after inserting" (Settings → Dictation). Off by default.
public enum AutoEnter: String, CaseIterable, Sendable {
    case off, always, chatApps

    public var title: String {
        switch self {
        case .off: "Off"
        case .always: "Always"
        case .chatApps: "In chat apps only"
        }
    }

    /// The style whose per-app rules mark an app as a chat app.
    public static let chatProfile = "chat"

    /// Whether a Return follows this insertion. Pure, so it is unit-tested. Only text that landed counts (an AX or paste
    /// insertion, or a paste the app read into a field Chirp cannot read back): never a clipboard copy, an unverified
    /// write, a paste nobody read or that left a readable field unchanged (the Return would send an empty message), or a
    /// refused secure field. `skipped` is the modifier held at stop. `bundleID` is the app that would receive the key.
    public func shouldSend(after outcome: InsertionOutcome, bundleID: String?, rules: [AppStyleRule], skipped: Bool) -> Bool {
        guard !skipped, outcome.probablyInserted else { return false }
        switch self {
        case .off: return false
        case .always: return true
        case .chatApps:
            guard let bundleID else { return false }
            return rules.first { $0.bundleID == bundleID }?.profile == Self.chatProfile
        }
    }
}

/// The running app that was focused when dictation began. The process distinguishes separate instances of one app.
public struct AutoEnterTarget: Equatable, Sendable {
    public let processID: Int32
    public let bundleID: String?

    public init(processID: Int32, bundleID: String?) {
        self.processID = processID
        self.bundleID = bundleID
    }
}

/// The system calls `AutoEnterSender` depends on, injectable so it runs in tests.
@MainActor
public struct AutoEnterEnvironment {
    public var secureInputEnabled: () -> Bool
    public var frontmostTarget: () -> AutoEnterTarget?
    /// Posts Return only to this process, after a final focus check. False if it could not be posted safely.
    public var postReturn: (AutoEnterTarget) -> Bool
    public var sleep: (Duration) async -> Void

    public init(secureInputEnabled: @escaping () -> Bool, frontmostTarget: @escaping () -> AutoEnterTarget?,
                postReturn: @escaping (AutoEnterTarget) -> Bool,
                sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.secureInputEnabled = secureInputEnabled
        self.frontmostTarget = frontmostTarget
        self.postReturn = postReturn
        self.sleep = sleep
    }
}

/// Posts the Return after a successful insertion.
@MainActor
public final class AutoEnterSender {
    /// A pasted insertion is still being read by the app when `insert` returns; the Return waits behind it.
    public static let settleDelay: Duration = .milliseconds(120)

    private let env: AutoEnterEnvironment

    public init(env: AutoEnterEnvironment) { self.env = env }

    /// The original app must still be focused before and after settling. Cancelled or superseded dictations never
    /// send a key, even when the injected wait returns normally after cancellation.
    public func send(after outcome: InsertionOutcome, to target: AutoEnterTarget?, mode: AutoEnter,
                     rules: [AppStyleRule], skipped: Bool, isCurrent: () -> Bool = { true }) async -> Bool {
        guard let target, target.processID > 0, !Task.isCancelled, isCurrent(), !env.secureInputEnabled(),
              env.frontmostTarget() == target,
              mode.shouldSend(after: outcome, bundleID: target.bundleID, rules: rules, skipped: skipped) else { return false }
        await env.sleep(Self.settleDelay)
        guard !Task.isCancelled, isCurrent(), !env.secureInputEnabled(), env.frontmostTarget() == target else { return false }
        return env.postReturn(target)
    }
}

import Foundation

/// Install Update: when Check for Updates offers it, what it says, and how to read what the helper reports. The work is
/// `mac/scripts/install-update.sh`, which the app carries as `Contents/Resources/install-update.sh` and starts detached:
/// it clones or fetches `main` into the app's own folder, builds it, waits for the app to quit, swaps
/// `~/Applications/Chirp.app`, relaunches it and updates Chirp's own server. It reports through a small JSON status file,
/// which this file decodes. The process work lives in the app (`AppInstaller`).
public enum AppInstall {
    public static let installButtonTitle = "Install Update"
    public static let reinstallButtonTitle = "Reinstall"
    public static let showLogButtonTitle = "Show Log"
    public static let signingIdentity = "Chirp Local Dev"

    /// Where everything lives. Nothing here is a checkout a person works in: `source` belongs to the app and is
    /// force-cleaned on every update.
    public struct Paths: Equatable, Sendable {
        public var home: String
        public init(home: String) { self.home = home }

        public var support: String { home + "/Library/Application Support/Chirp" }
        /// The app's own clone of the repository.
        public var source: String { support + "/source" }
        public var status: String { support + "/update-status.json" }
        public var log: String { home + "/Library/Logs/Chirp/update.log" }
        /// SwiftPM's build folder, outside ~/Documents (no privacy prompts) and kept between updates.
        public var scratch: String { home + "/Library/Caches/Chirp/mac-build" }
        public var app: String { home + "/Applications/Chirp.app" }
        public var executable: String { app + "/Contents/MacOS/ChirpMac" }

        /// `path` with the home folder written as `~`, for people.
        public func display(_ path: String) -> String {
            path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
    }

    // MARK: the request for main's tip

    /// The commit `main` points at, asked of GitHub without a token when Install Update is pressed, so the confirmation
    /// names exactly what will be built. The helper then installs that commit and refuses one that is not on `main`.
    public static func mainHeadURL(repository: String) -> URL? {
        guard AppBuild.isValid(repository: repository) else { return nil }
        return URL(string: "https://api.github.com/repos/\(repository)/commits/\(AppBuild.branch)")
    }

    public enum Target: Equatable, Sendable {
        case commit(String)
        case failed(String)
    }

    /// GitHub's answer to `mainHeadURL` with `Accept: application/vnd.github.sha`: the 40-character SHA as plain text.
    public static func target(statusCode: Int, rateLimitRemaining: Int?, data: Data) -> Target {
        switch statusCode {
        case 200:
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return AppBuild.isValid(commit: text) ? .commit(text) : .failed("GitHub’s answer was not a commit.")
        case 404: return .failed("GitHub has no \(AppBuild.branch) for this repository.")
        case 403, 429:
            return .failed(rateLimitRemaining == 0 || statusCode == 429
                           ? "GitHub’s limit for requests without a token is reached. Try again later."
                           : "GitHub refused the request (HTTP \(statusCode)).")
        default: return .failed("GitHub answered HTTP \(statusCode).")
        }
    }

    // MARK: stopping only the installed copy

    /// The processes whose executable is exactly `executable`, from `ps -axo pid=,comm=` (macOS prints the full path the
    /// process was started from). A debug build, a self-test or another checkout's ChirpMac has a different path and is
    /// never matched, which `pkill -x ChirpMac` could not tell apart. `install.sh` and `install-update.sh` match the same way.
    public static func pids(psOutput: String, executable: String, excluding: Int32? = nil) -> [Int32] {
        psOutput.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard let gap = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }),
                  let pid = Int32(trimmed[..<gap]) else { return nil }
            let command = trimmed[gap...].drop(while: { $0 == " " || $0 == "\t" })
            guard command == executable, pid != excluding else { return nil }
            return pid
        }
    }
}

extension AppUpdateChecker {
    /// The commit `main` points at now: one more unauthenticated GET, made when Install Update is pressed.
    public func mainHead(_ build: AppBuild) async -> AppInstall.Target {
        guard let url = AppInstall.mainHeadURL(repository: build.repository) else { return .failed("The repository name is not valid.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github.sha", forHTTPHeaderField: "Accept")
        request.setValue("Chirp", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await send(request)
            return AppInstall.target(statusCode: response.statusCode,
                                     rateLimitRemaining: response.value(forHTTPHeaderField: "x-ratelimit-remaining").flatMap(Int.init), data: data)
        } catch {
            return .failed(AppUpdateState.make(error: error).details.first ?? "Couldn’t reach GitHub.")
        }
    }
}

/// Which button Check for Updates offers, if any.
public enum InstallOffer: Equatable, Sendable {
    /// `main` has commits this build lacks.
    case install
    /// The build is not exactly a commit GitHub has (local changes, or a commit GitHub does not know), so installing `main`
    /// replaces it rather than moving it forward.
    case reinstall

    public var buttonTitle: String { self == .install ? AppInstall.installButtonTitle : AppInstall.reinstallButtonTitle }

    /// Never for a clean build that is current or ahead of `main` (a branch build: installing `main` would take its
    /// commits away), a build made outside git (it does not say which repository it came from), a failed check or one
    /// still running.
    public static func make(app: AppUpdateState, build: AppBuild) -> InstallOffer? {
        switch app {
        case .behind: return build.dirty ? .reinstall : .install
        case .unknownCommit: return .reinstall
        case .upToDate(_, let ahead): return build.dirty && ahead == 0 ? .reinstall : nil
        case .checking, .noCommit, .unreachable: return nil
        }
    }
}

/// What happens to the server after the app is replaced. Only Chirp's own install is updated: the `dev.chirp.server`
/// LaunchAgent running the Application Support venv, on this Mac. Anything else is left alone and the result says why.
public enum InstallServerPlan: Equatable, Sendable {
    case update(port: Int)
    case remote(host: String)
    /// No `dev.chirp.server` LaunchAgent on this Mac.
    case noAgent
    /// The agent runs some other program (a checkout, a Nix-managed copy).
    case otherProgram(String)

    public static func make(local: Bool, host: String, port: Int, agentProgram: String?, home: String) -> InstallServerPlan {
        guard local else { return .remote(host: host) }
        guard let agentProgram else { return .noAgent }
        guard agentProgram == ServerUpdate.installedPython(home: home) else { return .otherProgram(agentProgram) }
        return .update(port: port)
    }

    /// What the helper reports when it does not touch the server; nil when it updates it.
    public var leftAlone: String? {
        switch self {
        case .update: nil
        case .remote(let host): "The server at \(host) is remote, so it was left alone."
        case .noAgent: "This Mac has no Chirp-managed server (\(ServerProcess.managedLabel)), so no server was updated."
        case .otherProgram(let program): "This Mac’s server runs \(program), not Chirp’s own install, so it was left alone."
        }
    }

    /// The confirmation's sentence about the server.
    public var confirmation: String {
        switch self {
        case .update: "Then it updates this Mac’s Chirp server from the new app and restarts it, which pauses dictation for a few seconds."
        case .remote(let host): "The server at \(host) is remote, so it is left alone."
        case .noAgent: "This Mac has no Chirp-managed server (\(ServerProcess.managedLabel)), so no server is updated."
        case .otherProgram(let program): "This Mac’s server runs \(program), not Chirp’s own install, so it is left alone."
        }
    }
}

/// The confirmation sheet behind Install Update: nothing runs until it is accepted.
public struct InstallConfirmation: Equatable, Sendable {
    public var title: String
    public var text: String
    public var confirmButton: String
    public static let cancelButton = "Cancel"

    public static func make(offer: InstallOffer, repository: String, target: String, server: InstallServerPlan,
                            runningExecutable: String?, paths: AppInstall.Paths) -> InstallConfirmation {
        let short = String(target.prefix(7))
        let title = offer == .install ? "Install Chirp \(short) from \(AppBuild.branch)?" : "Reinstall Chirp from \(AppBuild.branch) (\(short))?"
        var lines = [
            "Chirp downloads \(repository) at \(short), the tip of \(AppBuild.branch) on GitHub, into \(paths.display(paths.source)) and builds it on this Mac (about 3 minutes). Then Chirp quits, \(paths.display(paths.app)) is replaced and Chirp opens again.",
            server.confirmation,
            "macOS may ask for your login password so the build can use the “\(AppInstall.signingIdentity)” signing identity.",
            "If anything fails, the current Chirp stays. Everything is logged to \(paths.display(paths.log)).",
        ]
        if let runningExecutable, runningExecutable != paths.executable {
            lines.append("This copy of Chirp runs from \(paths.display(runningExecutable)); the update goes to \(paths.display(paths.app)), which opens instead.")
        }
        return InstallConfirmation(title: title, text: lines.joined(separator: "\n\n"), confirmButton: offer.buttonTitle)
    }
}

/// The helper's status file (`update-status.json`), written atomically at every step. Unknown fields are ignored and
/// an unknown phase makes the whole file unreadable, so an older app never misreads a newer helper.
public struct InstallStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case starting, downloading, building
        /// The build is done and copied next to the app: the running app quits now.
        case ready
        case installing, server, done, failed

        public var isFinished: Bool { self == .done || self == .failed }
    }

    public var phase: Phase
    public var target: String?
    public var repository: String?
    /// For a failure: what went wrong and what to do.
    public var message: String?
    /// What happened to the server.
    public var server: String?
    public var log: String?
    /// The helper's process ID.
    public var helper: Int32?
    /// Seconds since 1970.
    public var updated: Double?
    /// The app showed the result once; it is not shown again.
    public var shown: Bool?

    public init(phase: Phase, target: String? = nil, repository: String? = nil, message: String? = nil, server: String? = nil,
                log: String? = nil, helper: Int32? = nil, updated: Double? = nil, shown: Bool? = nil) {
        self.phase = phase; self.target = target; self.repository = repository; self.message = message; self.server = server
        self.log = log; self.helper = helper; self.updated = updated; self.shown = shown
    }

    public static func decode(_ data: Data) -> InstallStatus? { try? JSONDecoder().decode(InstallStatus.self, from: data) }

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    public var shortTarget: String? { target.map { String($0.prefix(7)) } }
}

/// Where an update stands, for the window and the launch notice.
public enum InstallProgress: Equatable, Sendable {
    case idle
    /// Asking GitHub for main's tip before the confirmation.
    case resolving
    case starting
    case downloading
    case building
    /// The build is done; Chirp quits, is replaced and opens again.
    case restarting
    /// The new Chirp is open and the helper updates Chirp's own server.
    case updatingServer
    case failed(message: String, log: String?)
    case finished(commit: String, server: String?)

    public static let resolvingText = "Finding the newest commit on main…"
    public static let startingText = "Starting the update…"
    public static let downloadingText = "Downloading…"
    public static let buildingText = "Building… (about 3 minutes)"
    public static let restartingText = "Restarting Chirp…"
    public static let updatingServerText = "Updating the server…"
    public static let stoppedMessage = "The update stopped before it finished."

    public var isBusy: Bool {
        switch self {
        case .resolving, .starting, .downloading, .building, .restarting, .updatingServer: true
        case .idle, .failed, .finished: false
        }
    }

    public var text: String? {
        switch self {
        case .idle: nil
        case .resolving: Self.resolvingText
        case .starting: Self.startingText
        case .downloading: Self.downloadingText
        case .building: Self.buildingText
        case .restarting: Self.restartingText
        case .updatingServer: Self.updatingServerText
        case .failed(let message, _): message
        case .finished(let commit, _): "Chirp updated to \(commit)."
        }
    }

    /// The status file read back. A helper that is gone without a final phase failed (it was killed, or the Mac
    /// restarted), so its last step is not shown as still running.
    public static func make(status: InstallStatus, helperAlive: Bool) -> InstallProgress {
        switch status.phase {
        case .done: return .finished(commit: status.shortTarget ?? "the newest build", server: status.server)
        case .failed: return .failed(message: status.message ?? "The update failed.", log: status.log)
        default: guard helperAlive else { return .failed(message: stoppedMessage, log: status.log) }
        }
        switch status.phase {
        case .starting: return .starting
        case .downloading: return .downloading
        case .building: return .building
        case .server: return .updatingServer
        default: return .restarting
        }
    }
}

/// The one-time message after Chirp opens again (or after a failure it did not see): "Chirp updated to abc1234", or the
/// failure with Show Log.
public struct InstallNotice: Equatable, Sendable {
    public var title: String
    public var text: String
    public var showsLog: Bool

    public static let failedTitle = "Couldn’t update Chirp"

    /// Nil while the update still runs, once it was shown, and for no update at all.
    public static func make(status: InstallStatus?, helperAlive: Bool, paths: AppInstall.Paths) -> InstallNotice? {
        guard let status, status.shown != true else { return nil }
        switch InstallProgress.make(status: status, helperAlive: helperAlive) {
        case .finished(let commit, let server):
            return InstallNotice(title: "Chirp updated to \(commit)", text: server ?? "", showsLog: false)
        case .failed(let message, let log):
            return InstallNotice(title: failedTitle, text: message + " The log is \(paths.display(log ?? paths.log)).", showsLog: true)
        default: return nil
        }
    }
}

/// The Install Update row in the Check for Updates window: the button, whether it can be pressed, and the line beside it.
public struct InstallPresentation: Equatable, Sendable {
    public var buttonTitle: String
    public var isEnabled: Bool
    public var note: String?
    public var tone: AppUpdateState.Tone?
    public var showsLog: Bool

    public init(buttonTitle: String, isEnabled: Bool, note: String? = nil, tone: AppUpdateState.Tone? = nil, showsLog: Bool = false) {
        self.buttonTitle = buttonTitle; self.isEnabled = isEnabled; self.note = note; self.tone = tone; self.showsLog = showsLog
    }

    public static let dictatingReason = "Finish the dictation first: installing quits Chirp."
    public static let recordingReason = "Stop the Live Notes recording first: installing quits Chirp."
    public static let noHelperReason = "This copy of Chirp carries no installer. Build it with mac/scripts/bundle.sh, or rerun scripts/install-mac.sh."

    /// Why the button waits, if it does: a dictation or a Live Notes recording (also while paused) would end.
    public static func blockedReason(dictating: Bool, notesActive: Bool) -> String? {
        dictating ? dictatingReason : notesActive ? recordingReason : nil
    }

    /// `offer` from the check, `progress` from the installer, `blocked` from `blockedReason`, `unavailable` when the
    /// app has no helper. Nil when there is nothing to show.
    public static func make(offer: InstallOffer?, progress: InstallProgress, blocked: String?, unavailable: String?) -> InstallPresentation? {
        let title = offer?.buttonTitle ?? AppInstall.installButtonTitle
        if progress.isBusy { return InstallPresentation(buttonTitle: title, isEnabled: false, note: progress.text, tone: .working) }
        switch progress {
        case .failed(let message, let log):
            return InstallPresentation(buttonTitle: title, isEnabled: offer != nil && blocked == nil && unavailable == nil,
                                       note: blocked.map { message == $0 ? message : message + " " + $0 } ?? message, tone: .error,
                                       showsLog: log != nil)
        case .finished:
            return InstallPresentation(buttonTitle: title, isEnabled: false, note: progress.text, tone: .ok)
        default: break
        }
        guard let offer else { return nil }
        if let unavailable { return InstallPresentation(buttonTitle: offer.buttonTitle, isEnabled: false, note: unavailable, tone: .error) }
        if let blocked { return InstallPresentation(buttonTitle: offer.buttonTitle, isEnabled: false, note: blocked, tone: .warning) }
        return InstallPresentation(buttonTitle: offer.buttonTitle, isEnabled: true)
    }
}

import AppKit
import ChirpCore
import Darwin

/// Install Update: asks GitHub for main's tip, confirms in a sheet, then starts the bundled `install-update.sh` in its own
/// session so it outlives the app. While the app runs it follows the helper's status file ("Downloading…", "Building…",
/// "Restarting Chirp…") and quits when the build is ready; after the relaunch it shows the result once.
@MainActor
final class AppInstaller {
    private(set) var progress: InstallProgress = .idle
    var onChange: (() -> Void)?
    /// Why the button waits (a dictation or a Live Notes recording), read at every redraw and before starting.
    var blockedReason: () -> String? = { nil }
    /// What to do with the server after the swap; read when the confirmation opens.
    var serverPlan: () -> InstallServerPlan = { .noAgent }
    /// True while the Check for Updates window is open, which then shows a failure itself.
    var windowShowsProgress: () -> Bool = { false }

    private let paths = AppInstall.Paths(home: NSHomeDirectory())
    private let helper = Bundle.main.url(forResource: "install-update", withExtension: "sh")
    private let checker = AppUpdateChecker()
    private var timer: Timer?
    private var helperPID: pid_t?
    private var quitting = false

    /// Without the helper (a `swift run` build) the button says how to get one.
    var unavailableReason: String? { helper == nil ? InstallPresentation.noHelperReason : nil }

    /// Only the installed copy follows and reports updates, so a debug build or a self-test never takes the one-time notice.
    private var isInstalledCopy: Bool {
        Bundle.main.executableURL?.resolvingSymlinksInPath().path == URL(fileURLWithPath: paths.executable).resolvingSymlinksInPath().path
    }

    // MARK: launch

    /// At launch: show a finished or failed update once, or follow one that is still running (the server step runs after
    /// the relaunch).
    func launched() {
        guard isInstalledCopy, let status = readStatus() else { return }
        if !status.phase.isFinished, let pid = status.helper, Self.alive(pid) {
            helperPID = pid
            startPolling()
            return
        }
        presentNoticeIfNeeded(status)
    }

    // MARK: the button

    func install(build: AppBuild, offer: InstallOffer, window: NSWindow?) {
        guard !progress.isBusy, unavailableReason == nil else { return }
        if let reason = blockedReason() { return set(.failed(message: reason, log: nil)) }
        set(.resolving)
        Task {
            let target = await checker.mainHead(build)
            switch target {
            case .failed(let message):
                set(.failed(message: "Couldn’t find the newest commit on main: \(message)", log: nil))
            case .commit(let sha):
                set(.idle)
                confirm(build: build, offer: offer, target: sha, window: window)
            }
        }
    }

    func showLog() {
        let log = URL(fileURLWithPath: paths.log)
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.open(log)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([log.deletingLastPathComponent()])
        }
    }

    private func confirm(build: AppBuild, offer: InstallOffer, target: String, window: NSWindow?) {
        let plan = serverPlan()
        let text = InstallConfirmation.make(offer: offer, repository: build.repository, target: target, server: plan,
                                            runningExecutable: Bundle.main.executableURL?.path, paths: paths)
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.text
        alert.addButton(withTitle: text.confirmButton)
        alert.addButton(withTitle: InstallConfirmation.cancelButton)
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.start(repository: build.repository, target: target, plan: plan)
        }
        if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
    }

    private func start(repository: String, target: String, plan: InstallServerPlan) {
        guard let helper else { return }
        // A dictation or a recording may have started while the sheet was open.
        if let reason = blockedReason() { return set(.failed(message: reason, log: nil)) }
        let home = NSHomeDirectory()
        let uv = ServerUpdate.findUV(home: home)
        var arguments = ["/bin/bash", helper.path, "--repo", repository, "--target", target,
                         "--wait-pid", String(ProcessInfo.processInfo.processIdentifier)]
        if let uv { arguments += ["--uv", uv] }
        switch plan {
        case .update(let port): arguments += ["--server-port", String(port)]
        default: arguments += ["--server-note", plan.leftAlone ?? ""]
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ServerUpdate.toolPath(uv: uv, home: home, inheritedPath: environment["PATH"])
        // Install Update's own test hooks are never inherited from whoever launched Chirp.
        for key in environment.keys where key.hasPrefix("CHIRP_UPDATE_") { environment[key] = nil }
        try? FileManager.default.removeItem(atPath: paths.status)
        guard let pid = Self.spawnDetached(arguments, environment: environment) else {
            return set(.failed(message: "Couldn’t start the installer.", log: nil))
        }
        chirpLog.info("install update: started helper pid=\(pid, privacy: .public) target=\(target, privacy: .public)")
        helperPID = pid
        quitting = false
        set(.starting)
        startPolling()
    }

    // MARK: following the helper

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    private func poll() {
        let alive = helperPID.map(Self.alive) ?? false
        guard let status = readStatus() else {
            // Started but not written yet; a helper that is gone without a word failed.
            if !alive { stopPolling(); set(.failed(message: InstallProgress.stoppedMessage, log: paths.log)) }
            return
        }
        let next = InstallProgress.make(status: status, helperAlive: alive)
        if next != progress { set(next) }
        if status.phase == .ready, !quitting {
            // The build is next to the app: quit so the helper can swap it. Notes and the rest stop as at any quit.
            quitting = true
            chirpLog.info("install update: build ready, quitting for the swap")
            NSApp.terminate(nil)
        }
        if !next.isBusy {
            stopPolling()
            if case .failed = next, windowShowsProgress() {
                markShown(status)   // the window shows it, so the next launch does not repeat it
            } else {
                presentNoticeIfNeeded(status)
            }
        }
    }

    private func stopPolling() { timer?.invalidate(); timer = nil }

    private func set(_ next: InstallProgress) {
        progress = next
        onChange?()
    }

    // MARK: the status file

    private func readStatus() -> InstallStatus? {
        (try? Data(contentsOf: URL(fileURLWithPath: paths.status))).flatMap(InstallStatus.decode)
    }

    private func markShown(_ status: InstallStatus) {
        var shown = status
        shown.shown = true
        guard let data = shown.encoded() else { return }
        try? data.write(to: URL(fileURLWithPath: paths.status), options: .atomic)
    }

    private func presentNoticeIfNeeded(_ status: InstallStatus) {
        let alive = status.helper.map(Self.alive) ?? false
        guard let notice = InstallNotice.make(status: status, helperAlive: alive, paths: paths) else { return }
        markShown(status)
        // After launch finishes, so the alert does not hold up the rest of setup.
        DispatchQueue.main.async { [weak self] in
            let alert = NSAlert()
            alert.messageText = notice.title
            alert.informativeText = notice.text
            alert.alertStyle = notice.showsLog ? .warning : .informational
            if notice.showsLog { alert.addButton(withTitle: AppInstall.showLogButtonTitle) }
            alert.addButton(withTitle: "OK")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn, notice.showsLog { self?.showLog() }
        }
    }

    // MARK: processes

    private nonisolated static func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// `posix_spawn` with `POSIX_SPAWN_SETSID`: the helper gets its own session and process group, so quitting Chirp (and
    /// launchd cleaning up after it) does not take it along. Its output goes to its own log, stdin is /dev/null, no
    /// descriptor of Chirp's leaks into it, and a background thread reaps it if it ends while Chirp still runs.
    private nonisolated static func spawnDetached(_ arguments: [String], environment: [String: String]) -> pid_t? {
        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, arguments[0], &actions, &attributes, argv, envp) == 0 else { return nil }
        let child = pid
        Thread.detachNewThread { var status: Int32 = 0; waitpid(child, &status, 0) }
        return child
    }
}

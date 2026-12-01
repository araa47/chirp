import AppKit
import ChirpCore

/// Notices a Chirp server older than the app, and fixes it on request: one `ServerNotice` for the menu, Settings and
/// the Notes banner, and the one action behind their buttons. For Chirp's own LaunchAgent the fix is Update Server:
/// install the server this app carries, then restart the agent so it runs it.
@MainActor
final class ServerWatch {
    private(set) var notice: ServerNotice?
    /// What the last fix said, or "Restarting the server…" / "Updating server…" while it runs.
    private(set) var message: String?
    var busy: Bool { working }
    var onChange: (() -> Void)?
    /// Fires after a fix finished, so the app can re-check health at once.
    var onFixed: (() -> Void)?
    private var working = false
    /// The last Update Server failed, so the button says Retry until one succeeds or the server is current.
    private var updateFailed = false
    private var lastHealth: Health?
    private var lastProcess: ServerProcess?
    private var lastProgram: String?
    /// The server this app was built with; nil for a build outside an app bundle.
    private let bundle = BundledServer.locate(resources: Bundle.main.resourceURL)

    /// Called on every controller change, so it stays cheap unless something is worth showing: a server that is older than
    /// the app, or Chirp's own install running a different build from the one this app carries. Nothing is probed for a
    /// dev checkout or any other server unless it is out of date.
    func update(health: Health?) async {
        let config = settings.serverConfig()
        let old = (notice, message)
        let home = NSHomeDirectory()
        let outdated = ServerRequirement.current.isOutdated(health)
        let candidate = !outdated && config.isLoopback && ServerUpdate.commitDiffers(health: health, bundle: bundle)
        if outdated || candidate {
            let port = config.baseURL.port ?? 7821
            let source = health?.source
            let loopback = config.isLoopback
            let (process, program) = await Task.detached { () -> (ServerProcess?, String?) in
                let program = Self.agentProgram(home: home)
                // lsof, launchctl and ps only for a server that may be Chirp's own install.
                guard outdated || ServerUpdate.runsInstalledCopy(source: source, program: program, home: home) else { return (nil, program) }
                return (loopback ? Self.probe(port: port) : nil, program)
            }.value
            lastProcess = process
            lastProgram = program
        }
        lastHealth = health
        remakeNotice()
        if notice == nil {
            updateFailed = false
            if !working { message = nil }
        }
        if old.0 != notice || old.1 != message { onChange?() }
    }

    private func remakeNotice() {
        let config = settings.serverConfig()
        notice = ServerNotice.make(health: lastHealth, process: lastProcess, local: config.isLoopback, host: config.host,
                                   bundle: bundle, updateFailed: updateFailed, agentProgram: lastProgram)
    }

    /// Runs the fix behind the button: update the managed server from the app, restart it, or replace the other one
    /// after a confirmation.
    func fix() {
        guard !working, let fix = notice?.fix else { return }
        if fix.isUpdate { return updateServer() }
        if fix == .useManaged, !Self.confirmReplace() { return }
        let port = settings.serverConfig().baseURL.port ?? 7821
        guard let executable = Self.executable() else {
            message = "Install chirp-server (scripts/install-mac.sh), then restart the server."
            onChange?(); return
        }
        working = true
        message = ServerUpdate.restartingMessage
        onChange?()
        let action = fix == .restart ? "restart" : "replace"
        Task {
            let result = await Task.detached { Self.runSetup(executable, port: port, action: action) }.value
            working = false
            message = result.message
            onChange?()
            onFixed?()
        }
    }

    /// Update Server: the bundled installer against the bundled source, then `chirp-server setup restart` with the
    /// freshly installed copy; `onFixed` then re-checks health. Downloads Python packages through uv, never models.
    private func updateServer() {
        let home = NSHomeDirectory()
        let port = settings.serverConfig().baseURL.port ?? 7821
        guard let bundle else {
            return failUpdate("This copy of Chirp carries no server to install. Reinstall it with scripts/install-mac.sh.")
        }
        guard let uv = ServerUpdate.findUV(home: home) else { return failUpdate(ServerUpdate.uvMissingMessage) }
        let command = ServerUpdate.installCommand(bundle: bundle, uv: uv, home: home, inheritedPath: ProcessInfo.processInfo.environment["PATH"])
        working = true
        message = ServerUpdate.updatingMessage
        onChange?()
        Task {
            let install = await Task.detached { Self.runInstaller(command) }.value
            if let failure = install {
                working = false
                return failUpdate(failure)
            }
            let executable = URL(fileURLWithPath: ServerUpdate.installedExecutable(home: home))
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                working = false
                return failUpdate("The update finished but \(executable.path) is missing. Run scripts/install-mac.sh.")
            }
            message = ServerUpdate.restartingMessage
            onChange?()
            let program = Self.agentProgram(home: home)
            let restart = await Task.detached { Self.runSetup(executable, port: port, action: "restart") }.value
            working = false
            updateFailed = !restart.ok
            message = ServerUpdate.completionMessage(restart: restart.message, restarted: restart.ok, program: program, home: home)
            remakeNotice()
            onChange?()
            onFixed?()
        }
    }

    private func failUpdate(_ reason: String) {
        updateFailed = true
        message = reason
        remakeNotice()
        onChange?()
        onFixed?()
    }

    /// `ProgramArguments[0]` of the managed LaunchAgent's plist, when there is one.
    private nonisolated static func agentProgram(home: String) -> String? {
        let url = URL(fileURLWithPath: home + "/Library/LaunchAgents/\(ServerProcess.managedLabel).plist")
        return (try? Data(contentsOf: url)).flatMap(ServerUpdate.agentProgram(plist:))
    }

    /// Runs the installer; nil on success, else what to tell the user. Its output is kept: uv's reason is the last lines.
    private nonisolated static func runInstaller(_ command: ServerUpdate.Command) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = command.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return "Could not run the server installer: \(error.localizedDescription)" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        return ServerUpdate.failureMessage(output: String(decoding: data, as: UTF8.self), status: process.terminationStatus)
    }

    // MARK: processes

    private nonisolated static func probe(port: Int) -> ServerProcess? {
        guard let pid = output("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]).split(separator: "\n").first.flatMap({ Int($0) }) else { return nil }
        let label = ServerProcess.label(ofPID: pid, inLaunchctlList: output("/bin/launchctl", ["list"]))
        let fields = output("/bin/ps", ["-o", "etimes=,command=", "-p", String(pid)]).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 1).map(String.init)
        return ServerProcess(pid: pid, label: label, elapsed: fields.first.flatMap(ServerProcess.elapsed(fromEtimes:)),
                             command: fields.count > 1 ? fields[1] : nil)
    }

    private nonisolated static func output(_ path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// `chirp-server --port N setup restart|replace`: its JSON events end with `restarted` or an `error` and a message.
    private nonisolated static func runSetup(_ executable: URL, port: Int, action: String) -> (ok: Bool, message: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--port", String(port), "setup", action]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (false, "Could not run chirp-server. Reinstall it with scripts/install-mac.sh.") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let events = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { try? LocalSetupEvent.decode(Data($0.utf8)) }
        switch events.last {
        case let event? where event.event == "restarted": return (true, "Server restarted.")
        case let event? where event.event == "error": return (false, event.message ?? "Could not restart the server.")
        default: return (false, "This chirp-server cannot restart itself yet. Run scripts/install-mac.sh to update it.")
        }
    }

    private nonisolated static func executable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let environment = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let path = environment["CHIRP_SERVER_EXECUTABLE"], path.hasPrefix("/") { candidates.append(path) }
        candidates += [home.appendingPathComponent("Library/Application Support/Chirp/server/.venv/bin/chirp-server").path,
                       "/run/current-system/sw/bin/chirp-server", home.appendingPathComponent(".local/bin/chirp-server").path,
                       home.appendingPathComponent(".local/share/chirp/src/server/.venv/bin/chirp-server").path]
        candidates += (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/chirp-server" }
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return URL(fileURLWithPath: found)
    }

    private static func confirmReplace() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Stop the other Chirp server?"
        alert.informativeText = "Chirp will stop the server that is using this port and start its own managed server instead. Dictation pauses for a few seconds."
        alert.addButton(withTitle: "Use Chirp’s Server")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

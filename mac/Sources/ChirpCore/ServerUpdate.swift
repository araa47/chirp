import Foundation

/// The identity a server build reports as its `commit` (health) and BUILD_COMMIT file: the 12-character HEAD, or
/// `<sha>-dirty-<8 hex>` when `server/` had uncommitted edits (see `server/scripts/build-id.sh`). Two identities are the
/// same build only when the strings are equal, so a dirty build never matches its clean HEAD or another dirty build.
public enum BuildIdentity {
    private static let dirtyMarker = "-dirty-"

    /// The identity in `raw` (a BUILD_COMMIT file's text): a clean one cut to 12 characters, a dirty one kept whole.
    /// Nil when there is nothing in it.
    public static func normalize(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let range = text.range(of: dirtyMarker) {
            let sha = text[..<range.lowerBound], hash = text[range.upperBound...]
            if !sha.isEmpty, sha.allSatisfy(\.isHexDigit), hash.count == 8, hash.allSatisfy(\.isHexDigit) {
                return String(sha.prefix(12)) + dirtyMarker + hash
            }
        }
        return String(text.prefix(12))
    }

    public static func isDirty(_ id: String) -> Bool { id.contains(dirtyMarker) }

    /// "abc1234 (local changes)" for a dirty build, the identity itself for a clean one. `withHash` adds the change hash
    /// ("abc1234 (local changes 1f2e3d4c)") for when two dirty builds of one commit must be told apart.
    public static func display(_ id: String, withHash: Bool = false) -> String {
        guard let range = id.range(of: dirtyMarker) else { return id }
        let hash = id[range.upperBound...]
        return "\(id[..<range.lowerBound].prefix(7)) (local changes\(withHash ? " " + hash : ""))"
    }
}

/// The server this app was built with: `Chirp.app/Contents/Resources/server` (pyproject.toml, uv.lock and
/// src/chirp_server, with the build's commit in src/chirp_server/BUILD_COMMIT) and the installer next to it.
/// `mac/scripts/bundle.sh` puts both there; a build outside the app bundle has neither.
public struct BundledServer: Equatable, Sendable {
    public var directory: URL
    public var installer: URL
    /// The commit the app was built from; nil when it was built outside git.
    public var commit: String?

    public init(directory: URL, installer: URL, commit: String?) {
        self.directory = directory
        self.installer = installer
        self.commit = commit
    }

    /// The server in `resources` (the bundle's Resources folder), or nil when the build carries none.
    public static func locate(resources: URL?, fileManager: FileManager = .default) -> BundledServer? {
        guard let resources else { return nil }
        let directory = resources.appendingPathComponent("server", isDirectory: true)
        let installer = resources.appendingPathComponent("install-server.sh")
        let source = directory.appendingPathComponent("src/chirp_server", isDirectory: true)
        guard fileManager.fileExists(atPath: directory.appendingPathComponent("pyproject.toml").path),
              fileManager.fileExists(atPath: directory.appendingPathComponent("uv.lock").path),
              fileManager.fileExists(atPath: source.path),
              fileManager.isExecutableFile(atPath: installer.path) else { return nil }
        let written = (try? String(contentsOf: source.appendingPathComponent("BUILD_COMMIT"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return BundledServer(directory: directory, installer: installer, commit: written.flatMap(BuildIdentity.normalize))
    }
}

/// Updating the server on this Mac from the one inside the app: when to offer it, which `uv` to use, what to run and
/// what to say. The process work lives in `ServerWatch`.
public enum ServerUpdate {
    public static let uvInstallURL = "https://docs.astral.sh/uv/getting-started/installation/"
    public static let uvMissingMessage = "Install uv to update the server: \(uvInstallURL)"
    public static let updatingMessage = "Updating server…"
    public static let restartingMessage = "Restarting the server…"

    /// Where the installed server lives; the same folder `scripts/install-mac.sh` and the bundled installer fill.
    public static func installedDirectory(home: String) -> String { home + "/Library/Application Support/Chirp/server" }
    public static func installedExecutable(home: String) -> String { installedDirectory(home: home) + "/.venv/bin/chirp-server" }
    public static func installedPython(home: String) -> String { installedDirectory(home: home) + "/.venv/bin/python" }

    /// The running server is older than the app, the app carries a server, and it is not that very build. A running
    /// server that reports no commit (it is too old to) or a bundle built outside git (it has none) cannot be told
    /// apart, so the update is offered.
    public static func isOffered(health: Health?, bundle: BundledServer?) -> Bool {
        guard let bundle else { return false }
        guard let running = health?.commit, let bundled = bundle.commit else { return true }
        return running != bundled
    }

    // MARK: an update that is available, not required

    /// The app bundles a server with a known build and the running one is not that build (or reports none). Says nothing
    /// about who runs it; see `isUpdateAvailable`.
    public static func commitDiffers(health: Health?, bundle: BundledServer?) -> Bool {
        guard let health, health.ok, health.engine != nil, let bundled = bundle?.commit else { return false }
        return health.commit != bundled
    }

    /// True when the running server's code is the Application Support install: the agent's program is its venv python, or
    /// health says it runs from that folder (`source`, with the home folder as `~`).
    public static func runsInstalledCopy(source: String?, program: String?, home: String) -> Bool {
        if let program, program == installedPython(home: home) { return true }
        guard let source else { return false }
        return source == "~/Library/Application Support/Chirp/server" || source == installedDirectory(home: home)
    }

    /// An update to offer although the server meets the app's API and capabilities: a routine app update that kept both.
    /// Only for Chirp's own install, so a dev Mac running its checkout, another LaunchAgent, a hand-started process or a
    /// remote server stays quiet on a commit mismatch alone.
    public static func isUpdateAvailable(health: Health?, process: ServerProcess?, agentProgram: String?, bundle: BundledServer?, home: String) -> Bool {
        guard commitDiffers(health: health, bundle: bundle), process?.isManaged == true else { return false }
        return runsInstalledCopy(source: health?.source, program: agentProgram, home: home)
    }

    /// "Server update available: …", saying which builds are involved when the server reports its own. A build with
    /// local changes reads "abc1234 (local changes)", with the change hash added when both sides would read the same.
    public static func updateAvailableMessage(running: String?, bundled: String?) -> String {
        switch (running, bundled) {
        case let (running?, bundled?):
            let same = BuildIdentity.display(running) == BuildIdentity.display(bundled)
            return "Server update available: this Mac’s Chirp server runs build \(BuildIdentity.display(running, withHash: same)) and this app carries \(BuildIdentity.display(bundled, withHash: same))."
        case let (nil, bundled?): return "Server update available: this app carries a newer Chirp server (build \(BuildIdentity.display(bundled))) than the one running on this Mac."
        default: return "Server update available: this app carries a newer Chirp server than the one running on this Mac."
        }
    }

    // MARK: uv

    /// A GUI app inherits a minimal PATH, so `uv` is looked up where its installers put it.
    public static func uvDirectories(home: String) -> [String] {
        [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.cargo/bin"]
    }

    public static func findUV(home: String, isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        uvDirectories(home: home).map { $0 + "/uv" }.first(where: isExecutable)
    }

    // MARK: commands

    public struct Command: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        public var path: String
    }

    /// The bundled installer run against the bundled source. `PATH` starts with the folder `uv` was found in, then the
    /// other places tools are installed (cmake for an Intel build lives in Homebrew), then what the app inherited.
    public static func installCommand(bundle: BundledServer, uv: String, home: String, inheritedPath: String?) -> Command {
        Command(executable: "/bin/bash", arguments: [bundle.installer.path, bundle.directory.path],
                path: toolPath(uv: uv, home: home, inheritedPath: inheritedPath))
    }

    /// `PATH` for the installers: `uv`'s folder (when found), the other places tools are installed, then what the app
    /// inherited, each once. Install Update's helper gets the same.
    public static func toolPath(uv: String?, home: String, inheritedPath: String?) -> String {
        var directories = (uv.map { [($0 as NSString).deletingLastPathComponent] } ?? []) + uvDirectories(home: home)
        directories += (inheritedPath ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen = Set<String>()
        return directories.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }

    /// `chirp-server --port N setup restart`, the freshly installed one.
    public static func restartArguments(port: Int) -> [String] { ["--port", String(port), "setup", "restart"] }

    // MARK: what the LaunchAgent runs

    /// `ProgramArguments[0]` of the agent's plist.
    public static func agentProgram(plist: Data) -> String? {
        guard let object = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let arguments = object["ProgramArguments"] as? [String] else { return nil }
        return arguments.first
    }

    /// True when the agent runs the Application Support copy, so installing there changes what runs.
    public static func agentRunsInstalledCopy(program: String?, home: String) -> Bool {
        program == nil || program == installedPython(home: home)
    }

    /// For an agent that runs some other program (a Nix-managed checkout): the update went to Application Support only,
    /// and the plist is not rewritten here. `scripts/install-mac.sh` says the same.
    public static func otherProgramNote(program: String, home: String) -> String {
        let chirp = "'" + installedExecutable(home: home) + "'"
        return "The LaunchAgent runs \(program), not the updated copy in Application Support. To switch: \(chirp) service uninstall && \(chirp) service install"
    }

    // MARK: messages

    /// What to say when the installer exits non-zero: the last lines it printed, which hold uv's or the script's reason.
    public static func failureMessage(output: String, status: Int32) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let reason = lines.suffix(3).joined(separator: "\n")
        if reason.isEmpty { return "Could not update the server (the installer exited with status \(status))." }
        return "Could not update the server: " + String(reason.suffix(600))
    }

    /// The outcome after the install and the restart: the restart's own report, with the other-program note when it applies.
    public static func completionMessage(restart: String, restarted: Bool, program: String?, home: String) -> String {
        var parts = [restarted ? "Server updated and restarted." : "Server updated, but it did not restart: \(restart)"]
        if let program, !agentRunsInstalledCopy(program: program, home: home) {
            parts.append(otherProgramNote(program: program, home: home))
        }
        return parts.joined(separator: " ")
    }
}

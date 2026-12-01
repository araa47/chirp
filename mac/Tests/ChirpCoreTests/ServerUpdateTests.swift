import Foundation
import Testing
@testable import ChirpCore
@testable import ChirpUI

@Suite struct ServerUpdateTests {
    private let home = "/Users/test"
    private let bundle = BundledServer(directory: URL(fileURLWithPath: "/Apps/Chirp.app/Contents/Resources/server"),
                                       installer: URL(fileURLWithPath: "/Apps/Chirp.app/Contents/Resources/install-server.sh"),
                                       commit: "bbbbbbbbbbbb")
    private var old: Health { Health(engine: "parakeet", ready: true) }
    private let managed = ServerProcess(pid: 7, label: "dev.chirp.server")

    private func notice(_ health: Health?, process: ServerProcess? = nil, bundle: BundledServer?, failed: Bool = false, local: Bool = true,
                        program: String? = nil) -> ServerNotice? {
        ServerNotice.make(health: health, process: process, local: local, host: "mac.example", bundle: bundle, updateFailed: failed,
                          agentProgram: program, home: home, uid: 501)
    }

    /// A server that meets the app's API and capabilities, so only a different build can make it worth updating.
    private func current(commit: String? = "aaaaaaaaaaaa", source: String? = "~/Library/Application Support/Chirp/server") -> Health {
        Health(engine: "parakeet", ready: true, commit: commit, api: ServerRequirement.current.api,
               capabilities: ServerRequirement.current.capabilities, source: source)
    }
    private var installedPython: String { ServerUpdate.installedPython(home: home) }

    // MARK: when to offer it

    @Test func aManagedOutOfDateServerWithABundleOffersUpdateServerInsteadOfRestart() {
        #expect(notice(old, process: managed, bundle: bundle)?.fix == .update)
        #expect(notice(old, process: managed, bundle: nil)?.fix == .restart) // nothing to install: a restart is all there is
        #expect(ServerFix.update.buttonTitle == "Update Server")
    }

    @Test func aRunningBuildThatIsTheBundledOneGetsARestartNotAnUpdate() {
        var h = old; h.commit = "bbbbbbbbbbbb"
        #expect(notice(h, process: managed, bundle: bundle)?.fix == .restart)
        h.commit = "aaaaaaaaaaaa"
        #expect(notice(h, process: managed, bundle: bundle)?.fix == .update)
    }

    @Test func unknownBuildsOnEitherSideAreOffered() {
        #expect(ServerUpdate.isOffered(health: old, bundle: bundle)) // the server is too old to report a commit
        var h = old; h.commit = "aaaaaaaaaaaa"
        var unknown = bundle; unknown.commit = nil // the app was built outside git
        #expect(ServerUpdate.isOffered(health: h, bundle: unknown))
        #expect(!ServerUpdate.isOffered(health: h, bundle: nil))
    }

    @Test func aFailedUpdateIsOfferedAgainAsRetry() {
        #expect(notice(old, process: managed, bundle: bundle, failed: true)?.fix == .retryUpdate)
        #expect(ServerFix.retryUpdate.buttonTitle == "Retry Update")
        #expect(ServerFix.update.isUpdate && ServerFix.retryUpdate.isUpdate && !ServerFix.restart.isUpdate)
    }

    @Test func otherOwnersAreLeftAsTheyWere() {
        #expect(notice(old, process: ServerProcess(pid: 8, label: nil), bundle: bundle)?.fix == .useManaged)
        #expect(notice(old, process: ServerProcess(pid: 9, label: "org.example.chirp"), bundle: bundle)?.fix == nil)
        #expect(notice(old, bundle: bundle, local: false)?.fix == nil)
        #expect(notice(old, process: nil, bundle: bundle)?.fix == .restart) // the listener could not be identified
    }

    @Test func aCurrentServerHasNoNoticeEvenWithABundle() {
        let current = Health(engine: "parakeet", ready: true, commit: "aaaaaaaaaaaa", api: ServerRequirement.current.api,
                             capabilities: ServerRequirement.current.capabilities)
        #expect(notice(current, process: managed, bundle: bundle) == nil)
    }

    @Test func theMenuShowsTheUpdateAsARowThenItsProgressThenRetry() {
        var m = MenuInputs(); m.health = old
        m.serverNotice = notice(old, process: managed, bundle: bundle)
        #expect(MenuContent.entries(m).first { $0.action == .fixServer }?.title == "Update Server")
        m.serverFixMessage = ServerUpdate.updatingMessage
        let working = MenuContent.entries(m)
        #expect(working.contains { $0.title == "Updating server…" && !$0.isEnabled })
        #expect(working.contains { $0.action == .fixServer } == false)
        m.serverNotice = notice(old, process: managed, bundle: bundle, failed: true)
        m.serverFixMessage = "Could not update the server: error: lockfile out of date\nhint: run uv lock"
        let failed = MenuContent.entries(m)
        #expect(failed.contains { $0.title == "Could not update the server: error: lockfile out of date" && !$0.isEnabled })
        #expect(failed.first { $0.action == .fixServer }?.title == "Retry Update")
    }

    @MainActor @Test func theNotesBannerOffersTheUpdate() {
        let model = NotesModel()
        model.structuring = .off(.unsupported)
        model.serverNotice = notice(old, process: managed, bundle: bundle)
        #expect(model.serverFix == .update)
    }

    // MARK: the bundled server

    @Test func theBundledServerIsFoundOnlyWhenItIsComplete() throws {
        let fm = FileManager.default
        let resources = fm.temporaryDirectory.appendingPathComponent("chirp-bundle-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: resources) }
        #expect(BundledServer.locate(resources: nil) == nil)
        #expect(BundledServer.locate(resources: resources) == nil)
        let source = resources.appendingPathComponent("server/src/chirp_server")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try "[project]".write(to: resources.appendingPathComponent("server/pyproject.toml"), atomically: true, encoding: .utf8)
        try "".write(to: resources.appendingPathComponent("server/uv.lock"), atomically: true, encoding: .utf8)
        #expect(BundledServer.locate(resources: resources) == nil) // no installer yet
        let installer = resources.appendingPathComponent("install-server.sh")
        try "#!/bin/sh\n".write(to: installer, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installer.path)
        let found = BundledServer.locate(resources: resources)
        #expect(found?.commit == nil) // built outside git: no BUILD_COMMIT
        #expect(found?.directory.lastPathComponent == "server" && found?.installer.lastPathComponent == "install-server.sh")
        try "0123456789ab\n".write(to: source.appendingPathComponent("BUILD_COMMIT"), atomically: true, encoding: .utf8)
        #expect(BundledServer.locate(resources: resources)?.commit == "0123456789ab")
    }

    // MARK: uv

    @Test func uvIsLookedUpWhereItsInstallersPutIt() {
        #expect(ServerUpdate.uvDirectories(home: home) == ["/Users/test/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Users/test/.cargo/bin"])
        #expect(ServerUpdate.findUV(home: home, isExecutable: { $0 == "/opt/homebrew/bin/uv" }) == "/opt/homebrew/bin/uv")
        #expect(ServerUpdate.findUV(home: home, isExecutable: { _ in true }) == "/Users/test/.local/bin/uv") // the first one wins
        #expect(ServerUpdate.findUV(home: home, isExecutable: { $0 == "/Users/test/.cargo/bin/uv" }) == "/Users/test/.cargo/bin/uv")
        #expect(ServerUpdate.findUV(home: home, isExecutable: { _ in false }) == nil)
        #expect(ServerUpdate.uvMissingMessage == "Install uv to update the server: https://docs.astral.sh/uv/getting-started/installation/")
    }

    // MARK: commands

    @Test func theInstallerRunsAgainstTheBundledSourceWithUvOnPATH() {
        let command = ServerUpdate.installCommand(bundle: bundle, uv: "/opt/homebrew/bin/uv", home: home, inheritedPath: "/usr/bin:/bin:/usr/bin")
        #expect(command.executable == "/bin/bash")
        #expect(command.arguments == ["/Apps/Chirp.app/Contents/Resources/install-server.sh", "/Apps/Chirp.app/Contents/Resources/server"])
        #expect(command.path == "/opt/homebrew/bin:/Users/test/.local/bin:/usr/local/bin:/Users/test/.cargo/bin:/usr/bin:/bin")
        let bare = ServerUpdate.installCommand(bundle: bundle, uv: "/Users/test/.local/bin/uv", home: home, inheritedPath: nil)
        #expect(bare.path.hasPrefix("/Users/test/.local/bin:/opt/homebrew/bin:") && bare.path.hasSuffix(":/usr/bin:/bin:/usr/sbin:/sbin"))
    }

    @Test func theRestartUsesTheInstalledServerAndPort() {
        #expect(ServerUpdate.restartArguments(port: 7821) == ["--port", "7821", "setup", "restart"])
        #expect(ServerUpdate.installedExecutable(home: home) == "/Users/test/Library/Application Support/Chirp/server/.venv/bin/chirp-server")
        #expect(ServerUpdate.installedPython(home: home) == "/Users/test/Library/Application Support/Chirp/server/.venv/bin/python")
    }

    // MARK: what the LaunchAgent runs

    @Test func theAgentsProgramIsTheFirstProgramArgument() {
        let plist = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Label</key><string>dev.chirp.server</string>
        <key>ProgramArguments</key><array><string>/nix/store/x/bin/python</string><string>-m</string><string>chirp_server</string></array>
        </dict></plist>
        """.utf8)
        #expect(ServerUpdate.agentProgram(plist: plist) == "/nix/store/x/bin/python")
        #expect(ServerUpdate.agentProgram(plist: Data("not a plist".utf8)) == nil)
    }

    @Test func onlyTheApplicationSupportVenvIsTheInstalledCopy() {
        let ours = ServerUpdate.installedPython(home: home)
        #expect(ServerUpdate.agentRunsInstalledCopy(program: ours, home: home))
        #expect(ServerUpdate.agentRunsInstalledCopy(program: nil, home: home))
        #expect(!ServerUpdate.agentRunsInstalledCopy(program: "/Users/test/code/chirp/server/.venv/bin/python", home: home))
    }

    // MARK: what it says

    @Test func anAgentThatRunsAnotherProgramIsNamedWithTheCommandToSwitch() {
        let program = "/Users/test/code/chirp/server/.venv/bin/python"
        let text = ServerUpdate.completionMessage(restart: "Server restarted.", restarted: true, program: program, home: home)
        #expect(text.hasPrefix("Server updated and restarted. The LaunchAgent runs \(program), not the updated copy in Application Support."))
        let chirp = "'/Users/test/Library/Application Support/Chirp/server/.venv/bin/chirp-server'"
        #expect(text.hasSuffix("\(chirp) service uninstall && \(chirp) service install"))
        let ours = ServerUpdate.completionMessage(restart: "Server restarted.", restarted: true, program: ServerUpdate.installedPython(home: home), home: home)
        #expect(ours == "Server updated and restarted.")
        #expect(ServerUpdate.completionMessage(restart: "bootstrap failed", restarted: false, program: nil, home: home)
            == "Server updated, but it did not restart: bootstrap failed")
    }

    @Test func aFailedInstallSaysWhyInTheInstallersLastLines() {
        let output = "Resolved 90 packages\nDownloading mlx\n\nerror: Failed to download `mlx`\n  Caused by: connection reset\n"
        #expect(ServerUpdate.failureMessage(output: output, status: 2)
            == "Could not update the server: Downloading mlx\nerror: Failed to download `mlx`\nCaused by: connection reset")
        #expect(ServerUpdate.failureMessage(output: "\n", status: 64) == "Could not update the server (the installer exited with status 64).")
    }

    // MARK: an update that is available, not required

    @Test func chirpsOwnInstallOnADifferentBuildGetsAnUpdateAvailableNotice() {
        let n = notice(current(), process: managed, bundle: bundle, program: installedPython)
        #expect(n?.kind == .updateAvailable)
        #expect(n?.fix == .update)
        #expect(n?.statusText == "Update available")
        #expect(n?.message == "Server update available: this Mac’s Chirp server runs build aaaaaaaaaaaa and this app carries bbbbbbbbbbbb.")
    }

    @Test func theOwnerIsTheAgentsProgramOrTheFolderHealthSaysItRunsFrom() {
        // The plist says Application Support, health reports no source.
        #expect(notice(current(source: nil), process: managed, bundle: bundle, program: installedPython)?.kind == .updateAvailable)
        // Health says Application Support (home as ~ or absolute), the plist could not be read.
        #expect(notice(current(), process: managed, bundle: bundle)?.kind == .updateAvailable)
        let absolute = current(source: "/Users/test/Library/Application Support/Chirp/server")
        #expect(notice(absolute, process: managed, bundle: bundle)?.kind == .updateAvailable)
    }

    @Test func aServerThatReportsNoCommitIsOfferedTheUpdateButOnlyWhenTheBundleKnowsItsBuild() {
        let unknown = notice(current(commit: nil), process: managed, bundle: bundle, program: installedPython)
        #expect(unknown?.kind == .updateAvailable)
        #expect(unknown?.message.hasPrefix("Server update available: this app carries a newer Chirp server (build bbbbbbbbbbbb)") == true)
        var noCommit = bundle; noCommit.commit = nil // built outside git: nothing to compare, so never nag
        #expect(notice(current(), process: managed, bundle: noCommit, program: installedPython) == nil)
    }

    @Test func theSameBuildIsQuiet() {
        #expect(notice(current(commit: "bbbbbbbbbbbb"), process: managed, bundle: bundle, program: installedPython) == nil)
    }

    @Test func nothingElseIsNaggedOnACommitMismatchAlone() {
        let checkout = "/Users/test/code/chirp/server/.venv/bin/python"
        let dev = current(source: "~/code/chirp/server")
        // A dev checkout run by Chirp's own agent, or by a foreign one, or by hand, or remote, or with no bundle.
        #expect(notice(dev, process: managed, bundle: bundle, program: checkout) == nil)
        #expect(notice(dev, process: ServerProcess(pid: 9, label: "org.example.chirp"), bundle: bundle, program: checkout) == nil)
        #expect(notice(dev, process: ServerProcess(pid: 8, label: nil), bundle: bundle) == nil)
        #expect(notice(current(), process: ServerProcess(pid: 8, label: nil), bundle: bundle, program: installedPython) == nil) // by hand from the install
        #expect(notice(current(), process: nil, bundle: bundle, program: installedPython) == nil)
        #expect(notice(current(), process: managed, bundle: bundle, local: false, program: installedPython) == nil)
        #expect(notice(current(), process: managed, bundle: nil, program: installedPython) == nil)
        #expect(ServerUpdate.runsInstalledCopy(source: "~/code/chirp/server", program: checkout, home: home) == false)
        #expect(ServerUpdate.runsInstalledCopy(source: nil, program: nil, home: home) == false)
    }

    @Test func unauthenticatedHealthIsNeverUpdateAvailable() {
        #expect(notice(Health(ok: true), process: managed, bundle: bundle, program: installedPython) == nil)
        #expect(notice(nil, process: managed, bundle: bundle, program: installedPython) == nil)
    }

    @Test func theOutOfDatePathKeepsItsWordingAndPrecedence() {
        // Both apply: old API and a different build. The required fix wins and says "out of date".
        let n = notice(old, process: managed, bundle: bundle, program: installedPython)
        #expect(n?.kind == .outdated)
        #expect(n?.fix == .update)
        #expect(n?.statusText == "Out of date")
        #expect(n?.message.hasPrefix("This Mac’s Chirp server is out of date") == true)
        // A dev checkout that is out of date still says so, whoever runs it.
        #expect(notice(old, process: ServerProcess(pid: 8, label: nil), bundle: bundle)?.kind == .outdated)
    }

    @Test func aFailedAvailableUpdateIsOfferedAsRetry() {
        let n = notice(current(), process: managed, bundle: bundle, failed: true, program: installedPython)
        #expect(n?.kind == .updateAvailable && n?.fix == .retryUpdate)
    }

    @Test func updateAvailableShowsAsARowWithoutTheOutOfDateStatus() {
        let n = notice(current(), process: managed, bundle: bundle, program: installedPython)
        #expect(MenuContent.serverStatus(health: current(), healthError: nil, notice: n).text == "Update available")
        var m = MenuInputs(); m.health = current(); m.serverNotice = n
        #expect(MenuContent.statusLine(m).text != "Server out of date")
        let row = MenuContent.entries(m).first { $0.action == .fixServer }
        #expect(row?.title == "Update Server" && row?.value == "Update available")
        // An out-of-date server's row carries no value.
        m.serverNotice = notice(old, process: managed, bundle: bundle)
        #expect(MenuContent.entries(m).first { $0.action == .fixServer }?.value == nil)
        #expect(MenuContent.statusLine(m).text == "Server out of date")
    }

    @MainActor @Test func theNotesBannerStaysForRequiredUpdatesOnly() {
        let model = NotesModel()
        model.structuring = .off(.unsupported)
        model.serverNotice = notice(current(), process: managed, bundle: bundle, program: installedPython)
        #expect(model.serverFix == nil)
        #expect(model.explanation?.contains("newer Chirp server") == true) // the generic hint, not "out of date"
        model.serverNotice = notice(old, process: managed, bundle: bundle)
        #expect(model.serverFix == .update)
    }

    // MARK: builds with local changes

    @Test func aBuildIdentityKeepsADirtySuffixWholeAndCutsACleanOneToTwelve() {
        #expect(BuildIdentity.normalize("0123456789abcdef0123\n") == "0123456789ab")
        #expect(BuildIdentity.normalize("0123456789ab-dirty-1f2e3d4c\n") == "0123456789ab-dirty-1f2e3d4c")
        #expect(BuildIdentity.normalize("0123456789abcdef-dirty-1f2e3d4c") == "0123456789ab-dirty-1f2e3d4c")
        #expect(BuildIdentity.normalize("0123456789ab-dirty-xyz") == "0123456789ab") // not an id: the clean cut
        #expect(BuildIdentity.normalize("  \n") == nil)
        #expect(BuildIdentity.isDirty("0123456789ab-dirty-1f2e3d4c") && !BuildIdentity.isDirty("0123456789ab"))
    }

    @Test func aDirtyIdentityReadsAsLocalChanges() {
        #expect(BuildIdentity.display("0123456789ab-dirty-1f2e3d4c") == "0123456 (local changes)")
        #expect(BuildIdentity.display("0123456789ab-dirty-1f2e3d4c", withHash: true) == "0123456 (local changes 1f2e3d4c)")
        #expect(BuildIdentity.display("0123456789ab") == "0123456789ab")
    }

    @Test func aDirtyBundleIsFoundWithItsWholeIdentity() throws {
        let fm = FileManager.default
        let resources = fm.temporaryDirectory.appendingPathComponent("chirp-dirty-bundle-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: resources) }
        let source = resources.appendingPathComponent("server/src/chirp_server")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try "[project]".write(to: resources.appendingPathComponent("server/pyproject.toml"), atomically: true, encoding: .utf8)
        try "".write(to: resources.appendingPathComponent("server/uv.lock"), atomically: true, encoding: .utf8)
        let installer = resources.appendingPathComponent("install-server.sh")
        try "#!/bin/sh\n".write(to: installer, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installer.path)
        try "0123456789ab-dirty-1f2e3d4c\n".write(to: source.appendingPathComponent("BUILD_COMMIT"), atomically: true, encoding: .utf8)
        #expect(BundledServer.locate(resources: resources)?.commit == "0123456789ab-dirty-1f2e3d4c")
    }

    @Test func dirtyIdentitiesCompareByExactString() {
        func offered(running: String?, bundled: String) -> Bool {
            var b = bundle; b.commit = bundled
            var h = current(commit: running)
            h.commit = running
            return notice(h, process: managed, bundle: b, program: installedPython)?.kind == .updateAvailable
        }
        let clean = "0123456789ab", dirtyA = "0123456789ab-dirty-1f2e3d4c", dirtyB = "0123456789ab-dirty-aaaa0000"
        #expect(offered(running: clean, bundled: dirtyA)) // local server edits on the running HEAD are installed
        #expect(offered(running: dirtyA, bundled: clean)) // and a clean build replaces a dirty one
        #expect(offered(running: dirtyA, bundled: dirtyB))
        #expect(!offered(running: dirtyA, bundled: dirtyA)) // the same dirty build matches itself after Update Server
        #expect(!offered(running: clean, bundled: clean))
        #expect(ServerUpdate.commitDiffers(health: current(commit: clean), bundle: BundledServer(directory: bundle.directory, installer: bundle.installer, commit: dirtyA)))
    }

    @Test func theUpdateAvailableMessageNamesLocalChanges() {
        #expect(ServerUpdate.updateAvailableMessage(running: "0123456789ab", bundled: "0123456789ab-dirty-1f2e3d4c")
            == "Server update available: this Mac’s Chirp server runs build 0123456789ab and this app carries 0123456 (local changes).")
        // Two dirty builds of one commit read the same, so the change hash tells them apart.
        #expect(ServerUpdate.updateAvailableMessage(running: "0123456789ab-dirty-1f2e3d4c", bundled: "0123456789ab-dirty-aaaa0000")
            == "Server update available: this Mac’s Chirp server runs build 0123456 (local changes 1f2e3d4c) and this app carries 0123456 (local changes aaaa0000).")
        #expect(ServerUpdate.updateAvailableMessage(running: nil, bundled: "0123456789ab-dirty-1f2e3d4c")
            == "Server update available: this app carries a newer Chirp server (build 0123456 (local changes)) than the one running on this Mac.")
    }
}

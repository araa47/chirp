import AppKit
import Foundation
import Testing
@testable import ChirpCore
@testable import ChirpUI

@Suite struct AppInstallTests {
    private let sha = "0123456789abcdef0123456789abcdef01234567"
    private let tip = "fedcba9876543210fedcba9876543210fedcba98"
    private let paths = AppInstall.Paths(home: "/Users/me")
    private var clean: AppBuild { AppBuild(commit: sha, repository: "araa47/chirp") }
    private var dirty: AppBuild { AppBuild(commit: sha, repository: "araa47/chirp", dirty: true) }
    private let behind = AppUpdateState.behind(count: 3, titles: ["a"], truncated: false, alsoAhead: 0)

    // MARK: when it is offered

    @Test func installIsOfferedWhenMainIsAheadAndReinstallForABuildGitHubDoesNotHaveExactly() {
        #expect(InstallOffer.make(app: behind, build: clean) == .install)
        #expect(InstallOffer.make(app: behind, build: dirty) == .reinstall)
        #expect(InstallOffer.make(app: .unknownCommit(build: "0123456"), build: clean) == .reinstall)
        #expect(InstallOffer.make(app: .upToDate(build: "0123456", aheadOfMain: 0), build: dirty) == .reinstall)
        #expect(InstallOffer.install.buttonTitle == "Install Update" && InstallOffer.reinstall.buttonTitle == "Reinstall")
    }

    @Test func nothingIsOfferedForACurrentOrBranchBuildAFailedCheckOrABuildOutsideGit() {
        #expect(InstallOffer.make(app: .upToDate(build: "0123456", aheadOfMain: 0), build: clean) == nil)
        #expect(InstallOffer.make(app: .upToDate(build: "0123456", aheadOfMain: 2), build: clean) == nil)
        #expect(InstallOffer.make(app: .upToDate(build: "0123456", aheadOfMain: 2), build: dirty) == nil)
        #expect(InstallOffer.make(app: .checking, build: clean) == nil)
        #expect(InstallOffer.make(app: .unreachable(reason: "offline"), build: clean) == nil)
        #expect(InstallOffer.make(app: .noCommit, build: AppBuild(commit: nil)) == nil)
    }

    @Test func theButtonWaitsForADictationOrARecordingAndSaysWhy() {
        #expect(InstallPresentation.blockedReason(dictating: true, notesActive: true) == "Finish the dictation first: installing quits Chirp.")
        #expect(InstallPresentation.blockedReason(dictating: false, notesActive: true) == "Stop the Live Notes recording first: installing quits Chirp.")
        #expect(InstallPresentation.blockedReason(dictating: false, notesActive: false) == nil)
        let blocked = InstallPresentation.make(offer: .install, progress: .idle, blocked: InstallPresentation.recordingReason, unavailable: nil)
        #expect(blocked == InstallPresentation(buttonTitle: "Install Update", isEnabled: false, note: InstallPresentation.recordingReason, tone: .warning))
        let ready = InstallPresentation.make(offer: .reinstall, progress: .idle, blocked: nil, unavailable: nil)
        #expect(ready == InstallPresentation(buttonTitle: "Reinstall", isEnabled: true))
        #expect(InstallPresentation.make(offer: nil, progress: .idle, blocked: nil, unavailable: nil) == nil)
        let none = InstallPresentation.make(offer: .install, progress: .idle, blocked: nil, unavailable: InstallPresentation.noHelperReason)
        #expect(none?.isEnabled == false && none?.note == InstallPresentation.noHelperReason)
    }

    // MARK: the state machine and its words

    @Test func progressShowsEachStepAndDisablesTheButton() {
        let steps: [(InstallProgress, String)] = [
            (.resolving, "Finding the newest commit on main…"), (.starting, "Starting the update…"), (.downloading, "Downloading…"),
            (.building, "Building… (about 3 minutes)"), (.restarting, "Restarting Chirp…"), (.updatingServer, "Updating the server…"),
        ]
        for (progress, text) in steps {
            #expect(progress.isBusy && progress.text == text)
            // Even with no offer (a re-check while it runs), the progress stays in view.
            let shown = InstallPresentation.make(offer: nil, progress: progress, blocked: nil, unavailable: nil)
            #expect(shown == InstallPresentation(buttonTitle: "Install Update", isEnabled: false, note: text, tone: .working))
        }
        #expect(!InstallProgress.idle.isBusy && InstallProgress.idle.text == nil)
    }

    @Test func aFailureShowsItsReasonWithShowLogAndCanBeTriedAgain() {
        let failed = InstallProgress.failed(message: "The build failed: x", log: paths.log)
        let shown = InstallPresentation.make(offer: .install, progress: failed, blocked: nil, unavailable: nil)
        #expect(shown == InstallPresentation(buttonTitle: "Install Update", isEnabled: true, note: "The build failed: x", tone: .error, showsLog: true))
        let busy = InstallPresentation.make(offer: .install, progress: failed, blocked: InstallPresentation.dictatingReason, unavailable: nil)
        #expect(busy?.isEnabled == false && busy?.note == "The build failed: x Finish the dictation first: installing quits Chirp.")
        let noLog = InstallPresentation.make(offer: .install, progress: .failed(message: "Couldn’t find the newest commit on main: offline", log: nil), blocked: nil, unavailable: nil)
        #expect(noLog?.showsLog == false)
    }

    @Test func theStatusFileMapsToProgress() {
        func progress(_ phase: InstallStatus.Phase, alive: Bool = true) -> InstallProgress {
            .make(status: InstallStatus(phase: phase, target: tip, log: paths.log, helper: 42), helperAlive: alive)
        }
        #expect(progress(.starting) == .starting)
        #expect(progress(.downloading) == .downloading)
        #expect(progress(.building) == .building)
        #expect(progress(.ready) == .restarting && progress(.installing) == .restarting)
        #expect(progress(.server) == .updatingServer)
        #expect(progress(.done, alive: false) == .finished(commit: "fedcba9", server: nil))
        #expect(InstallProgress.make(status: InstallStatus(phase: .failed, message: "m", log: "/l"), helperAlive: false) == .failed(message: "m", log: "/l"))
        // A helper that is gone mid-way failed; its last step is not shown as still running.
        #expect(progress(.building, alive: false) == .failed(message: "The update stopped before it finished.", log: paths.log))
        #expect(InstallProgress.finished(commit: "fedcba9", server: nil).text == "Chirp updated to fedcba9.")
    }

    // MARK: the status file

    @Test func theStatusFileDecodesWhatTheHelperWritesAndIgnoresTheRest() throws {
        let written = #"{"version":1,"phase":"done","target":"\#(tip)","repository":"araa47/chirp","server":"Server updated and restarted.","log":"/Users/me/Library/Logs/Chirp/update.log","helper":4242,"updated":1764590000,"future":"field"}"#
        let status = try #require(InstallStatus.decode(Data(written.utf8)))
        #expect(status.phase == .done && status.target == tip && status.shortTarget == "fedcba9")
        #expect(status.server == "Server updated and restarted." && status.helper == 4242 && status.shown == nil)
        #expect(InstallStatus.decode(Data(#"{"phase":"teleporting"}"#.utf8)) == nil)
        #expect(InstallStatus.decode(Data("not json".utf8)) == nil)
        var shown = status
        shown.shown = true
        let encoded = try #require(shown.encoded())
        let again = try #require(InstallStatus.decode(encoded))
        #expect(again == shown)
    }

    @Test func theLaunchNoticeIsShownOnceForADoneOrFailedUpdate() {
        let done = InstallStatus(phase: .done, target: tip, server: "Server updated and restarted.", helper: 1)
        #expect(InstallNotice.make(status: done, helperAlive: false, paths: paths)
            == InstallNotice(title: "Chirp updated to fedcba9", text: "Server updated and restarted.", showsLog: false))
        let failed = InstallStatus(phase: .failed, target: tip, message: "The new Chirp did not start, so the previous one is back.", log: paths.log)
        #expect(InstallNotice.make(status: failed, helperAlive: false, paths: paths)
            == InstallNotice(title: "Couldn’t update Chirp", text: "The new Chirp did not start, so the previous one is back. The log is ~/Library/Logs/Chirp/update.log.", showsLog: true))
        var seen = done
        seen.shown = true
        #expect(InstallNotice.make(status: seen, helperAlive: false, paths: paths) == nil)
        #expect(InstallNotice.make(status: InstallStatus(phase: .server, helper: 1), helperAlive: true, paths: paths) == nil)
        #expect(InstallNotice.make(status: nil, helperAlive: false, paths: paths) == nil)
    }

    // MARK: the confirmation

    @Test func theConfirmationNamesTheTargetCommitAndWhatHappens() {
        let text = InstallConfirmation.make(offer: .install, repository: "araa47/chirp", target: tip, server: .update(port: 7821),
                                            runningExecutable: paths.executable, paths: paths)
        #expect(text.title == "Install Chirp fedcba9 from main?")
        #expect(text.confirmButton == "Install Update" && InstallConfirmation.cancelButton == "Cancel")
        #expect(text.text == """
            Chirp downloads araa47/chirp at fedcba9, the tip of main on GitHub, into ~/Library/Application Support/Chirp/source and builds it on this Mac (about 3 minutes). Then Chirp quits, ~/Applications/Chirp.app is replaced and Chirp opens again.

            Then it updates this Mac’s Chirp server from the new app and restarts it, which pauses dictation for a few seconds.

            macOS may ask for your login password so the build can use the “Chirp Local Dev” signing identity.

            If anything fails, the current Chirp stays. Everything is logged to ~/Library/Logs/Chirp/update.log.
            """)
        let elsewhere = InstallConfirmation.make(offer: .reinstall, repository: "someone/fork", target: tip, server: .remote(host: "studio.example"),
                                                 runningExecutable: "/Users/me/src/chirp/mac/build/Chirp.app/Contents/MacOS/ChirpMac", paths: paths)
        #expect(elsewhere.title == "Reinstall Chirp from main (fedcba9)?" && elsewhere.confirmButton == "Reinstall")
        #expect(elsewhere.text.contains("someone/fork at fedcba9"))
        #expect(elsewhere.text.contains("The server at studio.example is remote, so it is left alone."))
        #expect(elsewhere.text.hasSuffix("This copy of Chirp runs from ~/src/chirp/mac/build/Chirp.app/Contents/MacOS/ChirpMac; the update goes to ~/Applications/Chirp.app, which opens instead."))
    }

    @Test func onlyChirpsOwnLocalInstallUpdatesTheServer() {
        let python = ServerUpdate.installedPython(home: "/Users/me")
        #expect(InstallServerPlan.make(local: true, host: "127.0.0.1", port: 7821, agentProgram: python, home: "/Users/me") == .update(port: 7821))
        let remote = InstallServerPlan.make(local: false, host: "studio.example", port: 7821, agentProgram: python, home: "/Users/me")
        #expect(remote == .remote(host: "studio.example") && remote.leftAlone == "The server at studio.example is remote, so it was left alone.")
        let none = InstallServerPlan.make(local: true, host: "127.0.0.1", port: 7821, agentProgram: nil, home: "/Users/me")
        #expect(none.leftAlone == "This Mac has no Chirp-managed server (dev.chirp.server), so no server was updated.")
        let checkout = InstallServerPlan.make(local: true, host: "127.0.0.1", port: 7821, agentProgram: "/Users/me/src/chirp/server/.venv/bin/python", home: "/Users/me")
        #expect(checkout == .otherProgram("/Users/me/src/chirp/server/.venv/bin/python"))
        #expect(checkout.leftAlone == "This Mac’s server runs /Users/me/src/chirp/server/.venv/bin/python, not Chirp’s own install, so it was left alone.")
        #expect(InstallServerPlan.update(port: 1).leftAlone == nil)
    }

    // MARK: paths, the target request and the precise stop

    @Test func everythingLivesInTheAppsOwnFolders() {
        #expect(paths.source == "/Users/me/Library/Application Support/Chirp/source")
        #expect(paths.status == "/Users/me/Library/Application Support/Chirp/update-status.json")
        #expect(paths.log == "/Users/me/Library/Logs/Chirp/update.log")
        #expect(paths.scratch == "/Users/me/Library/Caches/Chirp/mac-build")
        #expect(paths.executable == "/Users/me/Applications/Chirp.app/Contents/MacOS/ChirpMac")
        #expect(paths.display("/Users/me") == "~" && paths.display("/Users/meow/x") == "/Users/meow/x" && paths.display("/tmp/x") == "/tmp/x")
    }

    @Test func theTargetIsMainsTipAskedWithoutAToken() async {
        #expect(AppInstall.mainHeadURL(repository: "araa47/chirp")?.absoluteString == "https://api.github.com/repos/araa47/chirp/commits/main")
        #expect(AppInstall.mainHeadURL(repository: "../x") == nil)
        #expect(AppInstall.target(statusCode: 200, rateLimitRemaining: 50, data: Data((tip.uppercased() + "\n").utf8)) == .commit(tip))
        #expect(AppInstall.target(statusCode: 200, rateLimitRemaining: 50, data: Data("<html>".utf8)) == .failed("GitHub’s answer was not a commit."))
        #expect(AppInstall.target(statusCode: 403, rateLimitRemaining: 0, data: Data()) == .failed("GitHub’s limit for requests without a token is reached. Try again later."))
        #expect(AppInstall.target(statusCode: 404, rateLimitRemaining: nil, data: Data()) == .failed("GitHub has no main for this repository."))
        let seen = Cell<URLRequest?>(nil)
        let checker = AppUpdateChecker { request in
            seen.value = request
            return (Data(tip.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(await checker.mainHead(clean) == .commit(tip))
        #expect(seen.value?.httpMethod == "GET" && seen.value?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(seen.value?.value(forHTTPHeaderField: "Accept") == "application/vnd.github.sha")
        let offline = AppUpdateChecker { _ in throw URLError(.notConnectedToInternet) }
        #expect(await offline.mainHead(clean) == .failed("This Mac is offline."))
    }

    @Test func onlyTheInstalledExecutableIsMatchedNeverAnotherChirpMac() {
        let ps = """
              101 /Users/me/Applications/Chirp.app/Contents/MacOS/ChirpMac
              102 /Users/me/src/chirp/mac/.build/debug/ChirpMac
              103 /tmp/chirp-local-gate/mac-build/arm64-apple-macosx/debug/ChirpMac
             1104 /Users/me/Applications/Chirp.app/Contents/MacOS/ChirpMac
              105 /Users/me/Applications/Chirp.app/Contents/MacOS/ChirpMac --selftest
              106 ChirpMac
              107 /Users/me/Applications/Chirp.app.prev/Contents/MacOS/ChirpMac
            junk line
            """
        #expect(AppInstall.pids(psOutput: ps, executable: paths.executable) == [101, 1104])
        #expect(AppInstall.pids(psOutput: ps, executable: paths.executable, excluding: 101) == [1104])
        let spaced = "  7 /Users/A B/Applications/Chirp.app/Contents/MacOS/ChirpMac\n"
        #expect(AppInstall.pids(psOutput: spaced, executable: "/Users/A B/Applications/Chirp.app/Contents/MacOS/ChirpMac") == [7])
    }

    @Test func theHelperGetsTheSameToolPathAsUpdateServer() {
        #expect(ServerUpdate.toolPath(uv: "/opt/homebrew/bin/uv", home: "/Users/me", inheritedPath: "/usr/bin:/bin")
            == "/opt/homebrew/bin:/Users/me/.local/bin:/usr/local/bin:/Users/me/.cargo/bin:/usr/bin:/bin")
        #expect(ServerUpdate.toolPath(uv: nil, home: "/Users/me", inheritedPath: nil).hasSuffix("/usr/bin:/bin:/usr/sbin:/sbin"))
    }

    // MARK: the window

    @MainActor @Test func theWindowShowsInstallUpdateItsProgressAndShowLog() {
        let view = UpdateCheckView()
        let server = ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil)
        view.apply(UpdateReport(build: clean, app: behind, server: server, install: InstallPresentation(buttonTitle: "Install Update", isEnabled: true)))
        #expect(!view.install.isHidden && view.install.isEnabled && view.install.title == "Install Update")
        #expect(view.install.keyEquivalent == "\r" && view.showLog.isHidden)
        view.apply(UpdateReport(build: clean, app: behind, server: server,
                                install: .make(offer: .install, progress: .building, blocked: nil, unavailable: nil)))
        #expect(!view.install.isEnabled)
        view.apply(UpdateReport(build: clean, app: behind, server: server,
                                install: .make(offer: .install, progress: .failed(message: "The build failed.", log: "/l"), blocked: nil, unavailable: nil)))
        #expect(!view.showLog.isHidden && view.install.isEnabled)
        view.apply(UpdateReport(build: clean, app: .upToDate(build: "0123456", aheadOfMain: 0), server: server))
        #expect(view.install.isHidden && view.showLog.isHidden)
        #expect(UpdateCheckView.privacyNote.hasSuffix("Nothing is downloaded or installed until you press Install Update and confirm."))
    }

    // MARK: the scripts

    @Test func bundleShCarriesTheHelperAndInstallShNoLongerKillsByName() throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = try String(contentsOf: mac.appendingPathComponent("scripts/bundle.sh"), encoding: .utf8)
        #expect(bundle.contains(#"cp scripts/install-update.sh "$APP/Contents/Resources/install-update.sh""#))
        func commands(_ script: String) throws -> String {
            try String(contentsOf: mac.appendingPathComponent("scripts/" + script), encoding: .utf8).split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }.joined(separator: "\n")
        }
        for script in ["install.sh", "install-update.sh"] {
            let code = try commands(script)
            #expect(!code.contains("pkill") && !code.contains("killall"), "\(script)")
            #expect(code.contains("ps -axo pid=,comm="), "\(script)")
        }
        #expect(FileManager.default.isExecutableFile(atPath: mac.appendingPathComponent("scripts/install-update.sh").path))
    }
}

/// A mutable cell a `@Sendable` transport can write.
private final class Cell<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

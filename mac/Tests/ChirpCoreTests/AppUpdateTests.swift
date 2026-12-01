import AppKit
import Foundation
import Testing
@testable import ChirpCore
@testable import ChirpUI

@Suite struct AppUpdateTests {
    private let sha = "0123456789abcdef0123456789abcdef01234567"
    private var build: AppBuild { AppBuild(commit: sha, repository: "araa47/chirp") }

    private func compareJSON(status: String, ahead: Int, behind: Int = 0, titles: [String]) -> Data {
        let commits = titles.enumerated().map { #"{"sha":"\#(String(repeating: "a", count: 39))\#($0.offset % 10)","commit":{"message":"\#($0.element.replacingOccurrences(of: "\n", with: "\\n"))"},"extra":{"ignored":true}}"# }
        return Data(#"{"url":"x","status":"\#(status)","ahead_by":\#(ahead),"behind_by":\#(behind),"total_commits":\#(ahead),"commits":[\#(commits.joined(separator: ","))],"files":[{"filename":"a"}]}"#.utf8)
    }

    // MARK: the build and its URLs

    @Test func theBuildComesFromInfoPlistAndFallsBackToTheDefaultRepository() {
        let b = AppBuild(infoDictionary: ["ChirpBuildCommit": sha, "ChirpRepository": "someone/fork"])
        #expect(b.commit == sha && b.repository == "someone/fork" && b.shortCommit == "0123456")
        let bare = AppBuild(infoDictionary: ["ChirpBuildCommit": sha])
        #expect(bare.repository == "araa47/chirp")
        let none = AppBuild(infoDictionary: nil)
        #expect(none.commit == nil && none.shortCommit == nil && none.repository == "araa47/chirp")
    }

    @Test func aBuildWithLocalChangesKeepsTheCleanShaForGitHubAndSaysSo() {
        let dirty = AppBuild(infoDictionary: ["ChirpBuildCommit": sha, "ChirpBuildDirty": true])
        #expect(dirty.dirty && dirty.commit == sha)
        #expect(dirty.compareAPIURL == build.compareAPIURL && dirty.compareWebURL == build.compareWebURL)
        #expect(!AppBuild(infoDictionary: ["ChirpBuildCommit": sha, "ChirpBuildDirty": false]).dirty)
        #expect(!AppBuild(infoDictionary: ["ChirpBuildCommit": sha]).dirty)
        let server = ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil)
        let identical = AppUpdateState.upToDate(build: "0123456", aheadOfMain: 0)
        #expect(UpdateReport(build: build, app: identical, server: server).appDetails.isEmpty)
        let report = UpdateReport(build: dirty, app: identical, server: server)
        #expect(report.appDetails == ["This build has local changes on top of 0123456, so it is not exactly what GitHub has."])
        let behind = UpdateReport(build: dirty, app: .behind(count: 2, titles: ["a"], truncated: false, alsoAhead: 0), server: server)
        #expect(behind.appDetails.first == report.appDetails.first && behind.appDetails.count > 1)
    }

    @Test func aMalformedCommitOrRepositoryNeverReachesAURL() {
        #expect(AppBuild(commit: "abc123", repository: "a/b").commit == nil)
        #expect(AppBuild(commit: String(repeating: "z", count: 40), repository: "a/b").commit == nil)
        #expect(AppBuild(commit: sha.uppercased(), repository: "a/b").commit == sha)
        for bad in ["", "araa47", "a/b/c", "a b/c", "../chirp", "a/..", "a/b?x=1", "a/b#frag", "https://evil.example/x", "a/b\n"] {
            #expect(AppBuild(commit: sha, repository: bad).repository == "araa47/chirp", "\(bad)")
        }
    }

    @Test func theURLsAreTheCompareEndpointTheComparisonPageAndTheRepository() {
        #expect(build.compareAPIURL?.absoluteString == "https://api.github.com/repos/araa47/chirp/compare/\(sha)...main?per_page=100")
        #expect(build.compareWebURL?.absoluteString == "https://github.com/araa47/chirp/compare/\(sha)...main")
        #expect(build.repositoryURL.absoluteString == "https://github.com/araa47/chirp")
        let outside = AppBuild(commit: nil, repository: "araa47/chirp")
        #expect(outside.compareAPIURL == nil && outside.compareWebURL == nil)
    }

    // MARK: decoding and the states

    @Test func compareJSONDecodesTheFieldsTheSummaryNeeds() throws {
        let data = compareJSON(status: "ahead", ahead: 2, titles: ["first\n\nbody", "second"])
        let compare = try JSONDecoder().decode(GitHubCompare.self, from: data)
        #expect(compare.status == "ahead" && compare.aheadBy == 2 && compare.behindBy == 0)
        #expect(compare.commits.map(\.commit.message) == ["first\n\nbody", "second"])
        let minimal = try JSONDecoder().decode(GitHubCompare.self, from: Data(#"{"status":"identical"}"#.utf8))
        #expect(minimal.aheadBy == 0 && minimal.commits.isEmpty)
        #expect(GitHubCompare.title("Fix the thing (#12)\n\nlong body") == "Fix the thing (#12)")
        #expect(GitHubCompare.title(String(repeating: "x", count: 200)).count == 80)
    }

    @Test func identicalIsUpToDate() {
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: 59, data: compareJSON(status: "identical", ahead: 0, titles: []))
        #expect(state == .upToDate(build: "0123456", aheadOfMain: 0))
        #expect(state.headline == "Chirp is up to date (build 0123456).")
        #expect(state.details.isEmpty && state.tone == .ok && !state.offersRetry)
    }

    @Test func aBuildAheadOfMainIsUpToDateAndSaysSo() {
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: nil, data: compareJSON(status: "behind", ahead: 0, behind: 3, titles: []))
        #expect(state == .upToDate(build: "0123456", aheadOfMain: 3))
        #expect(state.details == ["This build is 3 commits ahead of main."])
        #expect(AppUpdateState.upToDate(build: "x", aheadOfMain: 1).details == ["This build is 1 commit ahead of main."])
    }

    @Test func updatesOnGitHubListTheNewestTitlesAndHowToUpdate() {
        let titles = ["one", "two", "three", "four", "five", "six"] // oldest first, as GitHub returns them
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: 40, data: compareJSON(status: "ahead", ahead: 6, titles: titles))
        #expect(state == .behind(count: 6, titles: ["six", "five", "four", "three"], truncated: false, alsoAhead: 0))
        #expect(state.headline == "6 updates on GitHub since this build")
        #expect(state.tone == .warning)
        #expect(state.details == ["Latest changes:", "• six", "• five", "• four", "• three", "", AppUpdateState.howToUpdate])
        #expect(AppUpdateState.howToUpdate == "Install Update downloads main, builds it on this Mac and restarts Chirp, then updates Chirp’s own server. Or rerun scripts/install-mac.sh from an updated checkout, or chirp-app-install on Nix-managed Macs.")
    }

    @Test func oneUpdateIsSingular() {
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: nil, data: compareJSON(status: "ahead", ahead: 1, titles: ["only"]))
        #expect(state.headline == "1 update on GitHub since this build")
    }

    @Test func moreCommitsThanOnePageListTheFirstAfterTheBuild() {
        let titles = (1...100).map { "c\($0)" }
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: nil, data: compareJSON(status: "ahead", ahead: 130, titles: titles))
        #expect(state == .behind(count: 130, titles: ["c1", "c2", "c3", "c4"], truncated: true, alsoAhead: 0))
        #expect(state.details.first == "First changes after this build:")
    }

    @Test func divergedAlsoSaysWhatTheBuildHasThatMainLacks() {
        let state = AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: nil, data: compareJSON(status: "diverged", ahead: 2, behind: 1, titles: ["a", "b"]))
        #expect(state.headline == "2 updates on GitHub since this build")
        #expect(state.details.contains("This build also has 1 commit that is not on main."))
    }

    @Test func aBuildWithoutACommitHasNothingToCompare() {
        let outside = AppBuild(commit: nil)
        let state = AppUpdateState.make(build: outside, statusCode: 200, rateLimitRemaining: nil, data: Data())
        #expect(state == .noCommit)
        #expect(state.headline == "This build has no commit to compare." && state.tone == .error && !state.offersRetry)
    }

    @Test func aCommitGitHubDoesNotKnowIsSaidSo() {
        let state = AppUpdateState.make(build: build, statusCode: 404, rateLimitRemaining: nil, data: Data())
        #expect(state == .unknownCommit(build: "0123456"))
        #expect(state.headline == "GitHub doesn’t know this build (0123456).")
        #expect(state.details == ["It may be a commit that exists only on this Mac, or one that is not on GitHub yet."])
    }

    @Test func offlineRateLimitedAndOtherFailuresAreCouldntReachGitHubWithRetry() {
        let limited = AppUpdateState.make(build: build, statusCode: 403, rateLimitRemaining: 0, data: Data())
        #expect(limited.headline == "Couldn’t reach GitHub." && limited.offersRetry)
        #expect(limited.details == ["GitHub’s limit for requests without a token is reached. Try again later."])
        #expect(AppUpdateState.make(build: build, statusCode: 429, rateLimitRemaining: nil, data: Data()).details == limited.details)
        #expect(AppUpdateState.make(build: build, statusCode: 403, rateLimitRemaining: 12, data: Data()).details == ["GitHub refused the request (HTTP 403)."])
        #expect(AppUpdateState.make(build: build, statusCode: 502, rateLimitRemaining: nil, data: Data()).details == ["GitHub answered HTTP 502."])
        #expect(AppUpdateState.make(build: build, statusCode: 200, rateLimitRemaining: nil, data: Data("<html>".utf8)).offersRetry)
        let offline = AppUpdateState.make(error: URLError(.notConnectedToInternet))
        #expect(offline == .unreachable(reason: "This Mac is offline."))
        #expect(AppUpdateState.make(error: URLError(.timedOut)).headline == "Couldn’t reach GitHub.")
        #expect(AppUpdateState.checking.headline == "Checking GitHub…" && AppUpdateState.checking.tone == .working)
    }

    // MARK: the request

    @Test func aCheckSendsOneUnauthenticatedGET() async {
        let seen = Box<URLRequest?>(nil)
        let checker = AppUpdateChecker { request in
            seen.value = request
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["x-ratelimit-remaining": "58"])!
            return (Data(#"{"status":"identical"}"#.utf8), response)
        }
        let state = await checker.check(build)
        #expect(state == .upToDate(build: "0123456", aheadOfMain: 0))
        let request = seen.value
        #expect(request?.httpMethod == "GET" && request?.httpBody == nil)
        #expect(request?.url == build.compareAPIURL)
        #expect(request?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request?.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request?.value(forHTTPHeaderField: "User-Agent") == "Chirp")
    }

    @Test func aBuildWithoutACommitMakesNoRequest() async {
        let called = Box(false)
        let checker = AppUpdateChecker { _ in called.value = true; throw URLError(.badURL) }
        #expect(await checker.check(AppBuild(commit: nil)) == .noCommit)
        #expect(called.value == false)
    }

    @Test func aFailedRequestBecomesAnUnreachableState() async {
        let checker = AppUpdateChecker { _ in throw URLError(.cannotFindHost) }
        let state = await checker.check(build)
        #expect(state.headline == "Couldn’t reach GitHub." && state.offersRetry)
    }

    // MARK: the server's side

    private let utc = TimeZone(identifier: "UTC")!
    private var currentHealth: Health {
        Health(engine: "parakeet", ready: true, commit: "bbbbbbbbbbbb", api: ServerRequirement.current.api,
               capabilities: ServerRequirement.current.capabilities, source: "~/Library/Application Support/Chirp/server")
    }
    private let managed = ServerProcess(pid: 7, label: "dev.chirp.server")
    private let bundle = BundledServer(directory: URL(fileURLWithPath: "/a/server"), installer: URL(fileURLWithPath: "/a/install-server.sh"), commit: "cccccccccccc")

    @Test func theServerIsUpToDateOutOfDateOrUpdatable() {
        #expect(ServerUpdateStatus.make(health: currentHealth, notice: nil, local: true, host: "127.0.0.1")
            == ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil))
        let update = ServerNotice.make(health: currentHealth, process: managed, local: true, host: "h", bundle: bundle,
                                       agentProgram: ServerUpdate.installedPython(home: NSHomeDirectory()))
        let available = ServerUpdateStatus.make(health: currentHealth, notice: update, local: true, host: "h")
        #expect(available.kind == .updateAvailable && available.fix == .update && available.headline.hasPrefix("Server update available"))
        let old = Health(engine: "parakeet", ready: true)
        let outdated = ServerUpdateStatus.make(health: old, notice: ServerNotice.make(health: old, process: managed, local: true, host: "h"), local: true, host: "h")
        #expect(outdated.kind == .outdated && outdated.fix == .restart && outdated.headline.contains("out of date"))
        #expect(outdated.tone == .warning && ServerUpdateStatus(kind: .upToDate, headline: "", fix: nil).tone == .ok)
    }

    @Test func aRemoteServerNamesTheHostAndOffersNothing() {
        let ok = ServerUpdateStatus.make(health: currentHealth, notice: nil, local: false, host: "mac.example")
        #expect(ok.kind == .remote && ok.fix == nil)
        #expect(ok.headline == "The server at mac.example is up to date. It is remote, so Chirp does not update it.")
        let old = Health(engine: "parakeet", ready: true)
        let notice = ServerNotice.make(health: old, process: nil, local: false, host: "mac.example")
        let outdated = ServerUpdateStatus.make(health: old, notice: notice, local: false, host: "mac.example")
        #expect(outdated.kind == .remote && outdated.fix == nil && outdated.headline.contains("mac.example"))
    }

    @Test func anUnreachableOrTokenlessServerIsNamedNotGuessed() {
        let down = ServerUpdateStatus.make(health: nil, notice: nil, local: true, host: "127.0.0.1")
        #expect(down == ServerUpdateStatus(kind: .unreachable, headline: "Couldn’t reach the server at 127.0.0.1.", fix: nil) && down.tone == .error)
        let tokenless = ServerUpdateStatus.make(health: Health(ok: true), notice: nil, local: true, host: "127.0.0.1")
        #expect(tokenless.kind == .unverified)
        #expect(tokenless.headline == "The server at 127.0.0.1 answered, but its build can’t be checked without the pairing token.")
    }

    // MARK: the whole report

    @Test func viewOnGitHubOpensTheComparisonOnlyWhenBehind() {
        let server = ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil)
        func report(_ app: AppUpdateState) -> UpdateReport { UpdateReport(build: build, app: app, server: server) }
        #expect(report(.behind(count: 2, titles: [], truncated: false, alsoAhead: 0)).gitHubURL == build.compareWebURL)
        for state in [AppUpdateState.upToDate(build: "x", aheadOfMain: 0), .noCommit, .unknownCommit(build: "x"), .unreachable(reason: "r"), .checking] {
            #expect(report(state).gitHubURL == build.repositoryURL)
        }
        #expect(UpdateReport.gitHubButtonTitle == "View on GitHub")
        #expect(UpdateReport(build: build, app: .checking, server: server, serverMessage: "Updating server…").serverBusy)
        #expect(!UpdateReport(build: build, app: .checking, server: server, serverMessage: "Could not update the server: x").serverBusy)
    }

    @MainActor @Test func theWindowShowsEachStateWithItsButtons() {
        let view = UpdateCheckView()
        let update = ServerUpdateStatus(kind: .updateAvailable, headline: "Server update available: …", fix: .update)
        view.apply(UpdateReport(build: build, app: .upToDate(build: "0123456", aheadOfMain: 0), server: update))
        #expect(view.gitHub.title == "View on GitHub" && view.again.title == "Check Again" && view.again.isEnabled)
        #expect(!view.serverFix.isHidden && view.serverFix.title == "Update Server" && view.serverFix.isEnabled)
        view.apply(UpdateReport(build: build, app: .unreachable(reason: "This Mac is offline."), server: update, serverMessage: "Updating server…"))
        #expect(view.again.title == "Retry" && !view.serverFix.isEnabled)
        view.apply(UpdateReport(build: build, app: .checking, server: ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil)))
        #expect(view.serverFix.isHidden && !view.again.isEnabled)
        #expect(view.fittingHeight > 100)
    }

    // MARK: where it lives

    @Test func theMenuAlwaysHasCheckForUpdates() {
        let m = MenuInputs()
        let row = MenuContent.entries(m).first { $0.action == .checkForUpdates }
        #expect(row?.title == "Check for Updates…" && row?.isEnabled == true)
        var busy = MenuInputs(); busy.paused = true; busy.notesRecording = true
        #expect(MenuContent.entries(busy).contains { $0.action == .checkForUpdates })
        let titles = MenuContent.entries(m).map(\.title)
        #expect(titles.firstIndex(of: "Check for Updates…")! < titles.firstIndex(of: "Settings…")!)
    }

    @MainActor @Test func aboutHasTheSameButton() {
        var fired = 0
        let about = AboutView(icon: nil, info: AboutInfo(), onCheckUpdates: { fired += 1 })
        #expect(!about.checkUpdates.isHidden && about.checkUpdates.title == "Check for Updates…")
        about.checkUpdates.performClick(nil)
        #expect(fired == 1)
        #expect(AboutView(icon: nil, info: AboutInfo()).checkUpdates.isHidden)
    }

    // MARK: bundle.sh's remote parsing

    @Test(arguments: [
        ("https://github.com/araa47/chirp.git", "araa47/chirp"),
        ("https://github.com/araa47/chirp", "araa47/chirp"),
        ("git@github.com:araa47/chirp.git", "araa47/chirp"),
        ("ssh://git@github.com/araa47/chirp.git", "araa47/chirp"),
        ("ssh://git@github.com:22/araa47/chirp.git", "araa47/chirp"),
        ("https://user:secret@github.com/araa47/chirp.git", "araa47/chirp"),
        ("git://github.com/a/b/", "a/b"),
        ("https://github.com/Foo-Bar/my.repo.git", "Foo-Bar/my.repo"),
        ("https://gitlab.com/a/b.git", ""),
        ("https://github.com/a", ""),
        ("https://github.com/a/b/c", ""),
        ("not a url", ""),
        ("", ""),
    ])
    func theRemoteParserPrintsOwnerSlashRepoOrNothing(remote: String, expected: String) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/github-repo.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, remote]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(out == expected)
        #expect(!out.contains("secret"))
    }
}

/// A mutable cell a `@Sendable` transport can write.
private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

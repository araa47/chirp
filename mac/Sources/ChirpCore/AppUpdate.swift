import Foundation

/// The commit this app was built from and the GitHub repository it came from, as `mac/scripts/bundle.sh` records them in
/// Info.plist (`ChirpBuildCommit`, `ChirpBuildDirty`, `ChirpRepository`). Check for Updates compares the commit with `main` on GitHub.
public struct AppBuild: Equatable, Sendable {
    public static let defaultRepository = "araa47/chirp"
    public static let branch = "main"

    /// The full 40-character SHA; nil for a build made outside git.
    public var commit: String?
    /// `owner/repo`.
    public var repository: String
    /// The work tree had uncommitted changes when the app was built, so it is `commit` plus local edits. GitHub still only
    /// knows `commit`, which is what the comparison uses.
    public var dirty: Bool

    public init(commit: String? = nil, repository: String = AppBuild.defaultRepository, dirty: Bool = false) {
        self.dirty = dirty
        self.commit = Self.isValid(commit: commit) ? commit?.lowercased() : nil
        self.repository = Self.isValid(repository: repository) ? repository : Self.defaultRepository
    }

    /// From the bundle's Info.plist. A missing or malformed repository falls back to `araa47/chirp`; a malformed commit
    /// counts as none, so nothing odd ever reaches a URL.
    public init(infoDictionary: [String: Any]?) {
        self.init(commit: infoDictionary?["ChirpBuildCommit"] as? String,
                  repository: infoDictionary?["ChirpRepository"] as? String ?? Self.defaultRepository,
                  dirty: infoDictionary?["ChirpBuildDirty"] as? Bool ?? false)
    }

    public static func isValid(commit: String?) -> Bool {
        guard let commit, commit.count == 40 else { return false }
        return commit.allSatisfy { $0.isHexDigit }
    }

    public static func isValid(repository: String) -> Bool {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.allSatisfy(allowed.contains) }
    }

    /// Seven characters, as `git log --oneline` shows.
    public var shortCommit: String? { commit.map { String($0.prefix(7)) } }

    /// The repository's page, for "View on GitHub".
    public var repositoryURL: URL { URL(string: "https://github.com/\(repository)")! }

    /// What changed on `main` since this build, for people.
    public var compareWebURL: URL? { commit.flatMap { URL(string: "https://github.com/\(repository)/compare/\($0)...\(Self.branch)") } }

    /// The public compare endpoint, asked without a token. 100 commits is the most it returns per page.
    public var compareAPIURL: URL? {
        commit.flatMap { URL(string: "https://api.github.com/repos/\(repository)/compare/\($0)...\(Self.branch)?per_page=100") }
    }
}

/// The part of GitHub's compare response (`base...head`, here this build ... main) the summary needs.
/// `status` is how `main` stands against the build: `ahead` (main has newer commits), `identical`, `behind` (main is
/// inside the build, which is ahead of it) or `diverged`. So `aheadBy` counts the commits main has that the build lacks.
public struct GitHubCompare: Decodable, Equatable, Sendable {
    public struct Item: Decodable, Equatable, Sendable {
        public struct Detail: Decodable, Equatable, Sendable { public var message: String }
        public var sha: String
        public var commit: Detail
    }

    public var status: String
    public var aheadBy: Int
    public var behindBy: Int
    /// Oldest first; at most one page.
    public var commits: [Item]

    enum CodingKeys: String, CodingKey { case status, aheadBy = "ahead_by", behindBy = "behind_by", commits }

    public init(status: String, aheadBy: Int, behindBy: Int, commits: [Item]) {
        self.status = status; self.aheadBy = aheadBy; self.behindBy = behindBy; self.commits = commits
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        aheadBy = try c.decodeIfPresent(Int.self, forKey: .aheadBy) ?? 0
        behindBy = try c.decodeIfPresent(Int.self, forKey: .behindBy) ?? 0
        commits = try c.decodeIfPresent([Item].self, forKey: .commits) ?? []
    }

    /// The first line of a commit message, cut to fit a row.
    public static func title(_ message: String, limit: Int = 80) -> String {
        let line = message.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }
}

/// How this build stands against `main` on GitHub.
public enum AppUpdateState: Equatable, Sendable {
    public static let titleCount = 4

    case checking
    /// `aheadOfMain` > 0 when the build holds commits `main` does not (a branch or an unmerged change).
    case upToDate(build: String, aheadOfMain: Int)
    /// `main` has `count` commits this build lacks. `titles` are the newest few, or the first few after the build when
    /// there were more than one response holds (`truncated`). `alsoAhead` counts commits the build has that `main` lacks.
    case behind(count: Int, titles: [String], truncated: Bool, alsoAhead: Int)
    /// A build made outside git.
    case noCommit
    /// GitHub answered 404: a commit it does not know (one that exists only on this Mac, or is not pushed yet).
    case unknownCommit(build: String)
    case unreachable(reason: String)

    public enum Tone: Sendable { case ok, warning, error, working }

    public var tone: Tone {
        switch self {
        case .checking: .working
        case .upToDate: .ok
        case .behind: .warning
        case .noCommit, .unknownCommit, .unreachable: .error
        }
    }

    public var headline: String {
        switch self {
        case .checking: "Checking GitHub…"
        case .upToDate(let build, _): "Chirp is up to date (build \(build))."
        case .behind(let count, _, _, _): count == 1 ? "1 update on GitHub since this build" : "\(count) updates on GitHub since this build"
        case .noCommit: "This build has no commit to compare."
        case .unknownCommit(let build): "GitHub doesn’t know this build (\(build))."
        case .unreachable: "Couldn’t reach GitHub."
        }
    }

    /// The lines under the headline.
    public var details: [String] {
        switch self {
        case .checking: return []
        case .upToDate(_, let ahead):
            return ahead > 0 ? ["This build is \(ahead) commit\(ahead == 1 ? "" : "s") ahead of \(AppBuild.branch)."] : []
        case .behind(_, let titles, let truncated, let alsoAhead):
            var lines: [String] = []
            if !titles.isEmpty { lines.append(truncated ? "First changes after this build:" : "Latest changes:") }
            lines += titles.map { "• " + $0 }
            if alsoAhead > 0 { lines.append("This build also has \(alsoAhead) commit\(alsoAhead == 1 ? "" : "s") that \(alsoAhead == 1 ? "is" : "are") not on \(AppBuild.branch).") }
            lines += ["", Self.howToUpdate]
            return lines
        case .noCommit: return ["Chirp was built outside a git checkout, so there is nothing to compare with GitHub."]
        case .unknownCommit: return ["It may be a commit that exists only on this Mac, or one that is not on GitHub yet."]
        case .unreachable(let reason): return [reason]
        }
    }

    public static let howToUpdate = "Install Update downloads main, builds it on this Mac and restarts Chirp, then updates Chirp’s own server. Or rerun scripts/install-mac.sh from an updated checkout, or chirp-app-install on Nix-managed Macs."

    /// Retry is offered when asking again could change the answer.
    public var offersRetry: Bool { if case .unreachable = self { true } else { false } }

    /// The state for GitHub's answer to the compare request. Pure: the transport is `AppUpdateChecker`'s.
    public static func make(build: AppBuild, statusCode: Int, rateLimitRemaining: Int?, data: Data) -> AppUpdateState {
        guard let short = build.shortCommit else { return .noCommit }
        switch statusCode {
        case 200:
            guard let compare = try? JSONDecoder().decode(GitHubCompare.self, from: data) else {
                return .unreachable(reason: "GitHub’s answer was not what Chirp expected.")
            }
            return make(short: short, compare: compare)
        case 404: return .unknownCommit(build: short)
        case 403, 429:
            return .unreachable(reason: rateLimitRemaining == 0 || statusCode == 429
                                ? "GitHub’s limit for requests without a token is reached. Try again later."
                                : "GitHub refused the request (HTTP \(statusCode)).")
        default: return .unreachable(reason: "GitHub answered HTTP \(statusCode).")
        }
    }

    static func make(short: String, compare: GitHubCompare) -> AppUpdateState {
        switch compare.status {
        case "identical": return .upToDate(build: short, aheadOfMain: 0)
        case "behind": return .upToDate(build: short, aheadOfMain: compare.behindBy)
        default:
            let count = max(compare.aheadBy, compare.commits.count)
            guard count > 0 else { return .upToDate(build: short, aheadOfMain: 0) }
            let truncated = compare.commits.count < count
            let picked = truncated ? Array(compare.commits.prefix(titleCount)) : Array(compare.commits.suffix(titleCount).reversed())
            return .behind(count: count, titles: picked.map { GitHubCompare.title($0.commit.message) }.filter { !$0.isEmpty },
                           truncated: truncated, alsoAhead: compare.status == "diverged" ? compare.behindBy : 0)
        }
    }

    /// The state when the request itself failed (offline, timed out, DNS).
    public static func make(error: Error) -> AppUpdateState {
        .unreachable(reason: (error as? URLError)?.code == .notConnectedToInternet ? "This Mac is offline." : error.localizedDescription)
    }
}

/// One unauthenticated GET to GitHub's public compare endpoint, made only when the user asks. It sends no token, no
/// identifier and no body; GitHub sees an IP address and a generic user agent.
public struct AppUpdateChecker: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let transport: Transport

    public init(transport: @escaping Transport = AppUpdateChecker.urlSession) { self.transport = transport }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await transport(request) }

    public func check(_ build: AppBuild) async -> AppUpdateState {
        guard build.shortCommit != nil, let url = build.compareAPIURL else { return .noCommit }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Chirp", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport(request)
            return .make(build: build, statusCode: response.statusCode,
                         rateLimitRemaining: response.value(forHTTPHeaderField: "x-ratelimit-remaining").flatMap(Int.init), data: data)
        } catch is CancellationError {
            return .checking
        } catch {
            return .make(error: error)
        }
    }

    /// An ephemeral session: no cookies, no cache, no credentials.
    @Sendable public static func urlSession(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// How the server stands against this app, for Check for Updates: the existing `ServerNotice` states, plus the ones the
/// menu never shows (up to date, remote, unreachable).
public struct ServerUpdateStatus: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case upToDate, updateAvailable, outdated, remote, unreachable, unverified }

    public var kind: Kind
    public var headline: String
    /// The action that applies, if any: Update Server, Restart server or Use Chirp’s managed server instead.
    public var fix: ServerFix?

    public init(kind: Kind, headline: String, fix: ServerFix?) {
        self.kind = kind; self.headline = headline; self.fix = fix
    }

    public var tone: AppUpdateState.Tone {
        switch kind {
        case .upToDate: .ok
        case .updateAvailable, .outdated: .warning
        case .remote, .unverified: .ok
        case .unreachable: .error
        }
    }

    public static func make(health: Health?, notice: ServerNotice?, local: Bool, host: String) -> ServerUpdateStatus {
        guard let health, health.ok else {
            return ServerUpdateStatus(kind: .unreachable, headline: "Couldn’t reach the server at \(host).", fix: nil)
        }
        guard health.engine != nil else {
            return ServerUpdateStatus(kind: .unverified, headline: "The server at \(host) answered, but its build can’t be checked without the pairing token.", fix: nil)
        }
        if let notice {
            if !local { return ServerUpdateStatus(kind: .remote, headline: notice.message, fix: nil) }
            return ServerUpdateStatus(kind: notice.kind == .outdated ? .outdated : .updateAvailable, headline: notice.message, fix: notice.fix)
        }
        if !local { return ServerUpdateStatus(kind: .remote, headline: "The server at \(host) is up to date. It is remote, so Chirp does not update it.", fix: nil) }
        return ServerUpdateStatus(kind: .upToDate, headline: "Server is up to date.", fix: nil)
    }
}

/// Everything the Check for Updates window shows.
public struct UpdateReport: Equatable, Sendable {
    public var build: AppBuild
    public var app: AppUpdateState
    public var server: ServerUpdateStatus
    /// What Update Server or a restart is doing or said last ("Updating server…", a failure).
    public var serverMessage: String?
    /// Install Update (or Reinstall) and its progress; nil when it is not offered and nothing runs.
    public var install: InstallPresentation?

    public init(build: AppBuild, app: AppUpdateState, server: ServerUpdateStatus, serverMessage: String? = nil,
                install: InstallPresentation? = nil) {
        self.build = build; self.app = app; self.server = server; self.serverMessage = serverMessage; self.install = install
    }

    public static let gitHubButtonTitle = "View on GitHub"
    public static let retryButtonTitle = "Retry"
    public static let checkAgainButtonTitle = "Check Again"

    /// The build's own lines under the GitHub answer: a build with local changes says so, whatever GitHub answered.
    public var appDetails: [String] {
        guard build.dirty, let short = build.shortCommit else { return app.details }
        return ["This build has local changes on top of \(short), so it is not exactly what GitHub has."] + app.details
    }

    /// What the View on GitHub button opens: the comparison when there are updates, else the repository.
    public var gitHubURL: URL {
        if case .behind = app, let compare = build.compareWebURL { return compare }
        return build.repositoryURL
    }

    /// While progress shows ("…") the server's button waits.
    public var serverBusy: Bool { serverMessage?.hasSuffix("…") == true }
}

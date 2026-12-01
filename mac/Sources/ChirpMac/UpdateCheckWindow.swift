import AppKit
import ChirpCore
import ChirpUI

/// Check for Updates…: one unauthenticated request to GitHub's compare endpoint, made when the user opens the window or
/// presses Check Again/Retry and never otherwise, next to the server's state against this app (from `ServerWatch`).
/// Nothing is downloaded or installed; View on GitHub opens the browser.
@MainActor
final class UpdateCheckWindowController: NSObject, NSWindowDelegate {
    struct ServerState {
        var health: Health?
        var notice: ServerNotice?
        var message: String?
        var local: Bool
        var host: String
    }

    /// The server's current state, read at every redraw.
    var serverState: () -> ServerState = { ServerState(health: nil, notice: nil, message: nil, local: true, host: "") }
    /// Re-checks the server (health, then the notice) before the answer is shown.
    var refreshServer: () async -> Void = {}
    /// The button next to the server's line: Update Server, Restart server or Use Chirp’s managed server instead.
    var fixServer: () -> Void = {}

    private let build = AppBuild(infoDictionary: Bundle.main.infoDictionary)
    private let checker = AppUpdateChecker()
    private var app: AppUpdateState = .checking
    private var window: NSWindow?
    private var view: UpdateCheckView?
    private var task: Task<Void, Never>?

    func show() {
        if window == nil {
            let v = UpdateCheckView()
            v.gitHub.target = self; v.gitHub.action = #selector(openGitHub)
            v.again.target = self; v.again.action = #selector(checkAgain)
            v.serverFix.target = self; v.serverFix.action = #selector(fixPressed)
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: UpdateCheckView.width, height: 300)),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Check for Updates"; w.contentView = v; w.isReleasedWhenClosed = false; w.delegate = self; w.center()
            view = v; window = w
        }
        check()
        NSApp.activate(); window?.makeKeyAndOrderFront(nil)
    }

    /// The server's state changed (an update is running, health came back): redraw if the window is open.
    func serverChanged() {
        guard window?.isVisible == true else { return }
        render()
    }

    private func check() {
        task?.cancel()
        app = build.commit == nil ? .noCommit : .checking
        render()
        let build = build, checker = checker
        task = Task { [weak self] in
            let server = Task { await self?.refreshServer() }
            let result = await checker.check(build)
            await server.value
            guard !Task.isCancelled, let self else { return }
            self.app = result
            self.render()
        }
    }

    private var report: UpdateReport {
        let state = serverState()
        return UpdateReport(build: build, app: app, server: ServerUpdateStatus.make(health: state.health, notice: state.notice, local: state.local, host: state.host),
                            serverMessage: state.message)
    }

    private func render() {
        guard let view, let window else { return }
        view.apply(report)
        window.setContentSize(NSSize(width: UpdateCheckView.width, height: view.fittingHeight))
    }

    @objc private func openGitHub() { NSWorkspace.shared.open(report.gitHubURL) }
    @objc private func checkAgain() { check() }
    @objc private func fixPressed() { fixServer() }

    func windowWillClose(_ notification: Notification) { task?.cancel() }
}

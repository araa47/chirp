#if DEBUG
import AppKit
import ChirpUI
import ScreenCaptureKit
import SwiftUI

/// Exercise the real panel over synthetic desktop content, without starting the app delegate.
@MainActor
enum HUDDemo {
    private final class Backdrop: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class Page: NSView {
        let dark: Bool
        init(frame: NSRect, dark: Bool) {
            self.dark = dark
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirtyRect: NSRect) {
            (dark ? NSColor(white: 0.12, alpha: 1) : .white).setFill()
            bounds.fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                .foregroundColor: dark ? NSColor.white : .black
            ]
            let line = "Rehearsal notes    Review the draft before Friday.    Check the next section.    "
            for row in 0...Int(bounds.height / 17) {
                ((line + line) as NSString).draw(at: CGPoint(x: -CGFloat(row % 4) * 38, y: CGFloat(row) * 17),
                                               withAttributes: attributes)
            }
        }
    }

    static func run(directory: URL, video: Bool) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        ChirpDesign.current = .pond
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              let primary = NSScreen.screens.first else { throw CocoaError(.featureUnsupported) }
        let rect = CGRect(x: floor(screen.visibleFrame.midX - 310), y: screen.visibleFrame.minY + 8,
                          width: 620, height: 268)
        let region = "-R\(Int(rect.minX)),\(Int(primary.frame.maxY - rect.maxY)),\(Int(rect.width)),\(Int(rect.height))"
        let page = Backdrop(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        page.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        page.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        page.hidesOnDeactivate = false
        page.ignoresMouseEvents = true
        page.hasShadow = false
        page.animationBehavior = .none
        let hud = HUDController()
        defer { hud.retire(); page.orderOut(nil) }

        func capture(to url: URL, movie: Bool = false) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", region] + (movie ? ["-v", "-V2"] : []) + [url.path]
            try process.run()
            return process
        }
        // A background shell may lack desktop capture permission. ScreenCaptureKit also exposes
        // this process's own windows, which is all a synthetic demo needs.
        func shot(_ name: String) async throws {
            if #available(macOS 14.4, *), !CGPreflightScreenCaptureAccess() {
                let content = try await SCShareableContent.currentProcess
                let screenID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
                guard let display = content.displays.first(where: { $0.displayID == screenID }),
                      content.windows.contains(where: { $0.windowID == UInt32(page.windowNumber) }),
                      content.windows.count >= 2 else { throw CocoaError(.featureUnsupported) }
                let filter = SCContentFilter(display: display, including: content.windows)
                let config = SCStreamConfiguration()
                config.sourceRect = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
                                           width: rect.width, height: rect.height)
                config.width = Int(rect.width * screen.backingScaleFactor)
                config.height = Int(rect.height * screen.backingScaleFactor)
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                try png.write(to: directory.appendingPathComponent(name + ".png"))
                return
            }
            let process = try capture(to: directory.appendingPathComponent(name + ".png"))
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }

        let raw = "Bring the revised meeting notes to the rehearsal. " +
            "We should send the first draft on Monday and review the second draft on Friday."
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            page.contentView = Page(frame: CGRect(origin: .zero, size: rect.size), dark: dark)
            page.orderFrontRegardless()
            page.displayIfNeeded()
            let m = hud.model
            m.reset()
            m.status = HUDStatus.listening
            m.pulsePhase = 0.4
            m.levels = .demo(peak: 0.7)
            hud.show()
            try await Task.sleep(for: .milliseconds(40))
            m.stable = raw
            m.unstable = " Please bring a printed copy."
            try await Task.sleep(for: .milliseconds(260))
            let expected = NSHostingView(rootView: HUDView(model: m)).fittingSize
            guard let panel = app.windows.first(where: { $0.level == .statusBar && $0.isVisible }),
                  abs(panel.frame.height - expected.height) < 1, abs(panel.frame.width - expected.width) < 1 else {
                throw CocoaError(.validationMissingMandatoryProperty, userInfo: [
                    NSLocalizedDescriptionKey: "The first partial did not resize the panel to its measured size."
                ])
            }
            try await shot("busy-" + theme)
            // screencapture requires a fresh file. Keep the last complete movie until its replacement is ready.
            let recording = directory.appendingPathComponent(".hud-demo-\(UUID().uuidString).mov")
            let movie = video && dark && CGPreflightScreenCaptureAccess() ? try capture(to: recording, movie: true) : nil
            defer { if movie != nil { try? FileManager.default.removeItem(at: recording) } }
            for index in 1...8 {
                m.stable = String(repeating: "Review the next paragraph together. ", count: index)
                m.unstable = "Latest revision \(index)."
                try await Task.sleep(for: .milliseconds(90))
            }
            m.beginPolishing(raw: raw, style: "Notes")
            try await Task.sleep(for: .milliseconds(100))
            let clean = "Bring the meeting notes. Send the first draft Monday and review it Friday."
            m.startChangeHighlight(raw: raw, cleaned: clean)
            try await Task.sleep(for: .milliseconds(85))
            try await shot("cleanup-" + theme)
            m.settle(on: clean)
            try await Task.sleep(for: .milliseconds(65))
            try await shot("settled-" + theme)
            if let movie {
                await Task.detached { movie.waitUntilExit() }.value
                guard movie.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
                try Data(contentsOf: recording, options: .mappedIfSafe)
                    .write(to: directory.appendingPathComponent("fast-partials.mov"), options: .atomic)
            }
            hud.retire()
        }
    }
}
#endif

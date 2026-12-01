import AppKit
import ChirpCore
import ChirpUI
import Foundation

let arguments = CommandLine.arguments
#if DEBUG
if arguments.dropFirst().first == "--hud-demo" {
    guard arguments.count == 3 || (arguments.count == 4 && arguments[3] == "--video") else {
        print("usage: ChirpMac --hud-demo <directory> [--video]")
        exit(64)
    }
    do {
        try await HUDDemo.run(directory: URL(fileURLWithPath: arguments[2], isDirectory: true),
                              video: arguments.count == 4)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("HUD demo failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
if arguments.dropFirst().first == "--notes-home-demo" {
    guard arguments.count >= 3 else {
        print("usage: ChirpMac --notes-home-demo <directory> [--light|--dark]")
        exit(64)
    }
    do {
        try await NotesHomeDemo.run(directory: URL(fileURLWithPath: arguments[2], isDirectory: true),
                                    only: arguments.contains("--dark") ? true : arguments.contains("--light") ? false : nil)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Notes home demo failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
#endif
// The design is read once, before any UI or colour exists: the colour providers read it nonisolated (see ChirpDesign).
ChirpDesign.current = ChirpDesign.from(designV2: settings.designV2)
switch LaunchMode.parse(Array(arguments.dropFirst())) {
case .selftest:
    exit(await SelfTest.run(Array(arguments.dropFirst())))
case .notesSelftest:
    exit(await NotesSelfTest.run(Array(arguments.dropFirst())))
case .callSelftest:
    exit(await CallAudioSelfTest.run(Array(arguments.dropFirst())))
case .learnSelftest:
    exit(await LearnSelfTest.run(Array(arguments.dropFirst())))
case .renderSnapshots(let directory, let curated, let designV2):
    // The renderer draws the design the flag names, not the stored preference, so a dogfooder's PNGs match CI's.
    ChirpDesign.current = ChirpDesign.from(designV2: designV2)
    // Draws offscreen only: no delegate, no run loop, no onboarding, no permission or pasteboard access.
    do {
        let files = try await MainActor.run {
            // Load the bundle accent before constructing any scenario: native cells cache it on first use.
            _ = NSApplication.shared
            _ = NSColor(named: "AccentColor", bundle: .main)?.usingColorSpace(.sRGB)
            return try Snapshots.render(to: URL(fileURLWithPath: directory, isDirectory: true),
                                        scenarios: curated ? Snapshots.committedScenarios : nil)
        }
        print("Wrote \(files.count) PNGs to \(directory)")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("render failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
case .mediaGuard(let pid, let bundleID):
    exit(MediaPauseGuard.run(pid: pid, bundleID: bundleID))
case .usage(let code):
    // A CLI invocation never launches the UI (which onboards and asks for TCC grants).
    print(LaunchMode.usageText)
    exit(code)
case .app:
    break
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

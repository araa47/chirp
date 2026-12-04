import AppKit
import ChirpCore
import SwiftUI

/// #417 review renders (never part of the committed set): the HUD and the island while recording with the Rewrite chip
/// off and on, polishing in Rewrite, and History with a saved rewrite beside the original. Every text is made up.
/// `CHIRP_SNAPSHOT_REVIEW=417 ChirpMac --render-snapshots <dir>` renders only these.
@MainActor
extension Snapshots {
    private static let rewriteSaid = "okay so um the thing is we should probably move the launch to Friday because QA needs two more days and uh the docs aren't ready either"
    private static let rewriteText = "QA needs two more days, and the docs aren't ready. We should probably move the launch to Friday."

    public static var rewriteScenarios: [Scenario] {
        func recording(_ m: HUDModel, on: Bool) {
            m.status = HUDStatus.listening
            m.beginCapture()
            m.levels = .demo(peak: 0.7)
            m.pulsePhase = 0.4
            m.stable = "okay so the thing is we should probably move the launch to Friday"
            m.styleName = "Chat"
            m.rewriteOffered = true
            m.rewriteOn = on
        }
        let entry: DictationEntry = {
            var e = DictationEntry(id: UUID(uuidString: "00000000-0000-0000-0000-000000000417")!, date: historyNow.addingTimeInterval(-300),
                                   text: "Okay, so the thing is, we should probably move the launch to Friday because QA needs two more days, and the docs aren't ready either.",
                                   raw: rewriteSaid, bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", duration: 9.4, style: "chat")
            e.mode = .literal
            e.rewritten = rewriteText
            return e
        }()
        func history(_ name: String, _ configure: @escaping (HistoryModel) -> Void) -> Scenario {
            Scenario(name: "rewrite-history-\(name)", window: {
                let model = HistoryModel()
                model.now = { historyNow }
                model.calendar = utcCalendar
                model.icon = { demoIcon($0) }
                model.show([entry] + demoHistory())
                model.selection = entry.id
                model.canRewrite = true
                configure(model)
                return historyWindow(model)
            })
        }
        return [
            hud("rewrite-off") { recording($0, on: false) },
            hud("rewrite-on") { recording($0, on: true) },
            hud("rewrite-polishing") { $0.beginPolishing(raw: rewriteSaid, style: "Rewrite"); $0.shimmerPhase = 0.45 },
            island("rewrite-off") { recording($0, on: false) },
            island("rewrite-on") { recording($0, on: true) },
            island("rewrite-listening", mode: .floating) { m in recording(m, on: true); m.stable = "" },
            history("saved") { _ in },
            history("running") { $0.rewriting = [entry.id] },
        ]
    }
}

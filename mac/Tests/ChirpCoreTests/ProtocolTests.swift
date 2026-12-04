import Foundation
import Testing
@testable import ChirpCore

@Suite struct ProtocolTests {
    @Test func decodesReady() throws {
        let m = try ServerMessage.decode(Data(#"{"type":"ready","session":"abc","engine":"parakeet","debug_retention":true}"#.utf8))
        #expect(m == .ready(session: "abc", engine: "parakeet", debugRetention: true))
    }

    @Test func decodesPartial() throws {
        let m = try ServerMessage.decode(Data(#"{"type":"partial","seq":3,"text":"hello wor","stable":"hello"}"#.utf8))
        #expect(m == .partial(seq: 3, text: "hello wor", stable: "hello"))
    }

    @Test func decodesFinalWithTimingsAndCorrection() throws {
        let json = #"{"type":"final","text":"Hello, world.","raw":"hello world","corrected":true,"correction_error":null,"timings_ms":{"audio":1200,"first_partial":180,"finalize":95,"correction":400}}"#
        guard case .final(let f) = try ServerMessage.decode(Data(json.utf8)) else { Issue.record("not final"); return }
        #expect(f.text == "Hello, world.")
        #expect(f.raw == "hello world")
        #expect(f.canUseRaw)
        #expect(f.timings?.firstPartial == 180)
        #expect(f.timings?.finalize == 95)
    }

    @Test func finalWithoutRawDefaultsToText() throws {
        guard case .final(let f) = try ServerMessage.decode(Data(#"{"type":"final","text":"hi"}"#.utf8)) else { Issue.record("not final"); return }
        #expect(f.raw == "hi")
        #expect(!f.corrected)
        #expect(!f.canUseRaw)
    }

    @Test func decodesErrorAndUnknown() throws {
        #expect(try ServerMessage.decode(Data(#"{"type":"error","code":"busy","message":"Busy"}"#.utf8)) == .error(code: "busy", message: "Busy"))
        #expect(try ServerMessage.decode(Data(#"{"type":"future_thing","x":1}"#.utf8)) == .unknown(type: "future_thing"))
    }

    @Test func startMessageMatchesSpec() throws {
        let s = ClientMessage.start(StartOptions(client: "mac", correction: true))
        let o = try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
        #expect(o["type"] as? String == "start")
        #expect(o["sample_rate"] as? Int == 16000)
        #expect(o["encoding"] as? String == "pcm_s16le")
        #expect(o["client"] as? String == "mac")
        #expect(o["correction"] as? Bool == true)
        #expect(o["cleanup_mode"] == nil)
        #expect(ClientMessage.stop == #"{"type":"stop"}"#)
        #expect(ClientMessage.stop(context: nil) == ClientMessage.stop)
        #expect(ClientMessage.cancel == #"{"type":"cancel"}"#)
    }

    @Test(arguments: [CleanupMode.auto, .literal, .organize])
    func cleanupModesOnStartAndStop(_ mode: CleanupMode) throws {
        let start = ClientMessage.start(StartOptions(cleanupMode: mode))
        let fields = try #require(JSONSerialization.jsonObject(with: Data(start.utf8)) as? [String: Any])
        #expect(fields["cleanup_mode"] as? String == mode.rawValue)
        let stop = ClientMessage.stop(context: "previous segment", cleanupMode: mode, correction: false)
        #expect(stop == #"{"cleanup_mode":"\#(mode.rawValue)","context":"previous segment","correction":false,"type":"stop"}"#)
    }

    @Test func finalCleanupModeIsOptionalAndLenient() throws {
        for (wire, expected) in [(#""organize""#, CleanupMode.organize), (#""future""#, nil), ("123", nil)] {
            let frame = #"{"type":"final","text":"I checked the log.","cleanup_mode":\#(wire)}"#
            guard case .final(let result) = try ServerMessage.decode(Data(frame.utf8)) else {
                Issue.record("Expected final")
                continue
            }
            #expect(result.cleanupMode == expected)
        }
    }

    @Test func splitsPartialAtStablePrefix() {
        #expect(splitPartial(text: "hello wor", stable: "hello").unstable == " wor")
        #expect(splitPartial(text: "hello wor", stable: "hello").stable == "hello")
        // A stable string that is not a prefix of the text is ignored rather than trusted.
        #expect(splitPartial(text: "other", stable: "hello") == ("", "other"))
        #expect(splitPartial(text: "abc", stable: "") == ("", "abc"))
    }

    @Test func streamURLKeepsBasePathAndSwitchesScheme() {
        #expect(ServerConfig(baseURL: URL(string: "http://127.0.0.1:7821")!).streamURL.absoluteString == "ws://127.0.0.1:7821/v1/stream")
        #expect(ServerConfig(baseURL: URL(string: "https://mainframe.x.ts.net/chirp")!).streamURL.absoluteString == "wss://mainframe.x.ts.net/chirp/v1/stream")
        #expect(ServerConfig(baseURL: URL(string: "https://mainframe.x.ts.net/chirp/")!).healthURL.absoluteString == "https://mainframe.x.ts.net/chirp/v1/health")
    }

    @Test func readsTokenFromFileAndTrims() throws {
        let path = NSTemporaryDirectory() + "chirp-test-token-\(UUID().uuidString)"
        try "  secret-value\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(ServerConfig.readToken(path: path) == "secret-value")
        #expect(ServerConfig.readToken(path: path + ".missing") == nil)
        let r = ServerConfig(token: "t").authorized(URLRequest(url: URL(string: "http://x")!))
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer t")
    }
}

struct OperationDeadlineTests {
    private func health(_ fields: String) throws -> Health {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Health.self, from: Data((#"{"ok":true"# + fields + "}").utf8))
    }

    @Test func advertisedCPUAndOverrideBudgetsIncludeBoundedTransportMargin() throws {
        let h = try health(
            #"""
            , "dictation_organize":true,"operation_deadlines":{
                "dictation":30,"dictation_organize":120,"notes_correction":45,"notes_structure":90,
                "notes_reorganize":120,"notes_edit":180.25,"future":1
            }
            """#
        )
        #expect(h.operationTimeout(.dictation, fallback: 12) == 35)
        #expect(h.dictationOrganize == true)
        #expect(h.operationTimeout(.dictationOrganize, fallback: 50) == 125)
        #expect(h.operationTimeout(.notesCorrection, fallback: 25) == 50)
        #expect(h.operationTimeout(.notesStructure, fallback: 35) == 95)
        #expect(h.operationTimeout(.notesReorganize, fallback: 50) == 125)
        #expect(h.operationTimeout(.notesEdit, fallback: 50) == 185.25)
    }

    @Test(arguments: ["", #", "operation_deadlines":null"#, #", "operation_deadlines":[]"#,
                      #", "operation_deadlines":{"dictation":0,"notes_structure":-1,"notes_reorganize":"120","notes_edit":true}"#])
    func oldOrInvalidServerUsesLegacyTimeouts(_ fields: String) throws {
        let h = try health(fields)
        #expect(h.operationTimeout(.dictation, fallback: 12) == 12)
        #expect(h.dictationOrganize == nil)
        #expect(h.operationTimeout(.dictationOrganize, fallback: 50) == 50)
        #expect(h.operationTimeout(.notesCorrection, fallback: 25) == 25)
        #expect(h.operationTimeout(.notesStructure, fallback: 35) == 35)
        #expect(h.operationTimeout(.notesReorganize, fallback: 50) == 50)
        #expect(h.operationTimeout(.notesEdit, fallback: 50) == 50)
    }

    @Test func partialAdvertisementFallsBackIndependently() throws {
        let h = try health(#", "operation_deadlines":{"dictation":"bad","notes_structure":135,"notes_edit":1e100}"#)
        #expect(h.operationTimeout(.dictation, fallback: 12) == 12)
        #expect(h.operationTimeout(.notesStructure, fallback: 35) == 140)
        #expect(h.operationTimeout(.notesEdit, fallback: 50) == 50)
    }
}

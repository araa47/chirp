import Foundation
import Testing
import ChirpCore
@testable import ChirpIOSCore

@Suite("Keyboard-owned microphone lifecycle")
@MainActor
struct KeyboardDictationStreamTests {
    final class Socket: StreamTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [URLSessionWebSocketTask.Message] = []
        private let input: AsyncStream<URLSessionWebSocketTask.Message>
        private let output: AsyncStream<URLSessionWebSocketTask.Message>.Continuation
        private var iterator: AsyncStream<URLSessionWebSocketTask.Message>.Iterator
        init() {
            let pair = AsyncStream<URLSessionWebSocketTask.Message>.makeStream()
            input = pair.stream; output = pair.continuation; iterator = pair.stream.makeAsyncIterator()
        }
        func resume() {}
        func send(_ message: URLSessionWebSocketTask.Message) async throws { lock.withLock { sent.append(message) } }
        func receive() async throws -> URLSessionWebSocketTask.Message {
            if let message = await iterator.next() { return message }
            throw URLError(.networkConnectionLost)
        }
        func cancel(with code: URLSessionWebSocketTask.CloseCode) { output.finish() }
        func push(_ text: String) { output.yield(.string(text)) }
        var messages: [URLSessionWebSocketTask.Message] { lock.withLock { sent } }
    }
    final class RewriteHTTP: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var input = request.httpBody
            if input == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0, data.count + count <= 512 * 1024 else { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                input = data
            }
            guard let url = request.url, let input,
                  let payload = try? JSONDecoder().decode([String: String].self, from: input), let raw = payload["raw"],
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]),
                  let data = try? JSONSerialization.data(withJSONObject: ["raw": raw, "text": raw, "corrected": false]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    @MainActor final class Fixture {
        var sockets: [Socket] = []
        var starts = 0, releases = 0
        var results: [BridgeResult] = []
        var learned: LearnedPayload?
        var http = SafeHTTPSession.make()
        lazy var stream: KeyboardDictationStream = {
            let value = KeyboardDictationStream(config: ServerConfig(baseURL: URL(string: "https://synthetic.test.ts.net")!, token: "test"),
                options: StartOptions(client: "ios", correction: false, learned: learned), preferences: IOSPreferences(),
                http: http,
                rewriteAllowed: true, supportsRewrite: true,
                makeStream: { [unowned self] _, options, _ in
                    let socket = Socket(); sockets.append(socket)
                    return StreamSession(transport: socket, options: options)
                })
            value.startCapture = { [unowned self, weak value] in starts += 1; value?.startedCapture() }
            value.releaseCapture = { [unowned self] in releases += 1 }
            value.onResult = { [unowned self] in results.append($0) }
            return value
        }()
        func ready(_ index: Int = 0) { sockets[index].push(#"{"type":"ready","session":"test","debug_retention":false}"#) }
    }
    func eventually(_ check: () -> Bool) async throws {
        for _ in 0..<200 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(check())
    }
    @Test func stopBeforeReadyNeverOpensMicAndStillSendsStop() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        f.stream.stop()
        #expect(f.releases > 0 && f.starts == 0)
        f.ready()
        try await eventually { f.sockets[0].messages.contains { if case .string(let s) = $0 { s == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: false) } else { false } } }
        #expect(f.starts == 0)
    }
    @Test func stopReleasesBeforeFinalAndPCMPrecedesStop() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        f.stream.samples([Float](repeating: 0.25, count: 450))
        f.stream.stop()
        #expect(f.releases > 0 && f.stream.active && f.stream.state.phase == .correcting)
        try await eventually { f.sockets[0].messages.count >= 4 }
        let messages = f.sockets[0].messages
        #expect(messages.compactMap { if case .data(let d) = $0 { d.count } else { nil } } == [640, 640])
        if case .string(let last) = messages.last { #expect(last == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: false)) }
        f.sockets[0].push(#"{"type":"final","text":"Hello.","raw":"hello","corrected":true}"#)
        try await eventually { !f.stream.active }
        #expect(f.results.last?.text == "Hello.")
        let count = f.sockets[0].messages.count
        f.stream.samples([0.5, 0.5]); f.stream.startedCapture()
        #expect(f.sockets[0].messages.count == count)
    }
    @Test func rewriteSelectedBeforeOpenIsSentOnStartAndStop() async throws {
        let f = Fixture()
        #expect(f.stream.selectCleanupMode(.organize))
        f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        f.stream.stop()
        try await eventually { f.sockets[0].messages.count >= 2 }
        let strings = f.sockets[0].messages.compactMap { if case .string(let value) = $0 { value } else { nil } }
        let first = try #require(strings.first)
        let start = try #require(try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
        #expect(start["cleanup_mode"] as? String == "organize" && start["correction"] as? Bool == true)
        #expect(strings.last == ClientMessage.stop(context: nil, cleanupMode: .organize, correction: true))
    }
    @Test func rewriteChangedDuringRecordingAndBeforeReadyUsesFinalChoice() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        #expect(f.stream.state.cleanupMode == .literal)
        #expect(f.stream.selectCleanupMode(.organize))
        f.stream.stop(); f.ready()
        try await eventually { f.sockets[0].messages.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .organize, correction: true) } else { false } } }
        #expect(!f.stream.selectCleanupMode(.literal), "A stopped recording keeps its final choice")
        let next = Fixture(); next.stream.open(); defer { next.stream.cancel() }
        #expect(next.stream.state.cleanupMode == .literal, "Rewrite never becomes the next recording's default")
        #expect(next.stream.selectCleanupMode(.organize) && next.stream.selectCleanupMode(.literal))
        next.stream.stop(); next.ready()
        try await eventually { next.sockets[0].messages.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: false) } else { false } } }
    }
    @Test func cancellationFencesLateReadyAndResults() async throws {
        let f = Fixture(); f.stream.open(); f.stream.cancel()
        f.ready(); f.sockets[0].push(#"{"type":"final","text":"late"}"#)
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.starts == 0 && f.results.isEmpty && f.releases > 0)
    }
    @Test func socketFailureReleasesAndKeepsOnlyHeardText() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        f.sockets[0].push(#"{"type":"partial","seq":1,"text":"heard","stable":""}"#)
        try await eventually { f.results.last?.text == "heard" }
        f.sockets[0].cancel(with: .goingAway)
        try await eventually { !f.stream.active }
        #expect(f.releases > 0 && f.results.last?.kept == true && f.results.last?.text == "heard")
    }
    @Test func invalidAudioStopsCaptureInsteadOfKeepingAnOpenMic() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        f.stream.samples([.nan])
        #expect(!f.stream.active && f.releases > 0)
    }

    @Test func aFailedSingleRewriteKeepsReturnedTextAndReportsFailure() async throws {
        let f = Fixture()
        #expect(f.stream.selectCleanupMode(.organize))
        f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        f.stream.stop()
        f.sockets[0].push(#"{"type":"final","text":"Kept these words.","raw":"kept these words","corrected":false,"correction_error":"timeout"}"#)
        try await eventually { !f.stream.active }
        #expect(f.stream.transcript == "Kept these words." && f.stream.rawTranscript == "kept these words")
        #expect(f.stream.state.errorCode != nil)
    }
    @Test func wholeRecordingRewritePreservesEligibleLearnedTermsAndRaw() async throws {
        let f = Fixture()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RewriteHTTP.self]
        f.http = URLSession(configuration: configuration)
        defer { f.http.invalidateAndCancel(); f.stream.cancel() }
        f.learned = LearnedPayload(terms: [.init(term: "GitHub", heard: ["get hub"])])
        #expect(f.stream.selectCleanupMode(.organize))
        f.stream.open(); f.ready(); try await eventually { f.starts == 1 }
        for _ in 0..<180 {
            f.stream.samples([Float](repeating: 0.1, count: 8000))
            try await Task.sleep(for: .milliseconds(2))
        }
        try await eventually { f.sockets.count == 2 }
        f.ready(1); f.stream.stop()
        f.sockets[0].push(#"{"type":"final","text":"open GitHub","raw":"open get hub","corrected":false}"#)
        f.sockets[1].push(#"{"type":"final","text":"later","raw":"later","corrected":false}"#)
        try await eventually { !f.stream.active }
        #expect(f.stream.state.errorCode == nil, "The aggregate Rewrite endpoint must succeed rather than returning fallback raw")
        #expect(f.stream.transcript == "open GitHub later")
        #expect(f.stream.rawTranscript == "open get hub later")
        #expect(f.results.filter { $0.kind == .final }.map(\.text) == ["open GitHub later"])
    }
    @Test func aRolledSegmentNeverCommitsRewriteBeforeTheFinalChoice() async throws {
        let f = Fixture()
        #expect(f.stream.selectCleanupMode(.organize))
        f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        for _ in 0..<180 {
            f.stream.samples([Float](repeating: 0.1, count: 8000))
            try await Task.sleep(for: .milliseconds(2))
        }
        try await eventually { f.sockets.count == 2 }
        try await eventually { f.sockets[0].messages.contains { if case .string(let value) = $0 { value == ClientMessage.stop(context: nil, cleanupMode: .literal, correction: false) } else { false } } }
        #expect(f.stream.selectCleanupMode(.literal))
        f.sockets[0].push(#"{"type":"final","text":"first words","raw":"first words","corrected":false}"#)
        f.ready(1); f.stream.stop()
        f.sockets[1].push(#"{"type":"final","text":"last words","raw":"last words","corrected":false}"#)
        try await eventually { !f.stream.active }
        #expect(f.stream.transcript == "first words last words")
        #expect(f.results.filter { $0.kind == .final }.map(\.text) == ["first words last words"])
    }
    @Test func longDictationRollsWithoutClosingMicAndLandsInOrder() async throws {
        let f = Fixture(); f.stream.open(); defer { f.stream.cancel() }
        f.ready(); try await eventually { f.starts == 1 }
        for _ in 0..<180 {
            f.stream.samples([Float](repeating: 0.1, count: 8000))
            // Let the synthetic transport drain the same bounded queue as the real socket.
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(f.sockets.count == 2 && f.releases == 0)
        f.ready(1)
        f.stream.stop()
        f.sockets[1].push(#"{"type":"final","text":"Second.","raw":"second"}"#)
        f.sockets[0].push(#"{"type":"final","text":"First.","raw":"first"}"#)
        try await eventually { !f.stream.active }
        let finals = f.results.filter { $0.kind == .final }
        #expect(finals.map(\.text) == ["First. Second."])
        #expect(finals.map(\.segment) == [0])
        #expect(f.stream.transcript == "First. Second." && f.releases > 0)
    }
}

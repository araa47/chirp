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
    @MainActor final class Fixture {
        var sockets: [Socket] = []
        var starts = 0, releases = 0
        var results: [BridgeResult] = []
        lazy var stream: KeyboardDictationStream = {
            let value = KeyboardDictationStream(config: ServerConfig(baseURL: URL(string: "https://synthetic.test.ts.net")!, token: "test"),
                options: StartOptions(client: "ios", correction: false), preferences: IOSPreferences(),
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
        try await eventually { f.sockets[0].messages.contains { if case .string(let s) = $0 { s == ClientMessage.stop } else { false } } }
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
        if case .string(let last) = messages.last { #expect(last == ClientMessage.stop) }
        f.sockets[0].push(#"{"type":"final","text":"Hello.","raw":"hello","corrected":true}"#)
        try await eventually { !f.stream.active }
        #expect(f.results.last?.text == "Hello.")
        let count = f.sockets[0].messages.count
        f.stream.samples([0.5, 0.5]); f.stream.startedCapture()
        #expect(f.sockets[0].messages.count == count)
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
        #expect(finals.map(\.text) == ["First.", " Second."])
        #expect(finals.map(\.segment) == [0, 1])
        #expect(f.stream.transcript == "First. Second." && f.releases > 0)
    }
}

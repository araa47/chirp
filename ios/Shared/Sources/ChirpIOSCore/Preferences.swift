import Foundation
import ChirpCore

public enum SessionDuration: String, Codable, Sendable, CaseIterable {
    case fiveMinutes, fifteenMinutes, oneHour, never
    public var seconds: TimeInterval? {
        switch self { case .fiveMinutes: 300; case .fifteenMinutes: 900; case .oneHour: 3600; case .never: nil }
    }
}
/// A recording rewrites only after an explicit choice. Old Auto preferences become Transcribe.
public enum DictationMode: String, Codable, Sendable, CaseIterable {
    case literal, organize
    public var label: String { self == .organize ? "Rewrite" : "Transcribe" }
    public var wire: CleanupMode { self == .organize ? .organize : .literal }
    public var toggled: Self { self == .organize ? .literal : .organize }
}
public struct IOSPreferences: Codable, Sendable, Equatable {
    public var correction = true
    public var styleID = "default"
    public var prompts: [String: String] = [:]
    public var sessionDuration: SessionDuration = .fiveMinutes
    public var privacyMode = false
    /// Consent is bound to the disclosed destination. Nil means no external consent.
    public var consentHost: String?
    /// Legacy preference retained for decoding. Spoken phrases always remain words.
    public var spokenCommands: Bool?
    /// Chirp Keyboard presses Return after a dictation: nil/"off", "actionKeys" or "always" (KeyboardPolicy
    /// `AutoEnterMode`). Optional so older preference files still decode.
    public var autoEnter: String?
    /// The hardware-keyboard dictation shortcut in the app; nil is Right ⌥ held to talk (`HardwareShortcut.resolve`).
    public var hardwareShortcut: HardwareShortcut?
    /// Learn from my edits (#271 A2-5): nil is on, as on the Mac and Android. It only acts while dictation history
    /// is on and no private session is (`IOSLearnedStore`). Optional so older preference files still decode.
    public var learnFromEdits: Bool?
    /// Stop dictation "When I pause" (#271 A2-14); nil/false is "When I tap". Optional so older files still decode.
    public var stopOnPause: Bool?
    /// The pause that stops it, one of `AutoStopDetector.silenceChoices`; nil is the default (2 s).
    public var pauseSeconds: Double?
    /// "Keep listening until I stop" (#381): only Stop, Cancel or leaving the keyboard or app ends a dictation. It
    /// overrides "When I pause" and lifts the 10-minute ceiling. Off by default, and when absent from an older file.
    public var continuousListening = false
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case correction, styleID, prompts, sessionDuration, privacyMode, consentHost, spokenCommands, autoEnter, hardwareShortcut, learnFromEdits, stopOnPause, pauseSeconds
        case continuousListening
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        correction = try values.decodeIfPresent(Bool.self, forKey: .correction) ?? true
        styleID = try values.decodeIfPresent(String.self, forKey: .styleID) ?? "default"
        prompts = try values.decodeIfPresent([String: String].self, forKey: .prompts) ?? [:]
        sessionDuration = try values.decodeIfPresent(SessionDuration.self, forKey: .sessionDuration) ?? .fiveMinutes
        privacyMode = try values.decodeIfPresent(Bool.self, forKey: .privacyMode) ?? false
        consentHost = try values.decodeIfPresent(String.self, forKey: .consentHost)
        spokenCommands = try values.decodeIfPresent(Bool.self, forKey: .spokenCommands)
        autoEnter = try values.decodeIfPresent(String.self, forKey: .autoEnter)
        hardwareShortcut = try values.decodeIfPresent(HardwareShortcut.self, forKey: .hardwareShortcut)
        learnFromEdits = try values.decodeIfPresent(Bool.self, forKey: .learnFromEdits)
        stopOnPause = try values.decodeIfPresent(Bool.self, forKey: .stopOnPause)
        pauseSeconds = try values.decodeIfPresent(Double.self, forKey: .pauseSeconds)
        continuousListening = try values.decodeIfPresent(Bool.self, forKey: .continuousListening) ?? false
    }
    public var learning: Bool { learnFromEdits != false }
    /// The pause length offered nearest to the stored one.
    public var pauseLength: TimeInterval {
        guard let pauseSeconds, pauseSeconds.isFinite else { return AutoStopDetector.defaultSilence }
        return AutoStopDetector.silenceChoices.min { abs($0 - pauseSeconds) < abs($1 - pauseSeconds) } ?? AutoStopDetector.defaultSilence
    }
    /// The silence that ends a dictation, nil when only Stop does (always with "Keep listening until I stop").
    public var autoStopSilence: TimeInterval? { stopOnPause == true && !continuousListening ? pauseLength : nil }
    public func permitsCorrection(health: Health) -> Bool {
        guard correction, health.correctionAvailable else { return false }
        if health.correctionLeavesMachine == false { return true }
        guard health.correctionLeavesMachine == true, let host = health.correctionHost, !host.isEmpty else { return false }
        return consentHost == host
    }
}
/// Preferences only. No API accepts transcript text, bearer tokens or audio. Never writes UserDefaults.
public final class PreferenceStore: Sendable {
    private let files: ProtectedFiles
    public init(root: URL) throws { files = try ProtectedFiles(root: root.appendingPathComponent("preferences", isDirectory: true)) }
    public func load() throws -> IOSPreferences {
        try files.transaction { try files.load(IOSPreferences.self, "preferences.json", max: 65_536) ?? IOSPreferences() }
    }
    public func save(_ preferences: IOSPreferences) throws {
        var clean = preferences
        guard clean.styleID.utf8.count <= 128, clean.prompts.count <= 32 else { throw CoreError.oversized }
        clean.prompts = clean.prompts.mapValues { CorrectionProfile.clampPrompt($0) }
        try files.transaction { try files.save(clean, "preferences.json", max: 65_536) }
    }
}

public enum DiagnosticCode: String, Codable, Sendable, CaseIterable {
    case auth, busy, tooLong, badAudio, badRequest, engine, unreachable, timeout, permission, interrupted, storage, unknown
    case offline, notFound, secure
    public static func server(_ value: String) -> Self {
        switch value { case "auth": .auth; case "busy": .busy; case "too_long": .tooLong
        case "bad_audio": .badAudio; case "bad_request": .badRequest; case "engine": .engine; default: .unknown }
    }
}
public enum SessionPhase: String, Codable, Sendable, CaseIterable {
    case idle, armed, connecting, listening, correcting, finished, failed
}
/// Export schema intentionally has no arbitrary strings or dictionaries, and accepts no Error/exception messages.
public struct DiagnosticEvent: Codable, Sendable, Equatable {
    public var phase: SessionPhase
    public var code: DiagnosticCode?
    public var durationMilliseconds: Int
    public var count: Int
    public init(phase: SessionPhase, code: DiagnosticCode? = nil, durationMilliseconds: Int = 0, count: Int = 0) {
        self.phase = phase; self.code = code
        self.durationMilliseconds = min(max(0, durationMilliseconds), 86_400_000)
        self.count = min(max(0, count), 1_000_000)
    }
}
public enum DiagnosticExport {
    public static func data(events: [DiagnosticEvent]) throws -> Data { try JSONEncoder().encode(Array(events.suffix(200))) }
}

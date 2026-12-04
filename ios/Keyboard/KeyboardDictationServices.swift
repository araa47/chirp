import Foundation
import ChirpCore
import ChirpIOSCore

/// Uses exactly the containing app's paired Mac, TLS/redirect policy, correction consent and history settings.
/// Credentials stay native; they are never injected into WebKit.
@MainActor
final class KeyboardDictationServices {
    let pairing: PairingStore
    let preferences: PreferenceStore
    let history: HistoryStore
    let learned: IOSLearnedStore
    let http = SafeHTTPSession.make()

    init() throws {
        let shared = SharedConfiguration(bundle: .main)
        let root = try shared.containerURL()
        let secrets = KeychainSecretStore(accessGroup: shared.keychainAccessGroup)
        pairing = try PairingStore(root: root, secrets: secrets)
        preferences = try PreferenceStore(root: root)
        history = try HistoryStore(root: root, secrets: secrets)
        learned = try IOSLearnedStore(root: root, secrets: secrets)
    }

    func make(generation: UUID, utterance: UUID) async throws -> KeyboardDictationStream {
        guard let config = try pairing.load() else { throw CoreError.unavailable }
        let health = try await config.fetchHealth(session: http)
        guard health.ok, health.engine != nil, health.ready == true else { throw CoreError.unavailable }
        try Task.checkCancellation()
        let prefs = try preferences.load()
        var options = StartOptions(client: "ios", correction: prefs.permitsCorrection(health: health),
                                   correctionProfile: prefs.styleID, wordTimings: true)
        options.cleanupMode = .literal
        if let prompt = prefs.prompts[prefs.styleID] { options.correctionPrompt = CorrectionProfile.clampPrompt(prompt) }
        if !prefs.privacyMode { options.learned = try learned.payload() }
        return KeyboardDictationStream(config: config, options: options, preferences: prefs,
                                       generation: generation, utteranceID: utterance, http: http,
                                       rewriteAllowed: health.correctionAvailable && (health.correctionLeavesMachine == false ||
                                           (health.correctionLeavesMachine == true && health.correctionHost != nil && prefs.consentHost == health.correctionHost)),
                                       supportsRewrite: health.dictationOrganize == true,
                                       rewriteTimeout: health.operationTimeout(.dictationOrganize, fallback: 50))
    }
}

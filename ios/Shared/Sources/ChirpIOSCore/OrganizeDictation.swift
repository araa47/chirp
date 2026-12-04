import Foundation
import ChirpCore

/// Reuses the paired computer's clean-up on saved raw text. Raw remains unchanged after every pass.
public enum OrganizeDictation {
    public enum Failure: Error { case unavailable, invalidResponse, cleanup }

    public static func validate(_ result: DictationOrganizeResponse, raw: String) throws -> DictationOrganizeResponse {
        guard result.correctionError == nil else { throw Failure.cleanup }
        guard result.raw == raw, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result.text.utf8.count <= 65_536 else { throw Failure.invalidResponse }
        return result
    }
    public static func run(config: ServerConfig, raw: String, timeout: TimeInterval, session: URLSession) async throws -> DictationOrganizeResponse {
        let result = try await config.organizeDictation(raw: raw, session: session, timeout: timeout)
        try Task.checkCancellation()
        return try validate(result, raw: raw)
    }
}

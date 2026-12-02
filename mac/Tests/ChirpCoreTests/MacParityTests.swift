import AppKit
import ChirpCore
import Testing
@testable import ChirpUI

@MainActor
@Suite struct MacParityTests {
    @Test func speakerPaletteMatchesTheSharedPondEightPairs() {
        // Pin the same table as ios/Shared/Sources/ChirpIOSCore/Speakers.swift (and Android SpeakerColors).
        // Slots 1–7: camel, oxblood, olive, cobalt, blush, sage, stone. Slot 8 is neutral (inkMuted), not saffron.
        let pairs: [(UInt32, UInt32)] = [
            (0xA46F3C, 0xD3A271), (0x7C1D2B, 0xE0697A), (0x5A6230, 0xB1BA74), (0x2446CF, 0x7D95FF),
            (0xD99A8A, 0xF0BFB1), (0x7F9B78, 0xA9C3A2), (0x8B8478, 0xB8B0A3), (0x646462, 0x9B9B98)
        ]
        #expect(SpeakerPalette.light.count == 8 && SpeakerPalette.dark.count == 8)
        for (i, pair) in pairs.enumerated() {
            for (actual, hex) in [(SpeakerPalette.light[i], pair.0), (SpeakerPalette.dark[i], pair.1)] {
                let expected = ChirpColor.hex(hex)
                #expect(actual.r == expected.r && actual.g == expected.g && actual.b == expected.b)
            }
        }
        #expect(SpeakerPalette.tint.light == 0.12 && SpeakerPalette.tint.dark == 0.18)
    }

    @Test func serverCopyFollowsTheConfiguredAddress() {
        #expect(VoiceProfilesText.unsupported(local: true) == "Update Chirp on this Mac to save voices")
        #expect(VoiceProfilesText.unsupported(local: false) == "Update your Chirp server to save voices")
        #expect(VoiceText.consentDetail("Maya", local: true).contains("stay on this Mac"))
        #expect(VoiceText.consentDetail("Maya", local: false).contains("stay on your Chirp server"))
        #expect(VoiceProfilesText.forgetDetail("Maya", local: false) == "Removes Maya’s voice from your Chirp server for every device. Names in existing notes stay. This can’t be undone.")
        let health = Health(ok: true, engine: "test", ready: true, correction: "available")
        #expect(SettingsForm.cleanupDetail(health: health, local: false).text.hasPrefix("Runs on your Chirp server:"))
    }
}

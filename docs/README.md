# Chirp documentation

Index of everything under `docs/`. Start with the architecture doc; everything else branches from it.

| Document | What it holds |
|---|---|
| [architecture.md](architecture.md) | The v1 shape: components, frozen wire protocol, privacy and retention rules, permissions, measurement plan, reuse decisions |
| [bench.md](bench.md) | Measured results on the M5 Pro: engines, finalization modes, cleanup models and profiles, prewarm/keep_loaded memory and latency |
| [privacy.md](privacy.md) | Privacy & security summary across all clients (moved from the top-level README), with links to each component's detailed rules |
| [windows.md](windows.md) | Chirp on Windows: server install, Task Scheduler service, phone pairing, desktop app, acceptance checklist |
| [linux.md](linux.md) | Chirp on Linux: server install, XDG paths, GGUF clean-up, systemd user service, phone pairing |
| [copy.md](copy.md) | Copy glossary: the canonical user-facing terms and destructive-dialog wording shared by Mac, iPhone/iPad, Android and desktop |
| [TESTING.md](TESTING.md) | How Chirp is tested: automated checks, operator acceptance steps, privacy checks |
| [android-input-options.md](android-input-options.md) | Research record: Android input paths considered (voice IME, RecognitionService, accessibility overlay) and what ships |
| [android-keyboard-validation.md](android-keyboard-validation.md) | Chirp Keyboard 0.3.0 validation record |
| [research/android-phone-fallback.md](research/android-phone-fallback.md) | Opt-in phone recogniser when the Mac is unavailable (#41), and a sherpa-onnx bundled-model evaluation |
| [research/android-ux.md](research/android-ux.md) | Android UX audit, modern references and the then-target app structure (Home · Notes · History · Settings), split into issues #68–#72; the shipped shell is Notes · History · Settings (spec #151) |
| [milestones/](milestones/README.md) | M1 server, M2 macOS client, M3 Android IME, M4 integration, M5 iOS — specs and worker rules |
| [review/ios-foundation.md](review/ios-foundation.md) | iOS foundation evidence: portable ChirpCore + shared package, macOS-CLT test results, pending Xcode/device gates |
| [review/ios-keyboard.md](review/ios-keyboard.md) | iOS keyboard, intents and Live Activity evidence: insertion-safety tests, fake-host validation, pending simulator/runtime acceptance |
| [review/ios-app.md](review/ios-app.md) | iPhone/iPad app and generated project: source/compiler checks, unexecuted simulator tests and operator acceptance |
| [review/ios-integration.md](review/ios-integration.md) | Integrated branch handoff, final CLT test evidence and remaining Xcode/signing/device gates |
| [review/round2.md](review/round2.md) | Independent review, round 2 (findings and evidence) |
| [review/word-waveform.md](review/word-waveform.md) | Design notes for the Mac word-waveform HUD overlay: shipped variant, rejected alternatives, protocol and latency benchmarks |
| [screenshots/](screenshots/) | Only the UI captures a doc, the website or a test needs: [mac](screenshots/mac/), [android](screenshots/android/) ([README](screenshots/android/README.md)), [ios](screenshots/ios/) ([README](screenshots/ios/README.md)), [desktop](screenshots/desktop/). Screenshots taken while working on a change are PR evidence and are not committed |
| [bench-data/](bench-data/) | Committed numeric benchmark results (no audio or transcripts) |
| [assets/](assets/) | Resized artwork used by the top-level README and the project website |

Component READMEs live with their code: [server/README.md](../server/README.md), [mac/README.md](../mac/README.md), [desktop/README.md](../desktop/README.md), [android/README.md](../android/README.md) and [ios/README.md](../ios/README.md) (install, usage, privacy and current blockers for the iPhone/iPad client). The cross-component end-to-end check is [scripts/e2e-local.sh](../scripts/e2e-local.sh) (see [TESTING.md](TESTING.md)).

The public website, [araa47.github.io/chirp](https://araa47.github.io/chirp/), is built from [site/](../site/README.md) with only the tracked screenshots and the numbers in [bench.md](bench.md).

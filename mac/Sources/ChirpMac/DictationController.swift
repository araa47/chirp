import AppKit
import Carbon.HIToolbox
import ChirpCore
import ChirpUI

/// Glue between the pure state machine and the system: capture, socket, HUD, insertion.
@MainActor
final class DictationController {
    private(set) var machine = DictationMachine()
    private(set) var health: Health?
    /// The styles with their default prompts: live from the server, else the last-known copy. Settings shows them.
    private(set) var styleCatalog = StyleCatalog.cached(settings)
    private(set) var healthError: String?
    var onChange: (() -> Void)?
    /// Called on every press of the dictation hotkey (the setup window's "Try it" step listens for it).
    var onHotkeyPressed: (() -> Void)?
    /// Live Notes is recording and holds the engine: a new dictation shows a toast instead of starting.
    var isBlocked: () -> Bool = { false }
    /// Asked before each press reaches the machine: true when Notes took it (its window is frontmost).
    var routeToNotes: (_ dictationActive: Bool) -> Bool = { _ in false }
    static let blockedMessage = "Notes is recording — stop it to dictate"

    let hud: DictationOverlay = OverlayRouter()
    private let mic = DictationMic(capture: AudioCapture(engine: SystemCaptureEngine(pickedDevice: { InputDevice.pickedID(uid: settings.inputDeviceUID) })))
    private let inserter = TextInserter(env: SystemInsertion.environment(), pasteboard: SystemPasteboard())
    private let autoEnter = AutoEnterSender(env: SystemInsertion.autoEnterEnvironment())
    /// ⇧ was held when this dictation stopped: no Return after it (unless the hotkey itself uses ⇧).
    private var autoEnterSkipped = false
    /// Return belongs to the original running app, independent of whichever app is focused after insertion.
    private var autoEnterTarget: AutoEnterTarget?
    /// Dictation history (on by default): every committed dictation is kept here, sealed, on this Mac.
    var history: DictationHistory?
    /// The app that was frontmost when this dictation started (its history entry names it).
    private var target: (bundleID: String?, name: String?) = (nil, nil)
    /// When the microphone opened, and the seconds it stayed open.
    private var captureStartedAt: ContinuousClock.Instant?
    /// When this dictation started (uptime), for the microphone latency in the log.
    private var startedAt: TimeInterval = 0
    /// The press (uptime) that opened the microphone before any dictation started (`HotkeyGesture.opensMicOnPress`).
    private var preRollPress: TimeInterval?
    private var capturedSeconds: TimeInterval = 0
    /// The last dictation's history entry, so "Use raw" can record what is really in the field.
    private var lastHistoryID: UUID?
    /// The newest dictation, for Paste Last Dictation and the menu's first rows: kept in memory even with history off,
    /// but never from a private dictation, a secure field or a Never-keep app. History's newest entry stands in after
    /// a relaunch.
    private(set) var lastDictation: (text: String, date: Date, historyID: UUID?)?
    /// Learn from my edits (on while history is on): watches the field after an insertion, and shapes the next `start`.
    var learning: EditLearning?

    let privateSession = PrivateSession()
    /// Once private at any point, this utterance stays private through insertion and expiry.
    private var privateDictation = false
    private var privacyTimer: Timer?
    private var lockObserver: NSObjectProtocol?

    init() {
        privateSession.onChange = { [weak self] in
            guard let self else { return }
            if self.privateSession.isActive {
                self.learning?.watcher.cancel()
                self.recoveryPrivacyChanged(discardAll: true)
                if self.machine.state.isActive {
                    self.privateDictation = true
                }
            }
            self.hud.model.privateSession = self.privateSession.isActive || (self.machine.state.isActive && self.privateDictation)
            self.onChange?()
        }
        privacyTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.privateSession.expireIfNeeded() }
        }
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.privateSession.screenLocked() }
            }
    }

    private var session: RollingDictationSession?
    private var recoveryCapture: RecoveryAudioCapture?
    private var pendingRecovery: [UUID: (capture: RecoveryAudioCapture, bundleID: String?)] = [:]
    private var latestPartial = ""
    /// Retry must never take over the HUD or write the clipboard after another dictation has started.
    var recoveryPresentationEpoch: Int { epoch }
    private var eventTask: Task<Void, Never>?
    private var epoch = 0
    private var pendingFinal: FinalResult?
    /// The raw transcript from `correcting`: what is inserted if clean-up fails. Never logged; cleared on every exit.
    private var polishingRaw: String?
    /// "Insert raw immediately": the raw insertion started when `correcting` arrived (nil outcome: cancelled first).
    private var rawInsertTask: Task<InsertionOutcome?, Never>?
    /// The one-time Keep clean-up ready hint (`KeepLoadedHint`): when polishing began, how long the user waited for the
    /// final, and the server's answer, asked as polishing began, to whether its model still had to load. Only tracked
    /// until the hint has been shown once.
    private var polishStartedAt: ContinuousClock.Instant?
    private var polishWaited: TimeInterval?
    private var coldCheck: Task<Bool, Never>?
    /// How long the last outcome keeps the HUD up, so the hint waits for it.
    private var lastLinger: TimeInterval = 0
    private var startOptions = StartOptions()
    /// The hotkey's presses for the current mode and shortcut; rebuilt whenever the hotkey is registered.
    private var gesture = HotkeyGesture()
    /// "Keep listening until I stop", read when each dictation starts.
    private var continuous = false
    /// What Rewrite may do for this recording (#417), decided at its start; nil hides the chip and ignores ⌥Space.
    private var rewritePermit: RewritePermit?
    /// The user turned Rewrite on for this recording (⌥Space or the chip). Never stored: the next one starts in Transcribe.
    private var rewriteOn = false
    /// ⌥Space is starting this press's dictation: `begin` starts it in Rewrite.
    private var rewriteRequested = false

    /// Legacy-server fallback; current servers advertise their effective budget.
    static let correctionTimeout: TimeInterval = 12
    private static let cancellable: [DictationState] = [.connecting, .listening, .finalizing, .correcting]

    static let dictateID: UInt32 = 1
    private static let escapeID: UInt32 = 2
    private static let rawID: UInt32 = 3

    /// The 5 s window after a cleaned insertion in which the Use raw hotkey (⌃⌥Z by default) and the menu offer it (the
    /// HUD is already gone).
    private(set) lazy var rawOffer = RawOffer(
        hotkey: { settings.useRawHotkey },
        register: { combo, take in HotKeyCenter.shared.register(id: Self.rawID, combo: combo, onDown: take) },
        unregister: { HotKeyCenter.shared.unregister(id: Self.rawID) },
        use: { [weak self] in self?.useRaw() },
        onChange: { [weak self] in self?.onChange?() })

    /// "Pause music while dictating" (on by default): pauses what is playing while the microphone is open and plays
    /// it again afterwards, only if Chirp paused it. A guard process plays it again if Chirp dies holding the pause.
    private let mediaPause: MediaPauseCoordinator = {
        let guardProcess = MediaPauseGuard()
        let coordinator = MediaPauseCoordinator(
            player: SystemMediaPlayer(),
            guardHold: .init(arm: { guardProcess.arm($0) }, disarm: { guardProcess.disarm() }),
            isEnabled: { settings.pauseMediaWhileDictating })
        coordinator.onEvent = { event, player in
            chirpLog.info("media \(event, privacy: .public) app=\(player?.bundleID ?? "-", privacy: .public)")
        }
        return coordinator
    }()

    /// The menu's main switch. Every hotkey registration goes through it, so a paused Chirp stays unreachable.
    private(set) lazy var gate = PauseGate(
        register: { [weak self] in
            guard let self else { return false }
            let combo = settings.hotkey
            self.gesture = HotkeyGesture(mode: settings.activationMode, modifierOnly: combo.isModifierOnly,
                                         singleKey: combo.isSingleModifierKey)
            self.machine.mode = settings.activationMode
            return HotKeyCenter.shared.register(id: Self.dictateID, combo: combo,
                                                onDown: { [weak self] in self?.hotkeyDown() },
                                                onUp: { [weak self] in self?.hotkeyUp() },
                                                onChord: { [weak self] in self?.hotkeyChord() },
                                                space: .init(claims: { [weak self] in self?.claimsSpace() ?? false },
                                                             fire: { [weak self] in self?.hotkeySpace() }))
        },
        unregister: { HotKeyCenter.shared.unregister(id: Self.dictateID) },
        onChange: { [weak self] in self?.onChange?() })

    var isPaused: Bool { gate.isPaused }

    /// The shortcut recorder holds the hotkey released.
    private var hotkeySuspended = false

    /// (Re)registers the dictation hotkey from settings (nothing while paused).
    @discardableResult
    func registerHotkey() -> Bool {
        hotkeySuspended = false
        return gate.registerHotkey()
    }

    /// Releases the dictation hotkey while the shortcut recorder listens; `registerHotkey()` takes it back.
    func suspendHotkey() {
        hotkeySuspended = true
        gate.suspendHotkey()
    }

    /// A hotkey matched from the event tap cannot register before Accessibility is granted; try again once it is.
    func retryHotkeyIfNeeded() {
        guard !gate.isPaused, !hotkeySuspended, !gate.hotkeyRegistered, settings.hotkey.needsEventTap,
              Permissions.accessibilityGranted else { return }
        registerHotkey()
    }

    /// The menu's switch: pausing ends a dictation under way and releases the hotkeys; resuming registers the hotkey again.
    func setRunning(_ running: Bool) {
        if !running {
            if Self.cancellable.contains(state) { escape() }
            rawOffer.close()
        }
        gate.setRunning(running)
    }

    var state: DictationState { machine.state }
    var debugRetention: Bool { hud.model.debugRetention || (health?.debugRetention ?? false) }

    // MARK: input from the hotkeys

    func hotkeyDown() {
        let now = ProcessInfo.processInfo.systemUptime
        if gesture.opensMicOnPress { openOnPress(at: now) }
        deliver(gesture.down(at: now))
        guard gesture.needsArmTimer else { dropPreRoll(); return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(HotkeyGesture.armDelay))
            guard let self else { return }
            self.deliver(self.gesture.armDue(pressedAt: now, at: ProcessInfo.processInfo.systemUptime))
            // Armed, a tap, or nothing (a chord, an early release, a key-up that never came): decided by now.
            self.dropPreRoll(of: now)
        }
    }
    func hotkeyUp() {
        deliver(gesture.up(at: ProcessInfo.processInfo.systemUptime))
        dropPreRoll()
    }
    func hotkeyChord() {
        deliver(gesture.chord())
        dropPreRoll()
    }

    /// A dictation is connecting or listening: Rewrite can still change.
    private var isRecording: Bool { machine.state == .connecting || machine.state == .listening }

    /// Asked from the event tap for each Space while the modifier-only hotkey is held: true swallows it (#417). Only while
    /// a dictation is starting or running; otherwise ⌥Space reaches the app as before.
    private func claimsSpace() -> Bool {
        switch gesture.spaceAction(recording: isRecording) {
        case .none: false
        case .rewriteOn: true
        case .startRewrite: !isBlocked()
        }
    }

    /// ⌥Space (#417): at the start, the dictation begins in Rewrite; during one (held to talk or tap-started), Rewrite
    /// turns on and the recording goes on. Nothing reaches the focused app.
    func hotkeySpace() {
        switch gesture.space(at: ProcessInfo.processInfo.systemUptime, recording: isRecording) {
        case .none: break
        case .rewriteOn: setRewrite(true)
        case .startRewrite(let events):
            rewriteRequested = true
            deliver(events)
            rewriteRequested = false
            dropPreRoll()
        }
    }

    /// The overlay's Rewrite chip.
    func toggleRewrite() { setRewrite(!rewriteOn) }

    /// Turns Rewrite on or off for this recording, until it stops. Stored preferences never change.
    private func setRewrite(_ on: Bool) {
        guard isRecording, rewritePermit != nil else {
            if isRecording, on { hud.announce("Rewrite isn’t available for this dictation") }
            return
        }
        if let session, !session.setRewrite(on) { return }
        rewriteOn = on
        hud.model.rewriteOn = on
        hud.announce(on ? "Rewrite on" : "Rewrite off")
        chirpLog.info("dictation rewrite on=\(on, privacy: .public)")
    }

    /// Right ⌥ (one modifier key): open the microphone on the press, before the gesture knows whether it is a
    /// dictation, so its first words are not lost to `HotkeyGesture.armDelay`. The audio stays in `mic`, in memory and
    /// at most a second, and is sent only if this press starts a dictation (`begin`); otherwise `dropPreRoll` closes
    /// the microphone and drops it unsent.
    private func openOnPress(at t: TimeInterval) {
        guard !machine.state.isActive, !isBlocked(), Permissions.microphoneGranted, !mic.isOpen else { return }
        do {
            try mic.open()
            preRollPress = t
        } catch {
            mic.close()   // `begin` tries again and reports the failure
        }
    }

    /// Closes a microphone opened on a press (all of them, or only `press`'s) that has not become a dictation.
    private func dropPreRoll(of press: TimeInterval? = nil) {
        guard let opened = preRollPress, press == nil || press == opened else { return }
        preRollPress = nil
        if !machine.state.isActive { mic.close() }
    }
    func escape() { send(.escape) }

    private func deliver(_ events: [DictationEvent]) {
        for event in events {
            if case .hotkeyDown = event {
                if routeToNotes(machine.state.isActive) { return }
                onHotkeyPressed?()
                if showBlockedToast() { return }
            }
            send(event)
        }
    }

    /// "Start/Stop dictation" in the menu: starts a dictation or finishes the one under way, in either mode.
    func toggleDictation() {
        guard !isPaused, !showBlockedToast() else { return }
        send(.toggle)
    }

    /// While Notes records, an idle dictation does not start: a short HUD toast says why and no event is sent.
    private func showBlockedToast() -> Bool {
        guard !machine.state.isActive, isBlocked() else { return false }
        hud.cancelHide()
        hud.model.reset()
        hud.model.status = Self.blockedMessage
        hud.model.indicator = .warning
        hud.model.silence()
        hud.show()
        hud.announce(Self.blockedMessage)
        hud.hide(after: 1.5)
        return true
    }

    // MARK: health

    func refreshHealth() async {
        let config = settings.serverConfig()
        do {
            health = try await config.fetchHealth()
            healthError = nil
            styleCatalog = await StyleCatalog.refresh(settings) { try await config.fetchProfiles() }
        } catch {
            health = nil
            healthError = "Server unreachable at \(config.host)"
            styleCatalog = .cached(settings)
        }
        onChange?()
    }

    // MARK: state machine plumbing

    private func send(_ event: DictationEvent) {
        let before = machine.state
        let effects = machine.handle(event)
        // Before the effects, so a state change they cause (a failure inside `begin`) is seen after this one.
        mediaPause.dictationChanged(from: before, to: machine.state, mode: machine.mode)
        if machine.state != before {

            chirpLog.info("state \(String(describing: before), privacy: .public) -> \(String(describing: self.machine.state), privacy: .public)")
            // Esc is only claimed while a dictation is active, so it is untouched the rest of the time.
            if Self.cancellable.contains(machine.state) {
                HotKeyCenter.shared.register(id: Self.escapeID, combo: .escape) { [weak self] in self?.escape() }
            } else {
                HotKeyCenter.shared.unregister(id: Self.escapeID)
            }
            renderStatus()
            onChange?()
        }
        for effect in effects { run(effect) }
        // After the effects: the stop cue plays once capture has ended, and the start cue as the microphone opens (see
        // begin). The microphone never waits for the cue; its window is zeroed in what is sent.
        if let cue = SoundCue.cue(from: before, to: machine.state, enabled: settings.soundsEnabled) {
            if cue == .start { mic.excludeCue(at: ProcessInfo.processInfo.systemUptime, length: Sounds.startCueWindow()) }
            Sounds.play(cue)
        }
    }

    private func renderStatus() {
        switch machine.state {
        case .idle, .inserting: break
        case .connecting: hud.model.status = HUDStatus.connecting
        case .listening: hud.model.status = HUDStatus.listening; hud.announce(HUDStatus.listening)
        case .finalizing: hud.model.status = HUDStatus.finishing
        case .correcting: hud.model.status = HUDStatus.polishing; hud.model.indicator = .sparkle
        case .error(let m): hud.model.status = m; hud.model.isError = true; hud.model.indicator = .warning
        }
    }

    private func run(_ effect: DictationEffect) {
        switch effect {
        case .start: begin()
        case .finalize: finalize()
        case .cancel: teardown(cancelServer: true); hud.hide(); inserter.forgetUndo()
        case .abort(let message):
            let accidentalHold = message == DictationMachine.holdHint
            if !accidentalHold {
                stopCapture()
                persistFailedAudio(status: pendingFinal?.correctionError == "segment" ? .partlyDelivered : .failed)
            }
            teardown(cancelServer: true)
            inserter.forgetUndo()
            hud.model.status = message
            hud.model.isError = true
            hud.model.indicator = .warning
            hud.model.silence()
            hud.show()
            hud.announce(message)
            hud.hide(after: 3.5)
        case .insert: insert()
        }
    }

    private func begin() {
        epoch += 1
        let myEpoch = epoch
        latestPartial = ""
        pendingFinal = nil
        polishingRaw = nil
        rawInsertTask = nil
        resetPolishWait()
        autoEnterSkipped = false
        inserter.forgetUndo()
        rawOffer.close()
        hud.cancelHide()
        hud.model.reset()
        hud.model.status = HUDStatus.connecting
        hud.model.debugRetention = health?.debugRetention ?? false
        // The frontmost app picks the style now, before the HUD or any permission prompt can change focus.
        let frontmost = NSWorkspace.shared.frontmostApplication
        target = (frontmost?.bundleIdentifier, frontmost?.localizedName)
        autoEnterTarget = SystemInsertion.autoEnterTarget(for: frontmost)
        captureStartedAt = nil
        capturedSeconds = 0
        privateDictation = privateSession.isActive
        let bundleID = target.bundleID
        if let history, !privateDictation, !SystemInsertion.focusedFieldIsSecure(), Self.allowsRecovery(for: bundleID) {
            recoveryCapture = RecoveryAudioCapture(directory: history.store.directory) {
                Self.allowsRecovery(for: bundleID) && !IsSecureEventInputEnabled()
            }
        }
        hud.model.privateSession = privateDictation
        continuous = settings.continuousListening
        machine.continuous = continuous
        hud.model.duration = DictationCaptureSink.durationLabel(0, continuous: continuous)
        lastHistoryID = nil
        // A new dictation ends the last one's edit window (what the user changed so far is learned).
        if privateDictation { learning?.watcher.cancel() } else { learning?.watcher.finish() }
        startOptions = settings.startOptions(frontmostBundleID: frontmost?.bundleIdentifier,
                                             available: health?.correctionProfiles)
        startOptions.correction = settings.permitsCorrection(health: health)
        if !privateDictation, settings.learningEnabled, let learning, !Self.excludedFromHistory(target.bundleID) {
            startOptions.learned = learning.payload(for: target.bundleID)
        }
        hud.model.styleName = startOptions.correction ? CorrectionProfile.name(for: startOptions.correctionProfile, in: health) : nil
        // Rewrite is per recording (#417): offered only where clean-up may run for it, and on only when asked for.
        rewritePermit = settings.rewritePermit(health: health)
        rewriteOn = rewriteRequested && rewritePermit != nil
        hud.model.rewriteOffered = rewritePermit != nil
        hud.model.rewriteOn = rewriteOn
        hud.model.onToggleRewrite = rewritePermit != nil ? { [weak self] in self?.toggleRewrite() } : nil
        hud.model.wordWaveform = startOptions.wordTimings
        hud.show()
        startedAt = ProcessInfo.processInfo.systemUptime
        preRollPress = nil   // a microphone opened on the press is this dictation's now
        chirpLog.info("microphone authorization=\(Permissions.microphone.rawValue, privacy: .public) accessibility=\(Permissions.accessibilityGranted, privacy: .public)")
        // With access granted the microphone opens now, before the start cue plays (see `send`): no task hop, no wait.
        // Audio from before the socket is ready queues in the stream session.
        if Permissions.microphoneGranted {
            startStreaming(epoch: myEpoch)
            return
        }
        Task {
            guard await Permissions.requestMicrophone() else {
                if epoch == myEpoch, machine.state.isActive {
                    Permissions.openSettings(.microphone)
                    send(.failed("Microphone access denied — enable it in System Settings"))
                }
                return
            }
            guard epoch == myEpoch, machine.state == .connecting || machine.state == .listening else { return }
            startStreaming(epoch: myEpoch)
        }
    }

    private func startStreaming(epoch myEpoch: Int) {
        let config = settings.serverConfig(), options = startOptions, continuous = self.continuous
        let permit = rewritePermit
        // Begun in Rewrite: the first `start` says so. A later change only has to reach the server with `stop`.
        let startMode: CleanupMode? = permit != nil && rewriteOn ? .organize : nil
        var organize: (@Sendable (String) async throws -> DictationOrganizeResponse)?
        if let timeout = permit?.timeout {
            organize = { raw in try await config.organizeDictation(raw: raw, timeout: timeout) }
        }
        let session = RollingDictationSession(
            correctionTimeout: health?.operationTimeout(.dictation, fallback: Self.correctionTimeout) ?? Self.correctionTimeout,
            maxTotal: continuous ? nil : RollingDictationSegmenter.maxTotal,
            rewrite: permit, startMode: startMode,
            organize: organize,
            makeSegment: { continuation in
                // Later segments say so: the server keeps a short tail's full stop ("Thanks everyone.").
                var segment = options
                segment.continuation = continuation
                segment.cleanupMode = continuation ? nil : startMode
                return StreamSession(config: config, options: segment)
            })
        self.session = session
        let collector = recoveryCapture
        let sink = DictationCaptureSink(mode: machine.mode, continuous: continuous, autoStopSilence: settings.autoStopSilence,
                                        send: { session.sendAudio($0) },
                                        captureRecovery: { frame in collector?.append(frame) },
                                        onLevel: { [weak self] level, elapsed in
            Task { @MainActor in
                guard let self, self.epoch == myEpoch else { return }
                self.hud.model.pushLevel(level.rms)
                let duration = DictationCaptureSink.durationLabel(elapsed, continuous: continuous)
                if self.hud.model.duration != duration { self.hud.model.duration = duration }
            }
        }, onSilence: { [weak self] in
            Task { @MainActor in guard let self, self.epoch == myEpoch, self.machine.state.isActive else { return }; self.send(.failed("No microphone signal")) }
        }, onAutoStop: { [weak self] in
            Task { @MainActor in guard let self, self.epoch == myEpoch else { return }; self.send(.silence) }
        }, onLimit: { [weak self] in
            Task { @MainActor in guard let self, self.epoch == myEpoch, self.machine.state == .listening else { return }; self.send(.toggle) }
        })
        do { try mic.open() } catch {
            mic.close()
            // Called from `begin`, inside `send`: report the failure after it returns.
            let message = error is CaptureError ? "No microphone input device" : "Could not start the microphone"
            Task { @MainActor [weak self] in
                guard let self, self.epoch == myEpoch, self.machine.state.isActive else { return }
                self.send(.failed(message))
            }
            return
        }
        mic.attach(onFailure: { [weak self] in
            Task { @MainActor in
                guard let self, self.epoch == myEpoch, self.machine.state.isActive else { return }
                self.send(.failed("The microphone stopped — check the input device"))
            }
        }) { frame, muted in sink.handle(frame, muted: muted) }
        captureStartedAt = .now
        hud.model.beginCapture()
        eventTask = Task { [weak self] in
            await session.open()
            for await event in session.events {
                guard let self, self.epoch == myEpoch else { return }
                self.handle(event)
            }
        }
    }

    private nonisolated static func allowsRecovery(for bundleID: String?) -> Bool {
        HistoryPolicy.shouldRetainFailureAudio(historyEnabled: settings.historyEnabled, isPrivate: false, secureField: false,
                                               bundleID: bundleID, excluded: settings.historyExcludedApps)
    }

    func recoveryPrivacyChanged(discardAll: Bool = false) {
        if discardAll || !Self.allowsRecovery(for: target.bundleID) {
            recoveryCapture?.discard()
            recoveryCapture = nil
        }
        for pending in pendingRecovery.values where discardAll || !Self.allowsRecovery(for: pending.bundleID) {
            pending.capture.discard()
        }
    }

    /// Stop the mic before sealing, then detach this capture before any task can start another dictation.
    private func persistFailedAudio(status: DictationDeliveryStatus) {
        guard let capture = recoveryCapture else { return }
        recoveryCapture = nil
        guard let history, !privateDictation, !privateSession.isActive, !SystemInsertion.focusedFieldIsSecure(),
              Self.allowsRecovery(for: target.bundleID) else { capture.discard(); return }
        let audio: StagedRecoveryAudio
        do {
            guard let sealed = try capture.finish() else { return }
            audio = sealed
        } catch {
            chirpLog.info("dictation recovery staging failed")
            return
        }
        let failureText = [pendingFinal?.text, polishingRaw, latestPartial].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        var entry = DictationEntry(id: capture.rowID, date: Date(), text: failureText, raw: pendingFinal?.raw,
                                   bundleID: target.bundleID, appName: target.name,
                                   duration: Double(audio.byteCount / 2) / PCMConverter.sampleRate,
                                   style: startOptions.correction || rewriteOn ? startOptions.correctionProfile : nil,
                                   deliveryStatus: status)
        entry.mode = rewriteOn ? .organize : .literal
        let presentationEpoch = epoch + 1   // abort tears down synchronously before this task starts
        pendingRecovery[entry.id] = (capture, entry.bundleID)
        Task { [weak self] in
            guard let self else { capture.discard(); return }
            defer { self.pendingRecovery[entry.id] = nil }
            if self.privateSession.isActive || SystemInsertion.focusedFieldIsSecure() { capture.discard() }
            do {
                guard try await history.store.recordFailure(entry, audio: audio) else { return }
                await history.reload()
                guard self.epoch == presentationEpoch, case .error = self.machine.state else { return }
                let message = "Audio saved — Retry from the menu or History"
                self.hud.model.status = message
                self.hud.announce(message)
                self.hud.hide(after: 3.5)
            } catch {
                chirpLog.info("recovery audio save failed")
            }
        }
    }

    private func handle(_ event: StreamEvent) {
        switch event {
        case .message(.ready(_, _, let debug)):
            hud.model.debugRetention = debug
            send(.serverReady)
        case .message(.partial(_, let text, let stable, let words)):
            guard [.connecting, .listening, .finalizing].contains(machine.state) else { return }
            latestPartial = text
            let (s, u) = splitPartial(text: text, stable: stable)
            hud.model.stable = s
            hud.model.unstable = u
            hud.model.showWords(text: text, words: words)
        case .message(.correcting(_, let raw, let profile, let words)):
            // A long Rewrite recording's segments may already be polishing when the whole is sent to be rewritten.
            if machine.state == .correcting, profile == CorrectionProfile.rewriteID {
                hud.model.beginPolishing(raw: raw, style: CorrectionProfile.name(for: profile, in: health))
                return
            }
            guard machine.state == .finalizing else { return }
            beginPolishing(raw: raw, profile: profile, words: words)
        case .message(.final(let f)):
            if f.correctionError == "segment" {
                pendingFinal = f
                send(.failed("Dictation was only partly delivered"))
                return
            }
            if machine.state == .listening || machine.state == .connecting { send(.toggle) }
            if machine.state == .correcting { endPolishWait() }
            pendingFinal = f
            send(.finalReceived)
        case .message(.error(let code, let message)):
            if machine.state == .correcting { failCorrection(); return }
            send(.failed(Self.friendly(code: code, message: message)))
        case .message(.unknown): break
        case .closed(let reason):
            if machine.state == .correcting { failCorrection(); return }
            if [.connecting, .listening, .finalizing].contains(machine.state) {
                send(.failed(reason == "Utterance too long" ? Self.tooLong : reason ?? "Connection closed"))
            }
        }
    }

    /// `correcting` arrived: show the raw transcript at once, solid, with the polishing state and the style chip.
    private func beginPolishing(raw: String, profile: String, words: [WordTiming]?) {
        polishingRaw = raw
        hud.model.beginPolishing(raw: raw, style: profile.isEmpty ? hud.model.styleName ?? "" : CorrectionProfile.name(for: profile, in: health), words: words)
        send(.correctingReceived)
        hud.announce(HUDStatus.polishing)
        startPolishWait()
        let myEpoch = epoch
        // "Insert raw immediately": only where the AX write can be replaced in place later; elsewhere the cleaned
        // text is inserted once, as usual.
        if settings.insertRawFirst, inserter.canReplaceInPlace() {
            rawInsertTask = Task { [weak self] in
                guard let self, self.epoch == myEpoch, self.machine.state == .correcting else { return nil }
                return await self.inserter.insert(raw, undoRaw: raw, undoWindow: TextInserter.swapWindow)
            }
        }
    }

    /// Clean-up timed out, errored or lost its socket: keep the raw transcript.
    private func failCorrection() {
        guard machine.state == .correcting else { return }
        endPolishWait()
        pendingFinal = FinalResult(text: polishingRaw ?? "", corrected: false, correctionError: "timeout")
        send(.correctionFailed)
    }

    /// A server that rejected one rolling segment.
    static let tooLong = "This dictation segment was too long — try again"

    private static func friendly(code: String, message: String) -> String {
        switch code {
        case "auth": "Server rejected the token (check ~/.config/chirp/token)"
        case "busy": "Server is busy — try again"
        case "too_long": tooLong
        case "bad_audio": "Didn't catch that — try again"
        case "bad_request": "Clean-up prompt is too long"
        case "engine": "Speech engine hiccup — try again"
        default: message
        }
    }

    private func finalize() {
        autoEnterSkipped = NSEvent.modifierFlags.contains(.shift) && Int(settings.hotkey.modifiers) & shiftKey == 0
        stopCapture()
        hud.model.rewriteOffered = false
        hud.model.onToggleRewrite = nil
        if rewriteOn { hud.model.styleName = CorrectionProfile.name(for: CorrectionProfile.rewriteID, in: health) }
        guard let session else {
            pendingFinal = FinalResult(text: "")
            send(.finalReceived)
            return
        }
        Task { await session.stop() }
    }

    private func stopCapture() {
        hud.model.endCapture()
        // Timings only: how long after the dictation started the microphone opened (negative: it was already open from
        // the press) and when its first frame arrived.
        if let opened = mic.openedAt {
            let first = mic.firstFrameAt.map { String(Int((($0 - startedAt) * 1000).rounded())) } ?? "-"
            chirpLog.info("dictation mic open_ms=\(Int(((opened - self.startedAt) * 1000).rounded()), privacy: .public) first_frame_ms=\(first, privacy: .public)")
        }
        mic.close()
        if let start = captureStartedAt {
            let d = (ContinuousClock.now - start).components
            capturedSeconds = Double(d.seconds) + Double(d.attoseconds) / 1e18
            captureStartedAt = nil
        }
    }

    private func teardown(cancelServer: Bool) {
        recoveryCapture?.discard()
        recoveryCapture = nil
        latestPartial = ""
        epoch += 1   // invalidates every in-flight callback of the old session
        autoEnterTarget = nil
        hud.model.rewriteOffered = false
        hud.model.onToggleRewrite = nil
        pendingFinal = nil
        polishingRaw = nil
        rawInsertTask = nil
        resetPolishWait()
        stopCapture()
        eventTask?.cancel()
        eventTask = nil
        if let s = session {
            Task { cancelServer ? await s.cancel() : await s.close() }
        }
        session = nil
    }

    // MARK: insertion

    private func insert() {
        // Consume the final: nothing but the inserter's short-lived undo state may outlive this insertion.
        recoveryCapture?.discard()
        recoveryCapture = nil
        latestPartial = ""
        guard let final = pendingFinal else { send(.insertionFinished); return }
        pendingFinal = nil
        polishingRaw = nil
        let rawFirst = rawInsertTask
        rawInsertTask = nil
        let (cold, waited) = (coldCheck, polishWaited)
        resetPolishWait()
        // What was learned applies to the text itself too, so it works with clean-up off or an older server.
        let text = startOptions.learned?.apply(to: final.text) ?? final.text
        let s = session
        session = nil
        eventTask?.cancel(); eventTask = nil
        Task { await s?.close() }
        guard !text.isEmpty else {
            hud.model.polishing = false
            hud.model.diff = nil
            hud.model.stable = ""
            hud.model.unstable = ""
            hud.model.status = HUDStatus.noSpeech
            hud.model.indicator = .none
            hud.announce(HUDStatus.noSpeech)
            hud.model.silence()
            hud.hide(after: 1.5)
            send(.insertionFinished)
            return
        }
        let myEpoch = epoch
        let returnTarget = autoEnterTarget
        Task {
            guard self.epoch == myEpoch else { return }
            if let rawFirst, let early = await rawFirst.value {
                await replaceRaw(early, with: final, text: text, returnTarget: returnTarget, epoch: myEpoch)
            } else {
                // The cleaned text is shown with its changes highlighted, once, while it is inserted: never before.
                if final.canUseRaw, settings.showChangesAfterCleanup { hud.model.startChangeHighlight(raw: final.raw, cleaned: text) }
                else if !final.corrected, let words = final.words { hud.model.finishWords(text: text, words: words) }
                else { hud.model.settle(on: text) }
                hud.model.status = HUDStatus.inserting
                hud.model.indicator = .waveform
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                chirpLog.info("insert target=\(self.target.bundleID ?? "-", privacy: .public) front=\(front ?? "-", privacy: .public) chirp_active=\(NSApp.isActive, privacy: .public)")
                let secure = SystemInsertion.focusedFieldIsSecure()
                let outcome = await inserter.insert(text, undoRaw: final.canUseRaw && settings.showRawAfterCleanup ? final.raw : nil)
                keep(outcome, final: final, text: text, secureField: secure)
                watchEdits(outcome, text: text, raw: final.raw, secureField: secure)
                let lingers = show(outcome, final: final)
                await pressReturn(after: outcome, hudLingers: lingers, target: returnTarget, epoch: myEpoch)
            }
            send(.insertionFinished)
            offerKeepReady(cold: cold, waited: waited)
        }
    }

    /// "Insert raw immediately" finished its raw insertion earlier; swap in the cleaned text when the AX insert was
    /// verified and the range still holds it, otherwise leave the raw text where it is.
    private func replaceRaw(_ early: InsertionOutcome, with final: FinalResult, text: String,
                            returnTarget: AutoEnterTarget?, epoch myEpoch: Int) async {
        var shown = final
        if early == .inserted(.ax), final.canUseRaw || final.text != final.raw {
            if settings.showChangesAfterCleanup { hud.model.startChangeHighlight(raw: final.raw, cleaned: text) }
            else { hud.model.settle(on: text) }
            if await inserter.replaceInserted(with: text) {
                let secure = SystemInsertion.focusedFieldIsSecure()
                keep(early, final: final, text: text, secureField: secure)
                watchEdits(early, text: text, raw: final.raw, secureField: secure)
                let lingers = show(early, final: final)
                await pressReturn(after: early, hudLingers: lingers, target: returnTarget, epoch: myEpoch)
                return
            }
            hud.model.settle(on: final.raw)
            shown = FinalResult(text: final.raw, corrected: false, correctionError: "replace")
        } else {
            inserter.forgetUndo()
            hud.model.settle(on: final.raw)
            if final.canUseRaw { shown = FinalResult(text: final.raw, corrected: false, correctionError: "replace") }
            else { shown.text = final.raw }
        }
        let secure = SystemInsertion.focusedFieldIsSecure()
        keep(early, final: shown, text: shown.text.trimmingCharacters(in: .whitespacesAndNewlines), secureField: secure)
        watchEdits(early, text: shown.text, raw: final.raw, secureField: secure)
        let lingers = show(early, final: shown)
        await pressReturn(after: early, hudLingers: lingers, target: returnTarget, epoch: myEpoch)
    }

    /// "Press Return after inserting": one Return once the text is in, then a small "↵ sent" on a HUD that is still up.
    /// A HUD already fading away is not brought back for it: the Return shows in the app.
    private func pressReturn(after outcome: InsertionOutcome, hudLingers: Bool,
                             target: AutoEnterTarget?, epoch myEpoch: Int) async {
        let mode = settings.autoEnter
        guard mode != .off else { return }
        let skipped = autoEnterSkipped
        guard await autoEnter.send(after: outcome, to: target, mode: mode, rules: settings.appStyles, skipped: skipped,
                                   isCurrent: { self.epoch == myEpoch && self.machine.state == .inserting }) else { return }
        guard hudLingers else { hud.announce("Return sent"); return }
        hud.model.status += HUDStatus.returnSent
        hud.show()
        hud.hide(after: 1.2)
        hud.announce(hud.model.status)
    }

    /// Shows the outcome, and returns whether the HUD stays up for it (false: it is already fading out).
    @discardableResult
    private func show(_ outcome: InsertionOutcome, final: FinalResult) -> Bool {
        var p = OutcomePresentation.of(outcome, final: final, offerRaw: settings.showRawAfterCleanup,
                                       showChanges: settings.showChangesAfterCleanup)
        // Use raw outside the HUD: open the offer first, so the HUD names its hotkey only when it really got it.
        if p.offersRawOutsideHUD || (p.showUseRaw && !hud.acceptsClicks), inserter.canUseRaw, !isPaused {
            rawOffer.open(avoiding: settings.hotkey)
            p = OutcomePresentation.of(outcome, final: final, offerRaw: settings.showRawAfterCleanup,
                                       showChanges: settings.showChangesAfterCleanup,
                                       rawKey: rawOffer.hotkeyActive ? settings.useRawHotkey.title : nil)
        }
        hud.model.status = p.status
        hud.model.indicator = p.indicator
        hud.model.cleaned = p.cleaned
        hud.model.keptOriginal = p.keptOriginal
        hud.model.isError = p.isError
        hud.model.showUseRaw = p.showUseRaw
        hud.model.onUseRaw = p.showUseRaw ? { [weak self] in self?.useRaw() } : nil
        // A successful insertion fades the HUD at once (and never brings one up just to fade it, as Insert Again would).
        lastLinger = p.linger
        if p.linger > 0 { hud.show(); hud.hide(after: p.linger) } else { hud.hide() }
        hud.announce(p.status)
        if outcome.leftOnClipboard, !settings.explainedRecovery { explainRecovery(after: p.linger) }
        // How each dictation ended and how long the HUD stays for it: never the text.
        chirpLog.info("dictation outcome=\(outcome.logName, privacy: .public) cleaned=\(p.cleaned, privacy: .public) kept=\(p.keptOriginal, privacy: .public) hud_linger=\(p.linger, privacy: .public)")
        return p.linger > 0
    }

    /// Once, the first time a dictation is left on the clipboard: how to get the newest dictation back later (Paste Last
    /// Dictation, History), after the outcome has been read.
    private func explainRecovery(after delay: Double) {
        settings.explainedRecovery = true
        let paste = settings.pasteLastHotkey.title, history = settings.openHistoryHotkey.title
        let tip = "Tip: \(paste) pastes your last dictation again · \(history) opens History"
        chirpLog.info("dictation recovery tip shown")
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(delay, 1.2)))
            guard let self, !self.machine.state.isActive else { return }
            self.hud.cancelHide()
            self.hud.model.reset()
            self.hud.model.status = tip
            self.hud.model.indicator = .none
            self.hud.model.silence()
            self.hud.show()
            self.hud.announce(tip)
            self.hud.hide(after: 6)
        }
    }

    /// Replace the inserted correction with the raw transcript, in place for a verified AX insertion and otherwise
    /// by copying it; the inserter refuses once the undo window has expired or the target changed.
    private func useRaw() {
        guard !machine.state.isActive else { return }
        hud.model.showUseRaw = false
        hud.model.cleaned = false
        hud.model.stable = ""
        Task {
            // Chirp is about to change the field itself: that is not the user's edit.
            learning?.watcher.cancel()
            guard let outcome = await inserter.useRaw() else { return }
            hud.model.isError = outcome == .refusedSecure
            hud.show()
            if outcome != .refusedSecure, let id = lastHistoryID, let history {
                // The history entry now holds the raw words; Paste Last Dictation follows it.
                if lastDictation?.historyID == id { lastDictation = nil }
                Task { await history.usedRaw(id) }
            }
            switch outcome {
            case .inserted: hud.model.status = "Inserted raw"; hud.model.indicator = .success
            case .refusedSecure: hud.model.status = "Secure field — unchanged"; hud.model.indicator = .warning
            default: hud.model.status = "Copied raw — ⌘V"; hud.model.indicator = .clipboard
            }
            hud.announce(hud.model.status)
            hud.hide(after: 1.5)
        }
    }
}

// MARK: dictation history

extension DictationController {
    /// Keeps a committed dictation in the history when it is on and the policy allows (never a secure field, an
    /// excluded app, a refused insertion or an empty text). Nothing about it is logged.
    fileprivate func keep(_ outcome: InsertionOutcome, final: FinalResult, text: String, secureField: Bool) {
        lastHistoryID = nil
        guard !privateDictation, !privateSession.isActive else { return }
        // Paste Last Dictation keeps the newest one in memory by the same rules as history, minus the history switch.
        if HistoryPolicy.shouldRecord(enabled: true, outcome: outcome, secureField: secureField, bundleID: target.bundleID,
                                      excluded: settings.historyExcludedApps, text: text) {
            lastDictation = (text, Date(), nil)
            onChange?()
        }
        guard let history, HistoryPolicy.shouldRecord(enabled: settings.historyEnabled, outcome: outcome, secureField: secureField,
                                                      bundleID: target.bundleID, excluded: settings.historyExcludedApps, text: text)
        else { return }
        // The raw transcript is kept whenever the inserted text differs from it (clean-up, Rewrite or learned words), so
        // History can show it and rewrite it later.
        let raw = final.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let audio = final.timings?.audio.map { $0 / 1000 } ?? capturedSeconds
        let rewritten = final.cleanupMode == .organize
        var entry = DictationEntry(date: Date(), text: text, raw: raw.isEmpty ? nil : raw, bundleID: target.bundleID,
                                   appName: target.name, duration: audio,
                                   style: final.corrected && !rewritten ? startOptions.correctionProfile : nil)
        entry.mode = final.corrected ? (rewritten ? .organize : .literal) : nil
        lastHistoryID = entry.id
        lastDictation?.historyID = entry.id
        Task { await history.record(entry) }
    }

    static func excludedFromHistory(_ bundleID: String?) -> Bool {
        bundleID.map(settings.historyExcludedApps.contains) ?? false
    }

    /// Learn from my edits: after an insertion, watch that field for the user's fixes. A verified AX write says where it
    /// went; a paste (Chromium, Electron) or an unconfirmed write is looked for in the field once the app applies it.
    /// Never a secure field, an excluded app, or while learning (or history) is off. The log names the gate, never the text.
    fileprivate func watchEdits(_ outcome: InsertionOutcome, text: String, raw: String, secureField: Bool) {
        guard let learning else { return }
        let target = self.target, app = target.bundleID ?? "-"
        func skip(_ gate: String) { chirpLog.info("learn skip gate=\(gate, privacy: .public) app=\(app, privacy: .public)") }
        let plan = LearnWatchPlan.plan(learningEnabled: settings.learningEnabled, historyEnabled: settings.historyEnabled,
                                       isPrivate: privateDictation || privateSession.isActive,
                                       excluded: Self.excludedFromHistory(target.bundleID), secureField: secureField,
                                       outcome: outcome, axRange: inserter.lastAXRange)
        if case .skip(let gate) = plan { return skip(gate) }
        if case .watch(let range) = plan, let field = AXWatchedField.focused() {
            learning.watcher.watch(field, inserted: text, range: range, raw: raw, bundleID: target.bundleID, appName: target.name)
            return
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { AXWatchedField.requestAccessibility(pid: pid) }
        Task {
            await learning.watcher.watchPasted({ AXWatchedField.focused() }, inserted: text, raw: raw, bundleID: target.bundleID,
                                               appName: target.name)
        }
    }

    /// The HUD's small "Learned: Kubernetes" the first time a correction becomes active (never over a dictation).
    func showLearned(_ items: [LearnedItem]) {
        guard let first = items.first, !machine.state.isActive else { return }
        let more = items.count > 1 ? " +\(items.count - 1)" : ""
        hud.cancelHide()
        hud.model.reset()
        hud.model.status = "Learned: \(first.correction.title)\(more)"
        hud.model.indicator = .sparkle
        hud.model.silence()
        hud.show()
        hud.announce(hud.model.status)
        hud.hide(after: 2)
    }

    /// Polishing began: start the clock and, until the hint has been shown once, ask the server whether its clean-up
    /// model is still loading (a cheap `GET` beside the clean-up itself).
    fileprivate func startPolishWait() {
        polishStartedAt = .now
        polishWaited = nil
        coldCheck?.cancel()
        coldCheck = nil
        guard !settings.keepReadyHintShown else { return }
        let config = settings.serverConfig()
        coldCheck = Task { (try? await config.fetchCleanupSettings()).map(KeepLoadedHint.coldLoad) ?? false }
    }

    /// The final (or the clean-up's failure) arrived: how long the user watched "Polishing…".
    fileprivate func endPolishWait() {
        guard let start = polishStartedAt, polishWaited == nil else { return }
        let d = (ContinuousClock.now - start).components
        polishWaited = Double(d.seconds) + Double(d.attoseconds) / 1e18
    }

    fileprivate func resetPolishWait() {
        polishStartedAt = nil
        polishWaited = nil
        coldCheck = nil
    }

    /// After an insertion that waited on a cold clean-up model: once ever, a short HUD note that Settings → Clean-up can
    /// keep it ready. It waits for the outcome's HUD to finish, and is dropped (to try another time) when a new
    /// dictation starts meanwhile. Never during a dictation.
    fileprivate func offerKeepReady(cold: Task<Bool, Never>?, waited: TimeInterval?) {
        guard let cold, let waited, !settings.keepReadyHintShown else { return }
        let myEpoch = epoch
        let delay = lastLinger + 0.4
        Task { [weak self] in
            let wasCold = await cold.value
            chirpLog.info("cleanup polish_wait_ms=\(Int(waited * 1000), privacy: .public) cold=\(wasCold, privacy: .public)")
            guard KeepLoadedHint.shouldShow(alreadyShown: settings.keepReadyHintShown, cold: wasCold, waited: waited) else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.epoch == myEpoch, !self.machine.state.isActive, !settings.keepReadyHintShown else { return }
            settings.keepReadyHintShown = true
            self.hud.cancelHide()
            self.hud.model.reset()
            self.hud.model.status = KeepLoadedHint.message
            self.hud.model.indicator = .sparkle
            self.hud.model.silence()
            self.hud.show()
            self.hud.announce(KeepLoadedHint.message)
            self.hud.hide(after: KeepLoadedHint.duration)
        }
    }

    /// History's Insert Again: `text` into the focused field of the frontmost app the way a dictation is inserted (AX,
    /// then paste, then a copy), with the same HUD result. Never while a dictation runs or Chirp is paused, and never
    /// into a secure field. It is not kept again.
    func insertAgain(_ text: String) async {
        guard !machine.state.isActive, !isPaused else { NSSound.beep(); return }
        // From a shortcut (⌃⌥V) its keys may still be held: ⌘V must not arrive as ⌃⌥⌘V.
        for _ in 0..<50 where !NSEvent.modifierFlags.intersection([.control, .option, .command, .shift]).isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }
        inserter.forgetUndo()
        rawOffer.close()
        hud.cancelHide()
        hud.model.reset()
        hud.model.settle(on: text)
        let outcome = await inserter.insert(text)
        show(outcome, final: FinalResult(text: text))
    }
}

extension DictationController {
    /// The newest dictation's text: this run's (`lastDictation`), else history's newest entry.
    func lastDictationText() -> String? { lastDictation?.text ?? history?.entries.first(where: { !$0.isRecoverableFailure })?.text }

    /// Paste Last Dictation (⌃⌥V by default, and the menu): the newest dictation into the focused field again, through
    /// `insert` (History's Insert Again, which first steps Chirp aside when its own window is in front). With none, a
    /// short HUD note says so.
    func pasteLast(insert: (String) -> Void) {
        guard let text = lastDictationText() else {
            hud.cancelHide()
            hud.model.reset()
            hud.model.status = "No dictation to paste yet"
            hud.model.indicator = .none
            hud.model.silence()
            hud.show()
            hud.announce(hud.model.status)
            hud.hide(after: 1.8)
            return
        }
        chirpLog.info("dictation paste_last")
        insert(text)
    }
}

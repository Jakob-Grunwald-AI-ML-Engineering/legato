import Foundation
import Observation
import os
import LegatoAgent
import LegatoClaude
import LegatoComposerDoc
import LegatoKeyboardCore
import LegatoRoom
import LegatoSoniox
import LegatoVocabulary

/// One keyboard appearance owns a pre-warmed ASR connection and a dictation gate.
/// MicrophoneHost owns capture; the speech-mode switch sends words to dictation or Magic.
@MainActor @Observable public final class KeyboardSession {
    public private(set) var isOpen = false
    public private(set) var meetingSuspended = false

    /// Serialize a microphone handoff after queued presence and take operations. Keep the draft intact.
    public func suspendForMeeting() async {
        meetingSuspended = true
        microphone.microphoneReserved = true
        desired.visible = false
        await settle()
        await serial { [self] in
            if gate.route != .idle { await perform(gate.close()) }
            await takeFinish?.value
            // A paused staged take ends here: the microphone is leaving.
            finishDictationTake(waitingForWords: false)
            await takeFinish?.value
            await closeDictation()
            isOpen = false
            microphone.dictationAudio = nil
            await microphone.suspendMicrophoneForMeeting()
        }
    }

    /// A stopped meeting never implicitly rearms the microphone. A new explicit arm is required.
    public func finishMeeting() { meetingSuspended = false; microphone.microphoneReserved = false }
    public var surface: AudioRoute { gate.surface }
    public var route: AudioRoute { gate.route }
    /// The dictation route's uncommitted words.
    public var dictationTail: String { dictation.tail }
    public var dictationVoiceIsolationStatus: String? { gate.route == .dictation ? dictation.voiceIsolationStatus : nil }
    /// Why the last dictation tap could not start (shown in the keyboard's word row); `dictationNoticeID` changes
    /// with every new notice so the same text can show again.
    public private(set) var dictationNotice: String?
    public private(set) var dictationNoticeID = 0
    public private(set) var previewInstructionReadyID: String?
    public var previewInstruction: DictationStatus.PreviewInstruction? { speechRoute.previewInstruction }
    @ObservationIgnored private var temporaryPreviewMic: KeyboardRequest.PreviewHold?
    /// Mic tap → first live tail, newest last (bounded).
    public private(set) var probes: [TapLatencyProbe.Result] = []
    @ObservationIgnored private let microphone: MicrophoneHost
    @ObservationIgnored private let sink: any DictationRouteSink
    /// In front of `sink`: speech in instruction mode goes to `instruction` instead.
    @ObservationIgnored private let speechRoute: DictationRouteSession
    /// The keyboard's instruction mode (the magic toggle's speech, its run, the strip).
    @ObservationIgnored public let instruction: InstructionSession
    /// The magic toggle as the keyboard last reported it: only a change acts (a debug override then stays).
    @ObservationIgnored private var reportedMagic = MagicToggle.off
    public var speechMode: SpeechMode { speechRoute.speechMode }
    #if DEBUG || LEGATO_INTERNAL
    public func debugRecognitionTerms() async -> [String] { await dictation.recognitionConfig().terms }
    #endif
    @ObservationIgnored private let sonioxKey: @MainActor () -> String
    @ObservationIgnored private let makeSocket: @Sendable () -> any SonioxSocket
    @ObservationIgnored private let warmConnection: @Sendable () async -> Void
    @ObservationIgnored private let now: @MainActor () -> Double
    @ObservationIgnored private var gate = AudioGate()
    @ObservationIgnored private var desired: (visible: Bool, surface: AudioRoute) = (false, .dictation)
    @ObservationIgnored private var reconciling: Task<Void, Never>?
    /// Presence transitions and gate operations run strictly one after another, in arrival order.
    @ObservationIgnored private var queue: Task<Void, Never>?
    /// The dictation route's Soniox side (Room, held connection, take, lines into the sink).
    private var dictation: DictationEngine { speechRoute.engine }
    @ObservationIgnored private var probe = TapLatencyProbe()
    @ObservationIgnored private var routeClosedAt: Double?
    /// Waits for the stopped take's last words, then has the sink clean and write the take once.
    @ObservationIgnored private var takeFinish: Task<Void, Never>?
    /// The last close's take end and pipeline reset, running in the background.
    @ObservationIgnored private var pipelineFinish: Task<Void, Never>?
    /// Ends a take kept for the keyboard's return once `keyboardHoldLimit` passed with no session open (`boundHeldTake`).
    @ObservationIgnored private var heldTakeBound: Task<Void, Never>?
    /// The bound's wait; tests pass a virtual clock.
    @ObservationIgnored private let holdSleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private var sessionNumber = 0
    /// Counts session closes: a take end still on its way from before one does nothing.
    @ObservationIgnored private var takeGeneration = 0
    #if DEBUG || LEGATO_INTERNAL
    /// Debug bridge: its lines stand for a take since the last stop (the first line after one begins a take).
    @ObservationIgnored private var debugTakeOpen = false
    #endif
    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "keyboard-session")

    public convenience init(microphone: MicrophoneHost, sink: any DictationRouteSink = DiscardingDictationSink(), instruction: InstructionSession? = nil) {
        self.init(microphone: microphone, sink: sink, instruction: instruction ?? InstructionSession(vocabularyURL: microphone.vocabularyURL),
                  sonioxKey: { SonioxKey.current() },
                  makeSocket: { URLSessionSonioxSocket() }, warmConnection: { await Self.warmClaudeConnection() })
    }
    #if DEBUG || LEGATO_INTERNAL
    /// Native keyboard acceptance with synthetic speech and an injected instruction runner. Neither provider can connect.
    public static func offlineFixture(microphone: MicrophoneHost, sink: any DictationRouteSink, instruction: InstructionSession) -> KeyboardSession {
        KeyboardSession(microphone: microphone, sink: sink, instruction: instruction, sonioxKey: { "" },
                        makeSocket: { OfflineKeyboardSocket() }, warmConnection: {})
    }
    #endif

    init(microphone: MicrophoneHost, sink: any DictationRouteSink, instruction: InstructionSession? = nil, sonioxKey: @escaping @MainActor () -> String,
         makeSocket: @escaping @Sendable () -> any SonioxSocket, warmConnection: @escaping @Sendable () async -> Void,
         now: @escaping @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime },
         holdSleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.microphone = microphone; self.sink = sink; self.sonioxKey = sonioxKey; self.makeSocket = makeSocket
        self.warmConnection = warmConnection; self.now = now; self.holdSleep = holdSleep
        self.instruction = instruction ?? InstructionSession(runner: InstructionRunner(client: MessagesStream(keyStore: KeychainKeyStore()), model: { .haiku }))
        speechRoute = DictationRouteSession(sink: sink, instruction: self.instruction, sonioxKey: sonioxKey,
                                           makeSocket: makeSocket, vocabularyURL: microphone.vocabularyURL, now: now)
        // The keyboard's field link needs time to observe the settled run before Magic reads it.
        speechRoute.afterDictationSettled = { try? await Task.sleep(for: .milliseconds(150)) }
        dictation.onTail = { [weak self] text in self?.observeTail(text, route: .dictation) }
        dictation.onNotice = { [weak self] text in
            guard let self else { return }
            dictationNotice = text; dictationNoticeID += 1
        }
    }

    /// The keyboard's presence, read on every host link pass. Transitions run one at a time, in order.
    public func update(visible: Bool, surface: AudioRoute) {
        guard !meetingSuspended else { return }
        desired = (visible, surface == .idle ? .dictation : surface)
        guard reconciling == nil, visible != isOpen || (visible && desired.surface != gate.surface) else { return }
        reconciling = Task { [weak self] in
            while let self, await self.serial({ await self.reconcileStep() }) {}
            self?.reconciling = nil
        }
    }
    /// Finishes queued presence transitions and gate operations.
    public func settle() async {
        while let task = reconciling { await task.value }
        await queue?.value
    }
    private func serial<T: Sendable>(_ body: @escaping @MainActor () async -> T) async -> T {
        await enqueue(body).value
    }
    @discardableResult
    private func enqueue<T: Sendable>(_ body: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = queue
        let task = Task { @MainActor in await previous?.value; return await body() }
        queue = Task { _ = await task.value }
        return task
    }
    private func reconcileStep() async -> Bool {
        let target = desired
        if meetingSuspended { return false }
        if !target.visible { guard isOpen else { return false }; await close(); return true }
        if !isOpen { await open(surface: target.surface); return true }
        guard target.surface != gate.surface else { return false }
        if let action = gate.show(target.surface) {
            await perform(action)
            // Leaving the typing surface mid-take: the words already final are written, not lost.
            if action == .abandon(.dictation) { finishDictationTake(waitingForWords: false) }
        }
        await cool(except: gate.surface)
        await warm(gate.surface)
        return true
    }

    private func open(surface: AudioRoute) async {
        isOpen = true; sessionNumber += 1
        // The keyboard is back in time: the take it hid in stays with it.
        heldTakeBound?.cancel(); heldTakeBound = nil
        gate = AudioGate(surface: surface); probe.cancel(); routeClosedAt = nil
        microphone.dictationAudio = { [weak self] pcm in await self?.sendDictation(pcm) }
        let warmConnection = self.warmConnection
        Task.detached { await warmConnection() }
        _ = await microphone.holdWarmInput()
        await warm(surface)
        Self.log.info("keyboard.session.open surface=\(surface.rawValue, privacy: .public) input=\(self.microphone.holdsWarmInput ? 1 : 0)")
    }

    /// How long a take end waits for the recognizer's last final words (a stop, and the keyboard hiding mid-take).
    static let takeEndWait = Duration.seconds(3)

    /// How long a take kept for the keyboard's return (#343) waits for a keyboard session to open again before it ends as a hide
    /// used to end it. An estimate, not measured: long enough to answer a message elsewhere and come back, short enough that a
    /// take the person walked away from is cleaned into History the same session.
    static let keyboardHoldLimit = Duration.seconds(10 * 60)

    private func close() async {
        cancelPreviewMic()
        // Hiding stops a take that is speaking like Stop does for the words already spoken: the recognizer finalizes what it
        // heard (bounded) before the route closes, so a sentence not yet final when the keyboard hid is not lost. Only audio
        // arriving after the hide is dropped (the route stops first). A debug replay is cut here too; it cannot prove the
        // real mic's tail, which only a spoken take on the phone does.
        if gate.route == .dictation || dictation.hasActiveTake || dictation.isReplaying {
            _ = gate.close()
            microphone.setRoute(.idle)
            await dictation.finalizeTake()
            await dictation.waitForFinish(timeout: Self.takeEndWait)
            routeClosedAt = now()
        }
        if let action = gate.abandon() { await perform(action) }
        isOpen = false; probe.cancel()
        // The take survives the hide (#343): a staged take with words not in the field yet is paused for the keyboard's return,
        // whose preview holds it again, and the next start continues it (`DictationRouteSink.suspendTake`), for up to
        // `keyboardHoldLimit`. Any other take ends as a stop would, in the background, so its final words are cleaned and written
        // to History.
        let earlierFinish = takeFinish; takeFinish = nil; takeGeneration += 1
        let sink = self.sink, closedSession = sessionNumber
        // The pipeline is reset only after this finish completed (bounded by the pipeline's own cleanup timeouts): a reset
        // first dropped the open run uncleaned. A keyboard that opened meanwhile owns the pipeline: it is not reset under
        // it, and its take waits behind the ending run like any take (`DictationPipeline.beginTake`). A run kept for the
        // keyboard is not reset either, and its lines keep counting so the continued run's keys stay unique, until its bound.
        pipelineFinish = Task { [weak self] in
            await earlierFinish?.value
            await sink.suspendTake()
            guard let self, !self.isOpen, self.sessionNumber == closedSession else { return }
            if self.speechRoute.holdsTakeForKeyboard { return self.boundHeldTake(closedSession: closedSession) }
            await self.resetClosedPipeline()
        }
        #if DEBUG || LEGATO_INTERNAL
        debugTakeOpen = false
        #endif
        reportedMagic = .off
        await closeDictation()
        speechRoute.resetRouting()
        microphone.dictationAudio = nil
        await microphone.endKeyboardSession()
        Self.log.info("keyboard.session.close")
    }

    /// No keyboard session holds the pipeline: its run and line count start over for the next one.
    private func resetClosedPipeline() async {
        dictation.resetSequence()
        await speechRoute.resetPipeline()
    }

    /// A take kept for the keyboard's return (#343) is held for `keyboardHoldLimit`. If no keyboard session opened by then, it ends
    /// as a hide used to end it: its open unit is cleaned and the take written to History (`finishTake`), and the pipeline is
    /// reset. A session that opens first cancels this (`open`).
    private func boundHeldTake(closedSession: Int) {
        heldTakeBound?.cancel()
        let sink = self.sink, sleep = holdSleep
        heldTakeBound = Task { [weak self] in
            do { try await sleep(Self.keyboardHoldLimit) } catch { return }
            guard !Task.isCancelled, let self, !self.isOpen, self.sessionNumber == closedSession else { return }
            Self.log.info("keyboard.session.held-take-expired")
            self.heldTakeBound = nil
            await sink.finishTake()
            guard !self.isOpen, self.sessionNumber == closedSession else { return }
            await self.resetClosedPipeline()
        }
    }

    private func warm(_ surface: AudioRoute) async {
        switch surface {
        case .dictation:
            openDictation()
            // Cleanup's connection and prompt cache are warm before the first spoken line needs them.
            let sink = self.sink
            Task { await sink.warm() }
        case .idle: break
        }
    }
    private func cool(except surface: AudioRoute) async {
        if surface != .dictation { await closeDictation() }
    }

    // MARK: Gate

    /// The mic key while the keyboard is open: opens the current surface's route, or finalizes the open
    /// one. `tapAt` is the keyboard's tap time. False when no input could be held (the keyboard hops).
    @discardableResult public func tap(at tapAt: Date? = nil) async -> Bool {
        if gate.route != .idle { await closeGate(); return true }
        return await openGate(tapAt: tapAt)
    }
    @discardableResult public func openGate(tapAt: Date? = nil) async -> Bool {
        await serial { [weak self] in await self?.performOpen(tapAt: tapAt) ?? false }
    }
    private func performOpen(tapAt: Date?, previewHold: KeyboardRequest.PreviewHold? = nil) async -> Bool {
        guard !VoiceEnrollmentController.shared.isBusy else { return false }
        if previewHold == nil, speechRoute.isFinishingPreviewHold { await takeFinish?.value }
        guard !meetingSuspended, !microphone.microphoneReserved, isOpen else { return false }
        guard gate.route == .idle else { return true }
        let tapped = now() - max(0, tapAt.map { Date().timeIntervalSince($0) } ?? 0)
        if !microphone.holdsWarmInput, !(await microphone.holdWarmInput()) { return false }
        if let previewHold, temporaryPreviewMic != previewHold || !desired.visible || meetingSuspended { return false }
        let surface = gate.surface
        let warmSince = dictation.liveSince
        probe.tapped(route: surface, at: tapped, warm: warmSince != nil,
                     idleS: warmSince.map { now() - max($0, routeClosedAt ?? $0) })
        _ = gate.tap()
        microphone.beginTakeBuffer(for: surface)
        // Before any chunk routes: the headset's mic for this take (the idle hold prefers the built-in one).
        await microphone.preferTakeInput()
        switch surface {
        case .dictation:
            // Temporary instruction audio leaves the original dictation run paused.
            if previewHold == nil {
                endDebugTake()
                speechRoute.beginTake()
            }
            await dictation.activate()
            if let previewHold, temporaryPreviewMic != previewHold || !desired.visible || meetingSuspended {
                _ = gate.close()
                microphone.setRoute(.idle)
                await dictation.abandonTake()
                await microphone.preferIdleInput()
                probe.cancel()
                return false
            }
            if let failure = microphone.takeBufferFailure {
                await dictation.abandonTake()
                microphone.discardTakeBuffer(); _ = gate.close(); probe.cancel()
                dictationNotice = failure.localizedDescription; dictationNoticeID += 1
                return true
            }
            guard dictation.hasActiveTake else {
                // No stream to talk to (no or unreachable Soniox): do not pretend to listen.
                microphone.discardTakeBuffer()
                _ = gate.close(); probe.cancel(); await microphone.preferIdleInput()
                dictationNotice = sonioxKey().isEmpty
                    ? "Add your Soniox key in the Legato app to dictate."
                    : "Can't reach Soniox. Check your connection and key, then try again."
                dictationNoticeID += 1
                return true
            }
            microphone.setRoute(.dictation)
        case .idle: break
        }
        probe.gateOpened(at: now())
        return true
    }
    /// Tap again: stop routing and finalize (after ~200 ms of silence, as Soniox recommends). The finalized
    /// stream ends in the background once its words are final; a held, unbilled connection waits for the next tap.
    public func closeGate(releasingMicrophone: Bool = false) async {
        await serial { [weak self] in
            guard let self else { return }
            self.cancelPreviewMic()
            let action = self.gate.close()
            await self.perform(action)
            if releasingMicrophone { await self.microphone.releaseMicrophone() }
        }
    }

    /// The keyboard's send (a tap on the preview): a staged take sends the words so far to the field now and keeps listening.
    /// Ignored without a take running; it needs no gate change, so it works from the background like Stop.
    public func sendNow(editPreview: Bool = false, preview: KeyboardRequest.PreviewAnchor? = nil, operationID: UUID? = nil) async {
        guard isOpen, canSend else { return }
        await speechRoute.sendNow(editPreview: editPreview, preview: preview, operationID: operationID)
    }

    public func handlePreviewHold(_ request: KeyboardRequest) {
        guard isOpen, !meetingSuspended, let hold = request.previewHold else { return }
        let cut = gate.route == .dictation || dictation.hasActiveTake || dictation.isReplaying
        switch request.command {
        case .beginPreviewHold where canSend:
            guard speechRoute.beginPreviewHold(hold, anchor: request.preview, cut: cut) else { return }
            if !cut, speechRoute.isPaused {
                temporaryPreviewMic = hold
                enqueue { [weak self] in
                    guard let self, temporaryPreviewMic == hold, gate.route == .idle,
                          desired.visible, !meetingSuspended else { return }
                    let accepted = await performOpen(tapAt: request.at, previewHold: hold)
                    guard temporaryPreviewMic == hold else { return }
                    if accepted, gate.route == .dictation {
                        previewInstructionReadyID = hold.id
                    } else {
                        temporaryPreviewMic = nil
                        speechRoute.endPreviewHold(hold, apply: false, cut: false)
                        if !accepted, desired.visible, !meetingSuspended {
                            dictationNotice = "Open Legato to start the microphone."
                            dictationNoticeID += 1
                        }
                    }
                }
            } else {
                previewInstructionReadyID = hold.id
            }
        case .releasePreviewHold, .cancelPreviewHold:
            let apply = request.command == .releasePreviewHold
            let wasReady = previewInstructionReadyID == hold.id
            if wasReady { previewInstructionReadyID = nil }
            if temporaryPreviewMic == hold {
                temporaryPreviewMic = nil
                if wasReady, gate.route == .dictation {
                    speechRoute.endPreviewHoldWithTake(hold, apply: apply)
                    microphone.setRoute(.idle)
                    enqueue { [weak self] in
                        guard let self, gate.route == .dictation else { return }
                        _ = gate.close()
                        routeClosedAt = now()
                        await dictation.finalizeTake()
                        finishDictationTake(waitingForWords: true, previewOnly: true)
                        await microphone.preferIdleInput()
                        probe.cancel()
                    }
                } else {
                    speechRoute.endPreviewHold(hold, apply: apply, cut: false)
                }
            } else {
                speechRoute.endPreviewHold(hold, apply: apply, cut: cut)
            }
        default: break
        }
    }

    private func cancelPreviewMic() {
        previewInstructionReadyID = nil
        guard let hold = temporaryPreviewMic else { return }
        temporaryPreviewMic = nil
        speechRoute.endPreviewHoldWithTake(hold, apply: false)
    }

    /// A take is running, or a staged one is paused with words waiting (Stop keeps them pending, #313).
    private var canSend: Bool {
        #if DEBUG || LEGATO_INTERNAL
        if debugTakeOpen { return true }
        #endif
        return gate.route == .dictation || dictation.hasActiveTake || dictation.isReplaying || speechRoute.isPaused
    }

    /// The keyboard's raw send (a swipe right on the preview): like `sendNow()`, but the words are typed as spoken, uncleaned.
    public func sendRawNow(preview: KeyboardRequest.PreviewAnchor? = nil) async {
        guard isOpen, canSend || preview != nil else { return }
        await speechRoute.sendRawNow(preview: preview)
    }

    /// The keyboard's clear (a swipe left on the preview): the words still in the preview are dropped, kept for a short undo.
    public func discardNow() async {
        guard isOpen, canSend else { return }
        await speechRoute.discardNow()
    }

    /// Takes the last clear back while its window is open. A window outlives a stop, so no take needs to be running.
    public func undoDiscardNow() async {
        guard isOpen else { return }
        await speechRoute.undoDiscardNow()
    }

    private func perform(_ action: AudioGate.Action) async {
        routeClosedAt = now()
        switch action {
        case .open: break
        case .finalize(.dictation):
            microphone.setRoute(.idle)
            await dictation.finalizeTake()
            finishDictationTake(waitingForWords: true, pausing: true)
        case .abandon(.dictation):
            microphone.setRoute(.idle)
            // Drop half-spoken words: close without finalizing. Delivered lines stay with the sink.
            await dictation.abandonTake()
        case .finalize(.idle), .abandon(.idle): microphone.setRoute(.idle)
        }
        // Closing (or abandoning) a take: back to the built-in mic so the headset leaves call mode.
        if case .open = action {} else { await microphone.preferIdleInput() }
        probe.cancel()
    }

    // MARK: Instruction mode

    /// The keyboard's presence reported the magic toggle: only a change acts on it.
    public func magicReported(_ toggle: MagicToggle) {
        guard isOpen, toggle != reportedMagic else { return }
        reportedMagic = toggle
        setMagic(toggle)
    }

    /// The magic toggle: on, speech from now on is an instruction; off, the instruction runs once its last words are
    /// through. Words on their way when it changes keep the mode they were spoken in (the stream is cut first).
    public func setMagic(_ toggle: MagicToggle) {
        guard isOpen, !meetingSuspended else { return }
        let cut = gate.route == .dictation || dictation.hasActiveTake || dictation.isReplaying
        speechRoute.setMagic(toggle.isOn, cut: cut)
    }

    /// A tap on the instruction strip.
    public func handle(_ intent: InstructionIntent) { instruction.handle(intent) }

    // MARK: Dictation route

    private func openDictation() { dictation.open() }
    /// Ends a take: after its last words (bounded), the sink cleans and writes it. Ends run in take order, and a later
    /// stop never cancels an earlier take's end (that take would never complete); only closing the session does.
    /// `pausing`: the mic key's Stop; a staged take with words waiting stays open (`DictationRouteSink.pauseTake`).
    private func finishDictationTake(waitingForWords: Bool, pausing: Bool = false, previewOnly: Bool = false) {
        let dictation = self.dictation, sink = self.sink
        let previous = takeFinish, generation = takeGeneration
        takeFinish = Task { [weak self] in
            if waitingForWords { await dictation.waitForFinish(timeout: Self.takeEndWait) }
            await previous?.value
            guard !Task.isCancelled, self?.takeGeneration == generation else { return }
            self?.speechRoute.finishPreviewHold()
            if previewOnly { return }
            if pausing { await sink.pauseTake() } else { await sink.finishTake() }
        }
    }
    private func closeDictation() async { await dictation.close() }
    /// A take the bridge's lines began (`dictation-debug-line`) and no `dictation-debug-stop` ended: it ends now, as its
    /// stop would, before the mic key or a replay begins a take. Otherwise that take's speech waits behind the line's run
    /// until a stop, and its own stop ends the line's run instead (device run 4: a whole replay typed only after its end,
    /// behind a key pressed right after speech).
    private func endDebugTake() {
        #if DEBUG || LEGATO_INTERNAL
        guard debugTakeOpen else { return }
        dictation.debugTail("")
        debugTakeOpen = false
        finishDictationTake(waitingForWords: false)
        #endif
    }
    private func sendDictation(_ pcm: Data) async {
        guard gate.route == .dictation else { return }
        if let rate = microphone.routedAudioAt { probe.audioRouted(at: rate) }
        await dictation.send(pcm)
    }

    #if DEBUG || LEGATO_INTERNAL
    /// Debug bridge: a finalized line enters the dictation route exactly where a Soniox segment does
    /// (the sink), so cleanup, the link and keyboard typing run for real. Requires the open dictation surface.
    /// The first line or tail after a stop begins a take, as the mic key does before real speech.
    public func debugDictationLine(_ text: String) async throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { throw DebugDictationError.empty }
        beginDebugTake()
        guard await dictation.debugLine(text) else { throw DebugDictationError.empty }
    }
    /// Debug bridge: sets (or with empty text clears) the dictation route's live partial.
    public func debugDictationTail(_ text: String) throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { beginDebugTake() }
        dictation.debugTail(text)
    }
    /// Debug bridge: a pause in speech as the recognizer reports it (an endpoint), without a microphone: a manual run
    /// cleans its open unit ahead (speculation), as after a real pause.
    public func debugDictationEndpoint() throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        sink.boundary("endpoint")
    }
    /// Debug bridge: ends the take as the mic key's stop does (no microphone is involved), so the held take is
    /// cleaned and written now. The next line begins a new take.
    public func debugDictationStop() throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        dictation.debugTail("")
        debugTakeOpen = false
        finishDictationTake(waitingForWords: false)
    }
    private func beginDebugTake() {
        guard !debugTakeOpen else { return }
        debugTakeOpen = true
        speechRoute.beginTake()
    }
    /// Debug bridge: replays a recorded Soniox token timeline into the dictation route (no microphone), then ends the
    /// take as the mic key's stop does. Returns when the take is written.
    public func debugDictationReplay(_ timeline: DictationReplayTimeline, speed: Double = 1, pcm: DictationReplayPCM? = nil) async throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        endDebugTake()
        speechRoute.beginTake()
        try await dictation.debugReplay(timeline, speed: speed, pcm: pcm)
        try Task.checkCancellation()
        await dictation.waitForFinish(timeout: Self.takeEndWait)
        try Task.checkCancellation()
        await sink.finishTake()
    }
    /// Joins only the synthetic input clock; an already-started downstream cleanup retains its own lifetime.
    public func cancelDebugDictationReplay() async { await dictation.cancelDebugReplay() }
    /// Debug bridge: the magic toggle as if the keyboard set it (`off`, `latched`, `held`); it stays until either changes it.
    public func debugMagic(_ toggle: MagicToggle) throws {
        guard isOpen, gate.surface == .dictation else { throw DebugDictationError.notOnDictationSurface }
        setMagic(toggle)
    }
    public enum DebugDictationError: Error, CustomStringConvertible, Sendable {
        case notOnDictationSurface, empty
        public var description: String {
            switch self {
            case .notOnDictationSurface: "Keyboard session is not open on the ABC dictation surface."
            case .empty: "Empty dictation text."
            }
        }
    }
    #endif

    // MARK: Probe

    private func observeTail(_ text: String, route: AudioRoute) {
        if let audio = microphone.routedAudioAt { probe.audioRouted(at: audio) }
        guard let result = probe.tail(text, route: route, at: now()) else { return }
        probes.append(result)
        if probes.count > 20 { probes.removeFirst(probes.count - 20) }
        Self.log.info("probe.tap.tail route=\(result.route.rawValue, privacy: .public) warm=\(result.warm ? 1 : 0) idleS=\(result.idleS ?? -1) tapToGateMs=\(result.tapToGateMs) tapToAudioMs=\(result.tapToAudioMs ?? -1) tapToTailMs=\(result.tapToTailMs)")
    }

    public var diagnostics: [String: Any] {
        ["open": isOpen, "surface": gate.surface.rawValue, "route": gate.route.rawValue, "speechMode": speechRoute.speechMode.rawValue,
         "dictationStreamLive": dictation.isLive, "dictationReconnects": dictation.reconnects,
         "probes": probes.map(\.fields)]
    }

    /// Establishes TLS/HTTP2 to the Messages API on the shared session the cleanup and writer clients use.
    /// A credential-free HEAD: no key leaves the device and nothing is billed.
    public nonisolated static func warmClaudeConnection() async {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        _ = try? await MessagesStream.session.data(for: request)
    }
}

#if DEBUG || LEGATO_INTERNAL
private actor OfflineKeyboardSocket: SonioxSocket {
    func connect(request: URLRequest) async throws { throw CancellationError() }
    func send(_ frame: SonioxFrame) async throws { throw CancellationError() }
    func receive() async throws -> SonioxFrame { throw CancellationError() }
    func close() async {}
}
#endif

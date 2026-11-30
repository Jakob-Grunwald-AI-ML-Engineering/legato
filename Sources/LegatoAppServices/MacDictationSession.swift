import Foundation
import Observation
import os
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoSoniox
import LegatoKeyboardCore

/// The Mac dictation hotkey's session: it types straight into the focused field, and it never shares speech with
/// the composer (own microphone source, own Room and Soniox connection through `DictationEngine`).
///
/// Idle, the app holds the engine's Soniox connection (authenticated, upgraded, no start request, so unbilled)
/// and a credential-free connection to the Messages API, so the hotkey only has to open the microphone and
/// send the start request. A session runs hotkey press → hotkey press (or release, push-to-talk):
/// `start` resets the cleanup context (previous lines, text before the cursor), opens the microphone and the take;
/// finalized lines go through `DictationPipeline` (cleanup-only Haiku, ordered, raw on failure or after 2.5 s)
/// and are handed to `deliver` strictly in speaking order. `stop` finalizes and returns once the last line
/// was delivered.
@MainActor @Observable public final class MacDictationSession {
    public enum Phase: String, Sendable, Equatable { case idle, starting, listening, finishing }
    public private(set) var phase = Phase.idle
    /// The last thing that kept dictation from starting or working; `noticeID` changes with every new one.
    public private(set) var notice: String?
    public private(set) var noticeID = 0
    /// The voice notice posted during the current take's start (the saved voice needs updating), if any.
    private var voiceNotice: String?
    /// The live line (Soniox partials not yet final).
    public var tail: String { engine.tail }
    public var voiceIsolationStatus: String? { phase == .listening ? engine.voiceIsolationStatus : nil }
    public var isActive: Bool { phase != .idle }
    @ObservationIgnored public let pipeline: DictationPipeline
    public let instruction: InstructionSession
    public let composer: MacComposerDraft?
    public var isActivityInteractive: Bool {
        guard let composer, composer.dismissal == nil else { return false }
        return isActive || !composer.isEmpty
    }
    public var canUndoDiscard: Bool { !discardingDraft && composer?.canUndoDiscard == true }
    public struct DraftInsertion {
        let isPrivate: Bool
        let deliver: @MainActor (String) async -> Bool

        public init(isPrivate: Bool = false, deliver: @escaping @MainActor (String) async -> Bool) {
            self.isPrivate = isPrivate
            self.deliver = deliver
        }
    }
    /// Captures delivery ownership on Insert, before finalizing speech or saving the draft.
    @ObservationIgnored public var prepareDraftInsertion: @MainActor () -> DraftInsertion = { .init { _ in false } }
    private var discardingDraft = false
    @ObservationIgnored private var draftActionGeneration = 0
    public var speechMode: SpeechMode { speechRoute.speechMode }
    @ObservationIgnored private let speechRoute: DictationRouteSession
    @ObservationIgnored private var magicOwnsTake = false
    @ObservationIgnored public var onMagicBegin: @MainActor () -> Void = {}
    public static var offlineFixture: Bool {
        #if DEBUG || LEGATO_INTERNAL
        UserDefaults.standard.bool(forKey: "LegatoOfflineFixture")
        #else
        false
        #endif
    }
    var engine: DictationEngine { speechRoute.engine }
    @ObservationIgnored private let mic: any AudioSource
    #if DEBUG || LEGATO_INTERNAL
    public func debugRecognitionTerms() async -> [String] { await engine.recognitionConfig().terms }
    #endif
    @ObservationIgnored private let sonioxKey: @MainActor () -> String
    @ObservationIgnored private let claudeKey: @MainActor () -> Bool
    @ObservationIgnored private let warmConnection: @Sendable () async -> Void
    @ObservationIgnored private let settleTimeout: Duration
    @ObservationIgnored private var audioTask: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var pendingStop = false
    @ObservationIgnored private var debugSession = false
    @ObservationIgnored private var lastWarm: Date?
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var delivered = -1
    @ObservationIgnored private var held = false
    /// A failed take's partial text sits in the field until Retry / Insert as-is retracts it.
    @ObservationIgnored private var stalled: (session: String, sequence: Int)?
    /// Where finished lines go (the focused field); called one line at a time, in speaking order.
    @ObservationIgnored public var deliver: @MainActor (String) async -> Void = { _ in }
    @ObservationIgnored public var onDeliverySource: @MainActor (_ id: String, _ raw: String, _ text: String) -> Void = { _, _, _ in }
    /// Types one take that is still being cleaned (whole-take modes): `poll` returns its state as it grows; returns
    /// true when the take was left open because its cleanup failed (nothing more will come until the user chooses).
    @ObservationIgnored public var deliverStream: (@MainActor (_ poll: @MainActor () -> DictationSnapshotState?) async -> Bool)?
    /// Takes the stalled take's partial text back out of the field (Retry / Insert as-is).
    @ObservationIgnored public var retractStream: (@MainActor () async -> Void)?
    /// Before a session begins: let the field in front become readable (an app building its Accessibility tree).
    @ObservationIgnored public var onPrepare: @MainActor () async -> Void = {}
    /// A new session begins (capture the target field).
    @ObservationIgnored public var onBegin: @MainActor () -> Void = {}
    /// A new take resumes an existing draft. Its presentation anchor stays where the draft opened.
    @ObservationIgnored public var onResumeDraft: @MainActor () -> Void = {}
    /// The session's last line was delivered (settle anything held back).
    @ObservationIgnored public var onEnd: @MainActor () async -> Void = {}
    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "mac-dictation")
    private static let warmInterval: TimeInterval = 240

    public init(pipeline: DictationPipeline, instruction: InstructionSession? = nil, microphone: any AudioSource, vocabularyURL: URL,
                composer: MacComposerDraft? = nil,
                sonioxKey: @escaping @MainActor () -> String = { SonioxKey.current() },
                claudeKey: @escaping @MainActor () -> Bool = { ((try? KeychainKeyStore().apiKey()) ?? nil)?.isEmpty == false },
                makeSocket: @escaping @Sendable () -> any SonioxSocket = { URLSessionSonioxSocket() },
                warmConnection: @escaping @Sendable () async -> Void = { await KeyboardSession.warmClaudeConnection() },
                settleTimeout: Duration = .seconds(4)) {
        self.pipeline = pipeline; mic = microphone; self.sonioxKey = sonioxKey; self.claudeKey = claudeKey
        self.warmConnection = warmConnection; self.settleTimeout = settleTimeout
        self.instruction = instruction ?? InstructionSession(vocabularyURL: vocabularyURL)
        self.composer = composer
        let sink: any DictationRouteSink = composer.map { $0 as any DictationRouteSink } ?? pipeline
        speechRoute = DictationRouteSession(sink: sink, instruction: self.instruction, sonioxKey: sonioxKey,
                                           makeSocket: makeSocket, vocabularyURL: vocabularyURL)
        if let composer {
            composer.topicContext = { [weak pipeline] since in pipeline?.vocabularyTopicContext(since: since) ?? .init() }
            composer.recentContext = { [weak pipeline] in pipeline?.backgroundText ?? "" }
            self.instruction.onDraftInstruction = { [weak composer, weak pipeline] instruction in
                guard let pipeline else { return }
                composer?.correct(using: pipeline, instructions: instruction)
            }
            // "Clean as I speak": chunk passes clean through the pipeline; none while an instruction is spoken or in a private field.
            composer.cleanChunk = { [weak pipeline] lineID, raw, before, earlier in
                await pipeline?.cleanDraftChunk(lineID: lineID, raw: raw, before: before, earlier: earlier)
            }
            composer.diagnostics = { [weak pipeline] event, fields in pipeline?.diagnostics?(event, fields) }
        }
        pipeline.onChange = { [weak self] in self?.drain() }
        speechRoute.afterDictationSettled = { [weak self] in await self?.drainNow() }
        composer?.passesHeld = { [weak self] in
            guard let self else { return nil }
            if self.speechMode == .instruction { return "instruction" }
            return self.pipeline.keepsTakes() ? nil : "private"
        }
        engine.onNotice = { [weak self] text in self?.voiceNotice = text; self?.post(text) }
    }

    /// Holds the Soniox connection and the Claude connection while the app runs and keys exist. Cheap to call
    /// often: an open route only re-warms a missing connection, and the Claude HEAD is throttled.
    public func ensureWarm() {
        guard !Self.offlineFixture else { return }
        guard !sonioxKey().isEmpty else { return }
        guard phase == .idle || phase == .listening || engine.isOpen else { return }
        engine.open()
        if lastWarm.map({ Date().timeIntervalSince($0) >= Self.warmInterval }) ?? true {
            lastWarm = Date()
            let warm = warmConnection
            Task.detached { await warm() }
        }
    }
    public var isWarm: Bool { engine.isLive }

    // MARK: Session

    /// Starts dictating. False (with a `notice`) when it cannot.
    @discardableResult public func start() async -> Bool {
        guard composer?.isInserting != true, !discardingDraft else { return false }
        #if DEBUG || LEGATO_INTERNAL
        if Self.offlineFixture { try? await beginDebugIfIdle(); return phase == .listening }
        #endif
        guard !VoiceEnrollmentController.shared.isBusy else { post("Finish or cancel voice profile setup first."); return false }
        await stopTask?.value
        guard composer?.isInserting != true, !discardingDraft else { return false }
        guard !VoiceEnrollmentController.shared.isBusy else { post("Finish or cancel voice profile setup first."); return false }
        guard phase == .idle else { return phase == .listening }
        phase = .starting; pendingStop = false; voiceNotice = nil
        guard !sonioxKey().isEmpty else {
            phase = .idle
            post("Add your Soniox key in Legato Settings to dictate.")
            return false
        }
        await beginContext()
        let audio: AsyncStream<AudioChunk>
        do { audio = try await mic.start(format: .init(sampleRate: 16000, channelCount: 1)) }
        catch {
            composer?.acceptingSpeech = false
            phase = .idle
            post("Can't use the microphone. Allow Legato in System Settings, Privacy & Security, Microphone.")
            Self.log.error("mac.dictation.mic.failed \(String(describing: error), privacy: .public)")
            return false
        }
        await engine.activate()
        guard engine.hasActiveTake else {
            await mic.stop()
            composer?.acceptingSpeech = false
            phase = .idle
            engine.open()
            post("Can't reach Soniox. Check your connection and key, then try again.")
            return false
        }
        phase = .listening
        // One notice shows at a time: a voice notice from this take's start outranks the Claude key hint.
        if !claudeKey(), voiceNotice == nil { post(composer == nil ? "No Claude key: lines are typed as heard. Add it in Legato Settings." : "Add a Claude key in Settings to use Magic.") }
        let engine = self.engine
        audioTask = Task {
            var converter = PCM16Converter()
            for await chunk in audio {
                guard !Task.isCancelled, let pcm = try? converter.convert(chunk) else { continue }
                await engine.send(pcm)
            }
        }
        if composer == nil { Task { await pipeline.warm() } }
        if pendingStop { pendingStop = false; await stop() }
        return true
    }

    /// Finalizes what was heard, delivers the remaining lines, then idles. A stop during `start` waits for it.
    public func stop() async {
        if phase == .starting { pendingStop = true; return }
        guard phase == .listening else { return }
        if let stopTask { await stopTask.value; return }
        phase = .finishing
        updateAutoSend()
        let task = Task { await self.finishSession() }
        stopTask = task
        await task.value
    }
    private func finishSession() async {
        if debugSession {
            debugSession = false
        } else {
            await mic.stop()
            await audioTask?.value; audioTask = nil
            await engine.finalizeTake()
            if composer != nil { await engine.settleComposerSpeech(timeout: .seconds(3)) }
            else { await engine.waitForFinish(timeout: .seconds(3)) }
        }
        speechRoute.finishModes()
        if let composer {
            // Pause never inserts: the draft stays, and in chunk mode the words no pass saw are cleaned now.
            composer.finishSpeech()
            await onEnd()
            phase = .idle
            stopTask = nil
            return
        }
        _ = await pipeline.settle(timeout: settleTimeout)
        // The whole take (on stop, or what the pause timer has not sent yet) is cleaned and written once, here.
        // The cleanup bounds itself (a timeout per attempt, one retry); a failure leaves the raw text held for the user.
        await pipeline.finishTake()
        await drainNow()
        await onEnd()
        phase = .idle
        stopTask = nil
        updateAutoSend()
    }

    /// The hotkey is held (push-to-talk): release is the send, so the pause timer stays quiet. Taps and the
    /// debug bridge are not held.
    public func setHeld(_ held: Bool) { self.held = held; updateAutoSend() }
    /// No automatic send while the key is held or while stopping (stop sends the take itself).
    private func updateAutoSend() { pipeline.setAutoSendSuppressed(held || phase == .finishing) }

    /// A chord after the hotkey started the run: drop the take and the half-spoken words. Lines already typed stay.
    public func cancel() async {
        await stopTask?.value
        guard phase != .idle else { return }
        pendingStop = false
        debugSession = false
        await mic.stop()
        audioTask?.cancel(); audioTask = nil
        await engine.abandonTake()
        await speechRoute.reset()
        delivered = -1; stalled = nil
        phase = .idle
        ensureWarm()
    }

    /// Start of a session: the previous session's lines are written first, then the cleanup context starts empty.
    private func beginContext() async {
        if let composer {
            if composer.isEmpty {
                composer.startNewDestination()
                await onPrepare()
                onBegin()
            } else {
                onResumeDraft()
            }
            composer.beginSpeech()
            composer.needsFreshBoundary = false
            engine.resetSequence()
            if notice != nil { notice = nil; noticeID += 1 }
            if !Self.offlineFixture { engine.open() }
            return
        }
        _ = await pipeline.settle(timeout: settleTimeout)
        await drainNow()
        await pipeline.reset(keepFailedTake: true)
        instruction.reset()
        delivered = -1; stalled = nil
        engine.resetSequence()
        if notice != nil { notice = nil; noticeID += 1 }
        if !Self.offlineFixture { engine.open() }
        await onPrepare()
        onBegin()
    }

    func post(_ text: String) {
        notice = text; noticeID += 1
        Self.log.info("mac.dictation.notice")
    }
    /// A notice from the delivery side (clipboard fallback, no field).
    public func report(_ text: String) { post(text) }

    /// Magic reuses an active microphone; starting Magic from idle opens a take of its own.
    public func startMagic() async -> Bool {
        if let composer {
            guard !composer.isEmpty, !composer.isCorrecting, composer.dismissal == nil,
                  pipeline.keepsTakes(), composer.onCut == nil else { return false }
        }
        guard speechMode != .instruction else { return true }
        magicOwnsTake = !isActive
        if magicOwnsTake, !(await start()) { return false }
        guard phase == .listening else { return false }
        if composer != nil, !pipeline.keepsTakes() {
            if magicOwnsTake { magicOwnsTake = false; await stop() }
            return false
        }
        onMagicBegin()
        setMagic(true)
        return true
    }
    public func endMagic(discard: Bool = false) async {
        guard speechMode == .instruction else { return }
        if discard { speechRoute.discardCurrentInstruction() }
        if magicOwnsTake { magicOwnsTake = false; await stop() }
        else { setMagic(false) }
    }
    private func setMagic(_ enabled: Bool) {
        speechRoute.setMagic(enabled, cut: !debugSession && engine.hasActiveTake)
    }

    // MARK: Composer actions

    public func magicDraft() async {
        guard let composer, !composer.isCorrecting, composer.dismissal == nil,
              speechMode == .dictation, composer.onCut == nil, !composer.isEmpty, phase != .starting else { return }
        let generation = draftActionGeneration
        if let stopTask { await stopTask.value }
        guard generation == draftActionGeneration, !composer.isInserting, !composer.isCorrecting else { return }
        if phase == .listening, !debugSession {
            guard !composer.needsFreshBoundary else {
                composer.message = "Stop dictation, then press Magic to include the final words."
                return
            }
            // Finalize only this speech boundary; the mic keeps listening for the next words.
            let cut = await composer.finalizeForMagic { await self.engine.finalizeChunk() }
            guard cut else {
                composer.needsFreshBoundary = true
                if generation == draftActionGeneration { composer.message = "The words are still arriving. Stop dictation, then press Magic." }
                return
            }
        } else if debugSession { composer.sealTail() }
        guard generation == draftActionGeneration, !discardingDraft else { return }
        composer.correct(using: pipeline, instructions: nil)
    }

    @discardableResult
    public func insertDraft(after instructionTransition: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard let composer, !composer.isEmpty, !composer.isCorrecting, !composer.isInserting, !discardingDraft,
              composer.dismissal == nil,
              instructionTransition != nil || (speechMode == .dictation && phase != .starting) else { return nil }
        let insertion = prepareDraftInsertion()
        draftActionGeneration += 1
        composer.isInserting = true
        if instructionTransition == nil { composer.dismissal = .insert }
        return Task {
            defer { composer.isInserting = false }
            if let instructionTransition {
                await instructionTransition.value
                // Let a finishing instruction update the draft before deciding whether Insert can proceed.
                guard speechMode == .dictation, phase != .starting, !composer.isCorrecting, !composer.isEmpty else { return }
                composer.dismissal = .insert
            }
            if let stopTask { await stopTask.value } else { await stop() }
            let text = composer.text
            guard !text.isEmpty else { return }
            if !insertion.isPrivate {
                do {
                    try await pipeline.recordDraft(id: composer.documentID, raw: composer.original, text: text, recognitionHints: composer.recognitionHints.sorted())
                } catch {
                    Self.log.error("mac.dictation.history.failed")
                    composer.message = "Couldn’t save to History. Try Insert again or discard the draft."
                    composer.dismissal = nil
                    return
                }
            }
            _ = await insertion.deliver(text)
            composer.clear()
        }
    }

    public func discardDraft() async {
        guard let composer, isActivityInteractive, !composer.isInserting, phase != .starting else { return }
        discardingDraft = true
        defer { discardingDraft = false }
        draftActionGeneration += 1
        composer.discard()
        instruction.reset()
        magicOwnsTake = false
        await cancel()
        composer.startUndoWindow()
    }

    public func undoDiscard() {
        guard canUndoDiscard else { return }
        composer?.undo()
    }

    // MARK: Delivery

    /// The outbox is written to the field in order; each acknowledged line leaves it.
    private func drain() {
        guard !draining else { return }
        Task { await drainNow() }
    }
    private func drainNow() async {
        while draining { try? await Task.sleep(for: .milliseconds(5)) }
        draining = true; defer { draining = false }
        await settleStalled()
        while let next = pipeline.outbox.first(where: { $0.sequence > delivered }) {
            let session = pipeline.sessionID
            delivered = next.sequence
            if next.isTake, let deliverStream {
                // A take streams: the writer follows its growing delivery until it is final (or stalls).
                let sequence = next.sequence, pipeline = self.pipeline
                let stalledHere = await deliverStream {
                    guard pipeline.sessionID == session, let entry = pipeline.outbox.first(where: { $0.sequence == sequence }) else { return nil }
                    return .init(snapshot: pipeline.snapshot(for: entry), stalled: entry.failed && !entry.final && !entry.retracted,
                                 retracted: entry.retracted)
                }
                if stalledHere { stalled = (session, sequence); continue }
            } else {
                await deliver(next.text)
            }
            if let final = pipeline.outbox.first(where: { $0.sequence == next.sequence }), final.final, !final.retracted {
                onDeliverySource(final.lineID, final.raw, final.text)
            }
            pipeline.acknowledge(sessionID: session, upTo: next.sequence)
        }
    }

    /// A failed take left its partial text open: once the user retracted it (Retry / Insert as-is) it is erased and
    /// the delivery acknowledged; a delivery that ended otherwise (discarded, reset) is just acknowledged.
    private func settleStalled() async {
        guard let held = stalled else { return }
        guard held.session == pipeline.sessionID,
              let entry = pipeline.outbox.first(where: { $0.sequence == held.sequence }) else { stalled = nil; return }
        guard entry.retracted || entry.final else { return }
        stalled = nil
        if entry.retracted { await retractStream?() }
        pipeline.acknowledge(sessionID: held.session, upTo: held.sequence)
    }

    // MARK: Debug

    #if DEBUG || LEGATO_INTERNAL
    /// Debug bridge: a finalized line enters the route where a Soniox segment does (cleanup, field writing run for
    /// real). Without a running session this begins a microphone-free one, so acceptance needs no keys or speech.
    public func debugLine(_ text: String) async throws {
        guard !discardingDraft, composer?.isInserting != true else { return }
        try await beginDebugIfIdle()
        guard await engine.debugLine(text) else { throw DebugError.empty }
    }
    public func debugTail(_ text: String) async throws {
        guard !discardingDraft, composer?.isInserting != true else { return }
        try await beginDebugIfIdle()
        engine.debugTail(text)
    }
    public func debugStop() async {
        guard debugSession else { return }
        // A partial is not finalized speech; fixtures provide final lines explicitly.
        engine.debugTail("")
        await stop()
    }
    private func beginDebugIfIdle() async throws {
        guard phase == .idle else { return }
        await stopTask?.value
        phase = .starting
        await beginContext()
        debugSession = true
        phase = .listening
    }
    public enum DebugError: Error, CustomStringConvertible, Sendable {
        case empty
        public var description: String { "Empty dictation text." }
    }
    public var debugState: [String: Any] {
        ["phase": phase.rawValue, "speechMode": speechMode.rawValue, "instruction": instruction.debugState, "tail": tail, "notice": notice ?? "", "noticeID": noticeID, "warm": engine.isLive,
         "pending": pipeline.pending, "outbox": pipeline.outbox.count, "fallbacks": pipeline.fallbacks, "debugSession": debugSession,
         "delivered": delivered, "sessionID": pipeline.sessionID]
            .merging(pipeline.takeState) { $1 }
    }
    #endif
}

import AVFoundation
import Foundation
#if os(macOS)
import AppKit
#endif
import Observation
import Synchronization
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoSoniox
import LegatoVoiceIdentity

/// One row of the settings list: a setting (a place or situation, only a name) and the microphones it was recorded on.
public struct VoiceSituationRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isCustom: Bool
    /// Display names of the routes recorded for this setting, oldest first.
    public let routes: [String]
    public let lastRecorded: Date?
    public var isRecorded: Bool { lastRecorded != nil }
    /// "AirPods Pro · iPhone Microphone", or "Not recorded yet".
    public var detail: String { routes.isEmpty ? "Not recorded yet" : routes.joined(separator: " · ") }
}

/// What the guided recording sheet shows; it changes only from step to step. The fast-changing progress and
/// countdown live in ``VoiceCaptureMeter``, so they redraw only the views that show them.
public struct VoiceGuide: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Downloading the model or asking for the microphone (`status`).
        case preparing
        /// The first sentence is shown; recording starts when the user presses Start.
        case ready
        /// Start was pressed and the microphone is starting.
        case starting
        case reading, quiet
        /// The recording sounds unlike the saved voice: the sheet asks (`status`) before saving, Record again or Keep it.
        case confirmVoice
        /// Computing and saving the profile (`status`).
        case saving
        /// The outcome is `status`.
        case saved, failed
    }
    public var title: String
    public var isFirstSetup: Bool
    public var phase: Phase = .preparing
    /// The status while preparing or saving; the outcome once saved or failed.
    public var status: String
    /// The sentence to read: the first one before Start, then the current one.
    public var prompt: String?
    public var sentence = 1
    public var sentenceCount = 0
    /// The quiet pause being held (1-based), and how many the recording has.
    public var pause = 0
    public var pauseCount = 0
    /// The script step on screen; Next sentence applies to this step only.
    public var step = 0
    /// Shown when a sentence takes long or the reader stopped part way: read it aloud, or press Next sentence when done.
    public var hint: VoiceCaptureSchedule.Hint?
    /// Set when the dictation engine cannot follow the reading: the calm note under the sentence
    /// (``VoiceSetupCopy/notFollowing(_:)``), and sentences move on only with Next sentence.
    public var notFollowing: String?
    public var routeName: String?
    public var isActive: Bool { phase != .saved && phase != .failed }
    /// Under the step: the pause during a quiet pause, the sentence while reading.
    public var stepLabel: String {
        phase == .quiet ? VoiceSetupCopy.pause(pause, of: pauseCount) : VoiceSetupCopy.sentence(sentence, of: sentenceCount)
    }
    public var introduction: String { VoiceSetupCopy.introduction(firstSetup: isFirstSetup) }
}

/// The progress of a guided recording, updated about ten times a second while it runs.
@MainActor @Observable public final class VoiceCaptureMeter {
    public private(set) var progress = 0.0
    /// The share of the current sentence's words heard; never moves without them.
    public private(set) var wordProgress = 0.0
    public private(set) var quietRemaining = 0
    /// Assigns only what changed visibly, so an unchanged value redraws nothing.
    func show(progress: Double, wordProgress: Double, quietRemaining: Int) {
        if progress != self.progress, abs(progress - self.progress) >= 0.005 || progress == 0 || progress == 1 { self.progress = progress }
        if wordProgress != self.wordProgress { self.wordProgress = wordProgress }
        if quietRemaining != self.quietRemaining { self.quietRemaining = quietRemaining }
    }
}

/// An outcome shown next to what the user acted on; the next action clears it. Recording outcomes are shown in the
/// recording sheet instead.
public struct VoiceNotice: Equatable, Sendable {
    public enum Place: Sendable { case voice, settings, recordings }
    public var place: Place
    public var text: String
}

/// Collects a guided recording off the main actor: the microphone's chunks go straight into the samples and the
/// schedule, so a busy main thread neither drops audio nor slows the recording's clock. The main actor reads a
/// snapshot about ten times a second, shows a new step and then marks it shown, so the step's audio starts when
/// the reader can see it. The recording counts as stalled only when no audio arrived for `stallSeconds`: the
/// schedule runs on audio time, so wall time alone never ends it. It overruns at the schedule's generous cap.
final class VoiceCaptureRecorder: Sendable {
    enum State: Equatable, Sendable { case running, finished, stalled, ended, overrun }
    struct Snapshot: Equatable, Sendable {
        var state: State
        var stepIndex: Int
        var sentence: Int
        var pause: Int
        var progress: Double
        /// The share of the sentence's words heard; nil without the engine (manual pacing).
        var wordProgress: Double?
        var quietRemaining: Int
        var hint: VoiceCaptureSchedule.Hint?
        /// Why the engine cannot follow the reading (manual pacing), in the dictation error's words.
        var notFollowing: String?
    }
    /// What a finished (or capped) recording holds.
    struct Result: Sendable {
        var samples: [Float]
        var intervals: [VoiceRecordingInterval]
        /// 1-based numbers of the sentences labelled as read.
        var readSentences: [Int]
        var readingSeconds: Double
        /// The audio the profile is computed from, one group per sentence read (``VoiceCaptureSchedule/enrollmentParts``).
        var enrollment: [[VoiceRecordingInterval]]
        /// Seconds of that audio: what the minimum reading for a profile counts.
        var enrollmentSeconds: Double
        /// It stopped at the cap before its last step.
        var overrun: Bool
    }
    private struct Box {
        var schedule: VoiceCaptureSchedule
        var samples: [Float]
        var lastAudio: Double
        var ended = false
        var notFollowing: String?
    }
    private let box: Mutex<Box>
    private let clock: @Sendable () -> Double
    let stallSeconds: Double

    init(script: VoiceReadingScript, sampleRate: Double = 16000, stallSeconds: Double = 6,
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        var samples: [Float] = []
        samples.reserveCapacity(Int((script.steps.reduce(0) { $0 + $1.maximumSeconds } + 10) * sampleRate))
        box = Mutex(Box(schedule: VoiceCaptureSchedule(script: script, sampleRate: sampleRate), samples: samples, lastAudio: clock()))
        self.clock = clock; self.stallSeconds = stallSeconds
    }

    /// Takes a chunk into the recording; false once the script is finished (later audio is not part of it).
    @discardableResult
    func append(_ chunk: [Float]) -> Bool { take(chunk).running }
    /// Takes a chunk into the recording: the samples taken (for the engine that follows the reading), and whether the
    /// recording still runs.
    func take(_ chunk: [Float]) -> (samples: ArraySlice<Float>, running: Bool) {
        let now = clock()
        return box.withLock { box in
            let taken = box.schedule.consume(chunk)
            box.samples.append(contentsOf: chunk.prefix(taken))
            box.lastAudio = now
            return (chunk.prefix(taken), !box.schedule.isFinished && !box.schedule.isOverrun)
        }
    }
    /// The sheet shows `step` now.
    func markShown(step: Int) { box.withLock { $0.schedule.markShown(step: step) } }
    /// Next sentence, pressed while `step` was on screen.
    func requestAdvance(step: Int) { box.withLock { $0.schedule.requestAdvance(step: step) } }
    /// An answer of the engine that follows the reading.
    func hear(_ update: VoiceHeardUpdate) { box.withLock { $0.schedule.hear(update) } }
    /// The engine cannot follow (`reason`): from now on sentences end on Next sentence.
    func followAlongLost(reason: String) {
        box.withLock { box in
            guard box.notFollowing == nil else { return }
            box.notFollowing = reason
            box.schedule.followAlongLost()
        }
    }
    /// The microphone's stream ended.
    func markEnded() { box.withLock { $0.ended = true } }

    func snapshot() -> Snapshot {
        let now = clock()
        return box.withLock { box in
            let schedule = box.schedule
            let state: State = schedule.isFinished ? .finished : schedule.isOverrun ? .overrun : box.ended ? .ended
                : now - box.lastAudio > stallSeconds ? .stalled : .running
            return Snapshot(state: state, stepIndex: schedule.stepIndex, sentence: schedule.sentence, pause: schedule.pause, progress: schedule.progress,
                            wordProgress: schedule.wordProgress, quietRemaining: schedule.quietRemaining, hint: schedule.hint,
                            notFollowing: box.notFollowing)
        }
    }
    func result() -> Result {
        box.withLock {
            Result(samples: $0.samples, intervals: $0.schedule.intervals, readSentences: $0.schedule.readSentences,
                   readingSeconds: $0.schedule.readingSeconds, enrollment: $0.schedule.enrollmentParts,
                   enrollmentSeconds: $0.schedule.enrollmentSeconds, overrun: $0.schedule.isOverrun)
        }
    }
}

/// The voice setup flow behind Settings → Background voices (iPhone) and Settings → Voice (Mac): the guided first setup,
/// recorded settings, kept test recordings and deleting the voice. Capture reserves the microphone (dictation, the held
/// microphone and meetings refuse to start meanwhile). Audio stays in memory and is discarded after the profile is
/// computed, unless "Keep recordings for testing" is on.
/// What a voice recording needs from the app's microphone owner.
/// - `busy`: the user is using the microphone right now (a dictation take, a meeting); the recording must not
///   interrupt it.
/// - `releaseHeld`: frees a microphone that is only held ready (on iPhone the keep-ready lease and its Live Activity)
///   and says whether it was held; `restoreHeld` holds it again once the recording is over.
public struct VoiceSetupMicrophone {
    public let busy: @MainActor () -> Bool
    public let releaseHeld: @MainActor () async -> Bool
    public let restoreHeld: @MainActor () async -> Void
    public init(busy: @escaping @MainActor () -> Bool, releaseHeld: @escaping @MainActor () async -> Bool,
                restoreHeld: @escaping @MainActor () async -> Void) {
        self.busy = busy; self.releaseHeld = releaseHeld; self.restoreHeld = restoreHeld
    }
    /// An app that never holds the microphone ready (the Mac).
    public init(busy: @escaping @MainActor () -> Bool) { self.init(busy: busy, releaseHeld: { false }, restoreHeld: {}) }
}

@MainActor @Observable public final class VoiceEnrollmentController {
    public static let shared = VoiceEnrollmentController()
    public private(set) var isBusy = false
    public private(set) var hasProfile = VoiceIsolationSettings.hasProfile
    /// The saved voice has profiles from an earlier voice model, which are not matched until ``updateVoice()``.
    public private(set) var needsUpdate = false
    public private(set) var guide: VoiceGuide?
    /// Whether the recording sheet is shown; changes only when it opens or closes.
    public private(set) var isGuidePresented = false
    public private(set) var notice: VoiceNotice?
    public private(set) var situations: [VoiceSituationRow] = []
    public private(set) var recordings: [VoiceRecordingStore.Entry] = []
    public var keepRecordings = VoiceIsolationSettings.keepRecordings {
        didSet { VoiceIsolationSettings.keepRecordings = keepRecordings }
    }
    public let meter = VoiceCaptureMeter()
    @ObservationIgnored private let service: VoiceIdentityService
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var microphone: (any AudioSource)?
    @ObservationIgnored private var recorder: VoiceCaptureRecorder?
    /// The dictation engine following the running recording; closed as soon as the recording ends.
    @ObservationIgnored private var follower: VoiceReadingFollower?
    @ObservationIgnored private let makeSocket: @Sendable () -> any SonioxSocket
    @ObservationIgnored private let sonioxKey: @MainActor () -> String
    @ObservationIgnored private var startSignal: AsyncStream<Void>.Continuation?
    /// The answer to "This sounds different…": true keeps the recording, false records again.
    @ObservationIgnored private var voiceAnswer: AsyncStream<Bool>.Continuation?
    /// The last recording asked for; `sentences` is how many it read, so a retry reads as many.
    @ObservationIgnored private var lastRequest: (situation: VoiceSituation, firstSetup: Bool, sentences: Int,
                                                  access: VoiceSetupMicrophone)?
    @ObservationIgnored private var generation = 0
    /// Holds the microphone ready again after a recording that borrowed it.
    @ObservationIgnored private var restoreHeldMicrophone: (@MainActor () async -> Void)?

    public init(service: VoiceIdentityService = .shared, sonioxKey: @escaping @MainActor () -> String = { SonioxKey.current() },
                makeSocket: @escaping @Sendable () -> any SonioxSocket = { URLSessionSonioxSocket() }) {
        self.service = service; self.sonioxKey = sonioxKey; self.makeSocket = makeSocket
    }

    /// Reloads the settings list and the kept recordings (Settings calls this when it appears).
    public func refresh() {
        hasProfile = VoiceIsolationSettings.hasProfile
        let store = service.recordings
        Task {
            let set = (try? await service.profileSet()) ?? VoiceProfileSet()
            let rows = Self.rows(set)
            if rows != situations { situations = rows }
            let outdated = !set.outdated(revision: VoiceIdentityService.modelRevision).isEmpty
            if outdated != needsUpdate { needsUpdate = outdated }
            let kept = store.list()
            if kept != recordings { recordings = kept }
        }
    }
    static func rows(_ set: VoiceProfileSet) -> [VoiceSituationRow] {
        set.situations.map { situation in
            let profiles = set.profiles.filter { $0.situationID == situation.id }.sorted { $0.date < $1.date }
            var routes: [String] = []
            for name in profiles.map(\.route.displayName) where !routes.contains(name) { routes.append(name) }
            return VoiceSituationRow(id: situation.id, name: situation.name, isCustom: situation.isCustom,
                                     routes: routes, lastRecorded: profiles.map(\.date).max())
        }
    }

    /// The text of the current notice, if it belongs at `place`.
    public func notice(for place: VoiceNotice.Place) -> String? { notice?.place == place ? notice?.text : nil }
    /// The option was touched before a voice was set up.
    public func explainSetupFirst() { notice = .init(place: .voice, text: VoiceSetupCopy.setUpFirst) }
    public func clearNotice() { if notice != nil { notice = nil } }

    // MARK: Recording

    /// The guided first setup: about a minute of reading in a quiet room. Saves the Alone setting and turns the option on.
    public func startFirstSetup(access: VoiceSetupMicrophone) {
        run(situation: .alone, firstSetup: true, access: access)
    }
    /// Records one setting (about 40 s of reading with two quiet pauses) on the current microphone.
    public func record(situationID: String, access: VoiceSetupMicrophone) {
        clearNotice()
        Task {
            guard let situation = ((try? await service.profileSet()) ?? VoiceProfileSet()).situations.first(where: { $0.id == situationID }) else { return }
            run(situation: situation, firstSetup: false, access: access)
        }
    }
    /// Start: the user has seen the first sentence and begins reading.
    public func start() { if guide?.phase == .ready { startSignal?.yield(()) } }
    /// Next sentence: the user finished the sentence early.
    public func advance() { if let step = guide?.step { recorder?.requestAdvance(step: step) } }
    /// Try again after a failed recording, with the same setting and as many sentences.
    public func retry() {
        guard let request = lastRequest, !isBusy else { return }
        run(situation: request.situation, firstSetup: request.firstSetup, sentences: request.sentences, access: request.access)
    }
    /// Keep it: saves a recording that sounds different from the saved voice.
    public func keepDifferentVoice() { if guide?.phase == .confirmVoice { voiceAnswer?.yield(true) } }
    /// Record again: discards a recording that sounds different and starts the same setting over.
    public func recordAgain() { if guide?.phase == .confirmVoice { voiceAnswer?.yield(false) } }
    /// Done, or the sheet was dismissed: cancels a recording that still runs.
    public func closeGuide() {
        if isBusy { cancel() } else { guide = nil; isGuidePresented = false }
    }

    private func run(situation: VoiceSituation, firstSetup: Bool, sentences: Int? = nil, access: VoiceSetupMicrophone) {
        guard !isBusy else { return }
        clearNotice()
        let language = VoiceReadingPrompts.language()
        let script = firstSetup ? VoiceReadingScript.firstSetup(language: language)
            : VoiceReadingScript.setting(language: language, cursor: VoiceIsolationSettings.promptCursor, sentences: sentences)
        lastRequest = (situation, firstSetup, script.sentenceCount, access)
        generation += 1
        let token = generation
        meter.show(progress: 0, wordProgress: 0, quietRemaining: 0)
        guide = VoiceGuide(title: firstSetup ? VoiceSetupCopy.setupButton : situation.name, isFirstSetup: firstSetup,
                           status: VoiceSetupCopy.preparing, prompt: script.steps.first?.prompt, sentenceCount: script.sentenceCount,
                           pauseCount: script.pauseCount)
        isGuidePresented = true
        guard !access.busy() else {
            guide?.phase = .failed; guide?.status = VoiceSetupCopy.microphoneBusy
            return
        }
        isBusy = true
        let (starts, startContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        startSignal = startContinuation
        operation = Task { [weak self] in
            await self?.perform(token: token, situation: situation, firstSetup: firstSetup, script: script, starts: starts,
                                access: access)
        }
    }

    private func check(_ token: Int) throws {
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
    }

    private func perform(token: Int, situation: VoiceSituation, firstSetup: Bool, script: VoiceReadingScript,
                         starts: AsyncStream<Void>, access: VoiceSetupMicrophone) async {
        var ownsAudioSession = false, recordAgain = false
        do {
            try await service.prepareModels()
            try check(token)
            setStatus(VoiceSetupCopy.requestingMicrophone)
            #if os(iOS)
            guard await AVAudioApplication.requestRecordPermission() else { throw EnrollmentError.permission }
            #else
            // The system's access prompt sends the menu-bar app to the back; bring the Settings window forward again.
            let asks = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
            let window = Self.sheetParent()
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if asks { bringForward(window) }
            guard granted else { throw EnrollmentError.permission }
            #endif
            try check(token)
            guide?.phase = .ready
            var waiting = starts.makeAsyncIterator()
            guard await waiting.next() != nil else { throw CancellationError() }
            try check(token)
            guard !access.busy() else { throw EnrollmentError.microphoneBusy }
            // A microphone only held ready belongs to this app: the recording borrows it and holds it again afterwards.
            if restoreHeldMicrophone == nil, await access.releaseHeld() { restoreHeldMicrophone = access.restoreHeld }
            try check(token)
            // Every started recording moves the rotation on, so the next one reads other sentences even if this fails.
            if !firstSetup { VoiceIsolationSettings.promptCursor = script.nextCursor }
            guide?.phase = .starting
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            ownsAudioSession = true
            let mic = MicSource()
            #else
            // The Mac records from the microphone dictation uses, so the profile belongs to that route.
            let mic = AutomaticInputSource(preference: { MicrophonePreference.dictation() })
            #endif
            microphone = mic
            let stream = try await mic.start(format: .init(sampleRate: 16000, channelCount: 1))
            try check(token)
            let route = Self.currentRoute(mic)
            guide?.routeName = route == .unknown ? nil : route.displayName
            let capture = try await capture(stream, script: script, access: access)
            await mic.stop(); microphone = nil
            // The engine only finalizes the last words, for a kept recording's tokens, and is closed either way.
            let follower = self.follower, keep = keepRecordings
            self.follower = nil
            let finishing = Task { () -> VoiceFilterReplay.TokenCache? in
                guard keep else { await follower?.close(); return nil }
                return await follower?.finish(within: .seconds(2))
            }
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
            #endif
            try check(token)
            // At the cap, the sentences read so far are kept when they are enough for a profile.
            if capture.overrun, capture.enrollmentSeconds < VoiceIdentityService.minimumReadingSeconds {
                throw EnrollmentError.tooLong(minutes: Self.capMinutes(script))
            }
            guide?.phase = .saving
            setStatus(VoiceSetupCopy.saving(firstSetup: firstSetup, name: situation.name))
            // With the engine, only the words that read each sentence; without it, the whole reading intervals.
            let segments = VoiceCaptureSchedule.audio(of: capture.enrollment, in: capture.samples)
            let embedding = try await service.readingEmbedding(segments)
            try check(token)
            let tokens = try await finishing.value?.encoded()
            let kept = keep ? VoiceKeptRecording(samples: capture.samples, sidecar: VoiceRecordingSidecar(
                kind: firstSetup ? .setup : .setting, situationID: situation.id, situationName: situation.name, route: route,
                language: script.language, intervals: capture.intervals), tokens: tokens) : nil
            // A setting that sounds unlike the saved voice may be someone else reading: ask, never reject. The first
            // setup has nothing to compare against.
            if !firstSetup, try await service.profileSet().soundsDifferent(embedding, route: route, revision: VoiceIdentityService.modelRevision) {
                guard try await confirmDifferentVoice(token: token) else { recordAgain = true; throw CancellationError() }
                guide?.phase = .saving
                setStatus(VoiceSetupCopy.saving(firstSetup: firstSetup, name: situation.name))
            }
            try await service.save(embedding: embedding, situation: situation, route: route, reading: segments, keeping: kept)
            try check(token)
            hasProfile = VoiceIsolationSettings.hasProfile
            if firstSetup { VoiceIsolationSettings.enabled = true }
            guide?.phase = .saved
            guide?.status = VoiceSetupCopy.recorded(firstSetup: firstSetup, name: situation.name, route: route.displayName)
            if capture.overrun {
                guide?.status = VoiceSetupCopy.recordedAtCap(minutes: Self.capMinutes(script), sentences: capture.readSentences,
                                                             of: script.sentenceCount) + " " + (guide?.status ?? "")
            }
        } catch is CancellationError {
            // Cancel closed the sheet; nothing to report.
        } catch {
            if token == generation {
                guide?.phase = .failed
                guide?.status = Self.failure(error, firstSetup: firstSetup, name: situation.name)
            }
        }
        await microphone?.stop(); microphone = nil
        // The engine's stream never outlives the recording (Soniox bills an open stream).
        if let follower { self.follower = nil; await follower.close() }
        #if os(iOS)
        // Release only the audio session owned by this recording.
        if ownsAudioSession { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
        if token == generation {
            isBusy = false; operation = nil; recorder = nil; startSignal = nil
            refresh()
            if recordAgain { retry() } else if let restore = restoreHeldMicrophone {
                restoreHeldMicrophone = nil
                await restore()
            }
        }
    }

    /// Asks "This sounds different…" and waits: true for Keep it, false for Record again.
    private func confirmDifferentVoice(token: Int) async throws -> Bool {
        let (answers, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        voiceAnswer = continuation
        defer { voiceAnswer = nil }
        guide?.phase = .confirmVoice
        setStatus(VoiceSetupCopy.differentVoice)
        var waiting = answers.makeAsyncIterator()
        guard let keep = await waiting.next() else { throw CancellationError() }
        try check(token)
        return keep
    }

    #if os(macOS)
    /// The window the recording sheet is attached to (Settings), else the key window.
    private static func sheetParent() -> NSWindow? {
        NSApp.windows.first { $0.attachedSheet != nil } ?? NSApp.keyWindow.map { $0.sheetParent ?? $0 }
    }
    /// After the microphone prompt the menu-bar app is inactive and Settings sits behind other windows. Activates the
    /// app whichever app is active now (the prompt's process never yields activation, so a plain `activate()` can be
    /// refused), orders the window front and makes its sheet key. The prompt may still be closing when its answer
    /// arrives, so this is repeated twice shortly after while the app is not active.
    private func bringForward(_ window: NSWindow?) {
        func raise() {
            guard let target = window ?? Self.sheetParent() else { NSApp.activate(ignoringOtherApps: true); return }
            NSApp.activate(ignoringOtherApps: true)
            target.orderFrontRegardless()
            (target.attachedSheet ?? target).makeKeyAndOrderFront(nil)
        }
        raise()
        Task { @MainActor [weak self] in
            for delay in [0.3, 0.7] {
                try? await Task.sleep(for: .seconds(delay))
                guard self?.isGuidePresented == true else { return }
                if !NSApp.isActive || NSApp.keyWindow == nil { raise() }
            }
        }
    }
    #endif

    /// Feeds the microphone into a ``VoiceCaptureRecorder`` off the main actor, and shows its progress here.
    private func capture(_ stream: AsyncStream<AudioChunk>, script: VoiceReadingScript,
                         access: VoiceSetupMicrophone) async throws -> VoiceCaptureRecorder.Result {
        let recorder = VoiceCaptureRecorder(script: script)
        self.recorder = recorder
        // The dictation engine follows the reading; without a key the sentences move on with Next sentence.
        let key = sonioxKey()
        let follower = key.isEmpty ? nil : VoiceReadingFollower(apiKey: key, makeSocket: makeSocket) { event in
            switch event {
            case .heard(let update): recorder.hear(update)
            case .lost(let error, let connected): recorder.followAlongLost(reason: VoiceSetupCopy.followAlongCause(error, connected: connected))
            }
        }
        if follower == nil { recorder.followAlongLost(reason: VoiceSetupCopy.followAlongCause(.missingKey, connected: false)) }
        self.follower = follower
        let consumer = Task.detached(priority: .userInitiated) {
            for await chunk in stream {
                let (taken, running) = recorder.take(chunk.samples)
                follower?.send(taken)
                guard running else { break }
            }
            recorder.markEnded()
        }
        defer { consumer.cancel() }
        var shownStep = -1
        while true {
            let snapshot = recorder.snapshot()
            if snapshot.stepIndex != shownStep, snapshot.stepIndex < script.steps.count {
                shownStep = snapshot.stepIndex
                let step = script.steps[snapshot.stepIndex]
                guide?.phase = step.prompt == nil ? .quiet : .reading
                if let prompt = step.prompt { guide?.prompt = prompt }
                guide?.sentence = max(1, snapshot.sentence); guide?.pause = snapshot.pause
                guide?.step = shownStep; guide?.hint = nil
                // The step's audio starts now that it is on screen, not when the last one ended.
                recorder.markShown(step: shownStep)
            }
            if snapshot.hint != guide?.hint, snapshot.stepIndex == shownStep { guide?.hint = snapshot.hint }
            if let reason = snapshot.notFollowing, guide?.notFollowing == nil { guide?.notFollowing = VoiceSetupCopy.notFollowing(reason) }
            meter.show(progress: snapshot.progress, wordProgress: snapshot.wordProgress ?? 0, quietRemaining: snapshot.quietRemaining)
            switch snapshot.state {
            case .finished, .overrun: return recorder.result()
            case .stalled, .ended: throw EnrollmentError.interrupted
            case .running: break
            }
            try await Task.sleep(for: .milliseconds(100))
            try Task.checkCancellation()
            guard !access.busy() else { throw EnrollmentError.microphoneBusy }
        }
    }

    private func setStatus(_ text: String) { guide?.status = text }
    private static func capMinutes(_ script: VoiceReadingScript) -> Int { Int((VoiceCaptureSchedule(script: script).capSeconds / 60).rounded()) }

    /// The input the recording actually uses, as LegatoAudio classifies it.
    private static func currentRoute(_ mic: any AudioSource) -> VoiceInputRoute {
        #if os(iOS)
        let status = AutomaticInputSource.platformStatus()
        let candidate = status.available.first { $0.kind == .combined } ?? status.available.first { status.currentIDs.contains($0.id) }
        #else
        let candidate = (mic as? AutomaticInputSource)?.diagnostics.selected
        #endif
        guard let candidate else { return .unknown }
        return VoiceInputRoute(kind: candidate.kind.rawValue, name: candidate.name)
    }

    /// Stops a running recording and closes the sheet.
    public func cancel() {
        operation?.cancel()
        startSignal?.finish(); voiceAnswer?.finish()
        let mic = microphone, follower = self.follower
        self.follower = nil
        Task { await mic?.stop(); await follower?.close() }
        if guide != nil { guide = nil }
        if isGuidePresented { isGuidePresented = false }
    }

    // MARK: Settings and voice

    /// Adds the user's own setting; it is recorded like the suggested ones.
    public func addSituation(named name: String) {
        clearNotice()
        guard VoiceSetupCopy.isValidSettingName(name) else { return }
        Task {
            do {
                if try await service.addSituation(named: name) == nil { notice = .init(place: .settings, text: VoiceSetupCopy.nameTaken) }
            } catch { notice = .init(place: .settings, text: error.localizedDescription) }
            refresh()
        }
    }
    /// Deletes one of the user's own settings and its profiles.
    public func deleteSituation(id: String) {
        guard !isBusy else { return }
        clearNotice()
        Task {
            do { try await service.deleteSituation(id: id) } catch { notice = .init(place: .settings, text: error.localizedDescription) }
            refresh()
        }
    }

    /// "Update voice": downloads the new voice model and rebuilds the voice from the kept recordings
    /// (``VoiceIdentityService/updateProfiles(heard:)``). The notice names the settings that must be recorded again;
    /// with none rebuilt, Reduce background voices turns off.
    public func updateVoice() {
        guard !isBusy else { return }
        clearNotice()
        isBusy = true
        notice = .init(place: .voice, text: VoiceSetupCopy.updating)
        operation = Task {
            do {
                let rebuild = try await service.updateProfiles(heard: VoiceFilterReplay.TokenCache.heard(in:))
                if rebuild.set.profiles.isEmpty { VoiceIsolationSettings.enabled = false }
                notice = .init(place: .voice, text: VoiceSetupCopy.updated(remaining: rebuild.set.profiles.count, recordAgain: rebuild.dropped))
            } catch {
                notice = Task.isCancelled ? nil : .init(place: .voice, text: VoiceSetupCopy.updateFailed(error))
            }
            isBusy = false; operation = nil
            refresh()
        }
    }

    /// "Delete voice": every profile and kept recording; turns Reduce background voices off.
    public func deleteProfile() {
        guard !isBusy else { return }
        clearNotice()
        isBusy = true
        operation = Task {
            do {
                try await service.deleteProfile()
                VoiceIsolationSettings.enabled = false
                hasProfile = false
                notice = .init(place: .voice, text: VoiceSetupCopy.deleted)
            } catch { notice = .init(place: .voice, text: error.localizedDescription) }
            isBusy = false; operation = nil
            refresh()
        }
    }

    // MARK: Kept recordings

    /// "Delete kept recordings": every kept recording, not the voice or its settings.
    public func deleteRecordings() {
        guard !isBusy else { return }
        clearNotice()
        let store = service.recordings
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try store.deleteAll() }.value
                notice = .init(place: .recordings, text: VoiceSetupCopy.recordingsDeleted)
            } catch { notice = .init(place: .recordings, text: error.localizedDescription) }
            refresh()
        }
    }

    /// Every kept recording and the profiles, as one zip for the share sheet (AirDrop to the Mac replay tool).
    public func exportAll() -> VoiceRecordingExport {
        let store = service.recordings, folders = recordings.map(\.folder), profiles = service.profilesURL
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd HHmm"
        let name = "Legato voice recordings \(formatter.string(from: Date()))"
        return VoiceRecordingExport(name: name, title: VoiceSetupCopy.exportAll) { try store.archive(folders, extras: [profiles], name: name) }
    }
    /// One recording (audio and its JSON) as a zip.
    public func export(_ entry: VoiceRecordingStore.Entry) -> VoiceRecordingExport {
        // Named by the recording's own label, as its row is, also for folders kept under an older name.
        let store = service.recordings, folder = entry.folder, name = "Legato voice recording " + entry.sidecar.fileLabel
        return VoiceRecordingExport(name: name, title: VoiceSetupCopy.recordingTitle(entry)) { try store.archive([folder], name: name) }
    }
    /// Writes an export to a file the user chose (the Mac's Save to folder…).
    public func save(_ export: VoiceRecordingExport, to destination: URL) {
        clearNotice()
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try export.write(to: destination) }.value
                notice = .init(place: .recordings, text: VoiceSetupCopy.savedFile(destination))
            } catch { notice = .init(place: .recordings, text: VoiceSetupCopy.saveFailed) }
        }
    }

    nonisolated enum EnrollmentError: Error { case permission, microphoneBusy, interrupted, tooLong(minutes: Int) }

    /// What a failed recording says, worded for the first setup or the setting.
    nonisolated static func failure(_ error: any Error, firstSetup: Bool, name: String) -> String {
        switch error as? EnrollmentError {
        case .permission: return VoiceSetupCopy.microphonePermission
        case .microphoneBusy: return VoiceSetupCopy.microphoneBusy
        case .interrupted: return VoiceSetupCopy.interrupted
        case .tooLong(let minutes): return VoiceSetupCopy.tooLong(minutes: minutes)
        case nil: break
        }
        switch error as? AutomaticInputError {
        case .noUsableInput: return VoiceSetupCopy.noMicrophone
        case .noPCM: return VoiceSetupCopy.interrupted
        case nil: break
        }
        if case .invalidEnrollment? = error as? VoiceIdentityError { return VoiceSetupCopy.tooLittleSpeech(firstSetup: firstSetup, name: name) }
        return error.localizedDescription
    }
}

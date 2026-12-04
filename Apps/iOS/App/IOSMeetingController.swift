import ActivityKit
import AVFAudio
import Foundation
import LegatoAppServices
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoMeetings
import LegatoSoniox
import Observation
import UIKit

/// iPhone presentation and audio-session admission. MeetingServices owns durable recording and processing.
@MainActor @Observable
final class IOSMeetingController {
    enum Phase { case idle, starting, recording, stopping }
    let services: MeetingServices
    let fixtureMode: Bool
    let localHandoff: MeetingLocalHandoff
    let cloudHandoff: MeetingHandoffCloudController
    private(set) var phase = Phase.idle
    private(set) var meetings: [Meeting] = []
    private(set) var live: MeetingSnapshot?
    private(set) var elapsed: TimeInterval = 0
    private(set) var ready = false
    var notice: String?
    var query = ""
    private(set) var searchHits: Set<UUID>?
    private(set) var revision = 0
    var selectedID: UUID?
    var openRequests = 0
    private let keyboard: KeyboardSession
    private let microphone: MicrophoneHost
    private let publishReservation: (Bool) -> Void
    @ObservationIgnored private var input: AutomaticInputSource?
    @ObservationIgnored private var lastInputDiagnostics: AutomaticInputDiagnostics?
    @ObservationIgnored private var snapshots: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var interruptedStart = false
    @ObservationIgnored private var audioWasActivated = false
    @ObservationIgnored private var activity: Activity<MeetingAttributes>?
    @ObservationIgnored private var handedOffActivity: Activity<DictationAttributes>?
    @ObservationIgnored private var handedOffAt: Date?
    @ObservationIgnored private var activityObserver: Task<Void, Never>?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var backgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    @ObservationIgnored private let reloads = SerialReload()

    init(root: URL, vocabularyURL: URL?, keyboard: KeyboardSession, microphone: MicrophoneHost,
         publishReservation: @escaping (Bool) -> Void) {
        self.keyboard = keyboard; self.microphone = microphone; self.publishReservation = publishReservation
        #if LEGATO_INTERNAL
        let fixture = IOSMeetingFixture.current
        fixtureMode = fixture != nil
        if let fixture {
            services = fixture.services
        } else {
            services = Self.production(root: root, vocabularyURL: vocabularyURL)
        }
        #else
        fixtureMode = false
        services = Self.production(root: root, vocabularyURL: vocabularyURL)
        #endif
        localHandoff = MeetingLocalHandoff(role: .phone, fixture: fixtureMode, defaults: AppGroup.defaults)
        cloudHandoff = MeetingHandoffCloudController(store: services.store, role: .send, defaults: AppGroup.defaults, fixture: fixtureMode)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.isActive else { return }
                self.interruptedStart = true
                await self.stop(interrupted: true)
            }
        }
        // Each step the after-stop chain saves, after a stop or at launch, reaches an open meeting.
        services.onMeetingChanged = { [weak self] _ in Task { await self?.refresh() } }
        services.onMeetingSettled = { [weak self] id in
            guard let self, let handoff = try? await self.services.store.finalizedHandoff(for: id) else { return }
            self.localHandoff.publish(handoff)
            await self.cloudHandoff.enqueue(handoff)
        }
        preparation = Task {
            // Dismiss stale activities from a process that died. Their Stop intent cannot restart capture.
            for stale in Activity<MeetingAttributes>.activities { await stale.end(nil, dismissalPolicy: .immediate) }
            await services.recover()
            await refresh()
            for id in localHandoff.unreceived {
                if let handoff = try? await services.store.finalizedHandoff(for: id) { localHandoff.publish(handoff) }
            }
            localHandoff.resume()
            cloudHandoff.start()
            ready = true
        }
    }

    func prepare() async { await preparation?.value }

    func resumeHandoff() {
        localHandoff.resume()
        Task { await cloudHandoff.sync() }
    }

    private static func production(root: URL, vocabularyURL: URL?) -> MeetingServices {
        MeetingServices(store: MeetingStore(root: root), settings: MeetingSettings(defaults: AppGroup.defaults),
            sonioxKey: { SonioxKey.current() },
            claudeKeys: KeychainKeyStore(), vocabularyURL: vocabularyURL, speakerCleanup: MeetingServices.onDeviceSpeakerCleanup)
    }
    var isActive: Bool { phase != .idle || services.isRecording }
    var shown: [Meeting] { meetings.filter { searchHits?.contains($0.id) ?? true } }
    var liveText: String { live?.volatile[.mixed] ?? "" }
    var warning: String? {
        if let error = live?.audioError { return "Microphone stopped: \(error)" }
        if let error = live?.saveError { return "Could not save: \(error)" }
        if live?.engineErrors.isEmpty == false { return "Transcription is offline. Audio is still being saved." }
        return nil
    }

    @discardableResult
    func start(fromIntent: Bool = false, handoff: (() -> Activity<DictationAttributes>?)? = nil) async -> AppController.ToggleOutcome {
        let inForeground = UIApplication.shared.applicationState == .active
        let backgroundShortcut = fromIntent && !inForeground && handoff == nil
        guard ready, !isActive, fromIntent || inForeground else { return .busy }
        guard !VoiceEnrollmentController.shared.isBusy else {
            return refuseStart("Finish or cancel voice profile setup first.")
        }
        guard !microphone.isListening, microphone.status != "starting", keyboard.route == .idle else {
            return refuseStart("Stop dictation before starting a meeting. Your draft will be kept.")
        }

        var mic: any AudioSource = AutomaticInputSource()
        var needsAudio = true
        #if LEGATO_INTERNAL
        if let fixture = IOSMeetingFixture.current { mic = fixture.microphone(); needsAudio = fixture.realMicrophone }
        #endif
        if needsAudio, !inForeground, AVAudioApplication.shared.recordPermission != .granted {
            if AVAudioApplication.shared.recordPermission == .undetermined {
                return .needsForeground(.backgroundStartRefused)
            }
            return refuseStart("Allow microphone access in iOS Settings to record a meeting.")
        }

        // The intent must keep its Live Activity alive throughout capture. Request it before
        // surrendering the dictation hold so a refused request leaves the hold usable.
        do {
            if let handoff {
                guard let current = handoff() else { return .busy }
                handedOffActivity = current
                handedOffAt = Date()
                audioWasActivated = true
            } else if fromIntent || ActivityAuthorizationInfo().areActivitiesEnabled {
                let content = ActivityContent(state: MeetingAttributes.ContentState(phase: .starting, tail: ""), staleDate: nil)
                activity = try Activity.request(attributes: MeetingAttributes(startedAt: Date()), content: content)
            }
        } catch {
            if backgroundShortcut, (error as? ActivityAuthorizationError) == .visibility {
                return .needsForeground(.backgroundStartRefused)
            }
            if fromIntent { return refuseStart(error.localizedDescription) }
        }

        phase = .starting; notice = nil; stopRequested = false; interruptedStart = false
        // Reserve synchronously before any await: keyboard requests cannot slip into the handoff.
        microphone.microphoneReserved = true
        publishReservation(true)
        if let handedOffActivity {
            activityObserver = Task { [weak self] in
                for await state in handedOffActivity.activityStateUpdates where state == .ended || state == .dismissed {
                    await self?.stop(interrupted: true)
                    break
                }
            }
            await updateActivity(.starting)
        }
        await keyboard.suspendForMeeting()
        var activatingAudio = false
        do {
            try Task.checkCancellation()
            guard !stopRequested else { throw CancellationError() }
            if needsAudio {
                if inForeground, handedOffActivity == nil {
                    guard await AVAudioApplication.requestRecordPermission() else {
                        throw NSError(domain: "Meeting", code: 1, userInfo: [NSLocalizedDescriptionKey: "Allow microphone access in iOS Settings to record a meeting."])
                    }
                    try await foregroundAfterPermission()
                }
                try Task.checkCancellation()
                guard !stopRequested else { throw CancellationError() }
                let audio = AVAudioSession.sharedInstance()
                activatingAudio = true
                // A handed-off session already has a recording category. Reconfiguring an
                // active AVAudioSession from the background can be refused by iOS.
                if handedOffActivity == nil {
                    var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
                    if backgroundShortcut { options.insert(.mixWithOthers) }
                    try audio.setCategory(.playAndRecord, mode: .default, options: options)
                }
                try audio.setActive(true)
                audioWasActivated = true
                activatingAudio = false
            }
            guard !stopRequested else { throw CancellationError() }
            input = mic as? AutomaticInputSource
            lastInputDiagnostics = nil
            let session = try await services.startMeeting(mic: mic)
            localHandoff.track(session.meetingID)
            selectedID = session.meetingID
            if stopRequested || Task.isCancelled {
                phase = .recording
                await stop(interrupted: interruptedStart)
                return .stopped(nil)
            }
            phase = .recording
            elapsed = 0; live = nil
            snapshots = Task {
                for await snapshot in session.snapshots {
                    live = snapshot
                    localHandoff.publish(snapshot)
                    await updateActivity(.recording)
                    if snapshot.audioError != nil { await stop(interrupted: true); break }
                }
            }
            ticker = Task {
                while !Task.isCancelled {
                    elapsed = session.elapsed
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            await updateActivity(.recording)
            await refresh()
            return .started
        } catch {
            await finishCapture(interrupted: interruptedStart)
            if error is CancellationError { return .stopped(nil) }
            if backgroundShortcut, activatingAudio || (error as? MicSourceError) == .invalidInputFormat {
                #if LEGATO_INTERNAL
                AudioDiagnostics.log("meeting.shortcut.background-refused", ["error": AudioDiagnostics.describe(error)])
                #endif
                return .needsForeground(.backgroundStartRefused)
            }
            return refuseStart((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func refuseStart(_ message: String) -> AppController.ToggleOutcome {
        notice = message
        return .failed(message)
    }

    /// The system permission alert can return before UIKit has finished reactivating the app.
    /// Wait only for that transition; backgrounding and explicit Stop always cancel admission.
    private func foregroundAfterPermission() async throws {
        try await IOSForegroundAdmission.waitUntilActive(cancelled: { self.stopRequested })
    }

    /// Stops only. A stop during permission/start wins once that operation returns.
    func stop(interrupted: Bool = false) async {
        guard phase != .idle else { return }
        stopRequested = true
        interruptedStart = interruptedStart || interrupted
        if phase == .starting { return }
        guard phase == .recording else { return }
        phase = .stopping
        let backgroundID = beginBackgroundTime()
        snapshots?.cancel(); snapshots = nil
        ticker?.cancel(); ticker = nil
        await updateActivity(interrupted ? .interrupted : .stopping)
        lastInputDiagnostics = input?.diagnostics
        let meeting = await services.stopMeeting()
        if let meeting { localHandoff.stop(meeting.id) }
        if interrupted, let id = meeting?.id {
            _ = try? await services.store.update(id: id) { $0.state = .interrupted }
            notice = "Meeting interrupted. Recording has stopped; the audio and transcript captured so far are saved. Start a new meeting when ready."
        }
        await finishCapture(interrupted: interrupted)
        await refresh()
        // The chain reports its steps through `onMeetingChanged`; the background time lasts until it ends.
        if let id = meeting?.id {
            await services.waitForProcessing(id)
            Task {
                await cloudHandoff.sync()
                endBackgroundTime(backgroundID)
            }
        } else {
            endBackgroundTime(backgroundID)
        }
    }

    private func finishCapture(interrupted: Bool) async {
        if audioWasActivated { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        audioWasActivated = false
        activityObserver?.cancel()
        activityObserver = nil
        let state = MeetingAttributes.ContentState(phase: interrupted ? .interrupted : .stopping,
            tail: interrupted ? "Recording stopped. Open Legato to continue." : "Meeting saved")
        let dismissal: ActivityUIDismissalPolicy = interrupted ? .after(Date().addingTimeInterval(300)) : .immediate
        if let id = activity?.id {
            await Self.endActivity(id: id, type: MeetingAttributes.self,
                content: ActivityContent(state: state, staleDate: nil), dismissalPolicy: dismissal)
        }
        if let id = handedOffActivity?.id, let handedOffAt {
            await Self.endActivity(id: id, type: DictationAttributes.self,
                content: handoffContent(state, startedAt: handedOffAt), dismissalPolicy: dismissal)
        }
        activity = nil
        handedOffActivity = nil
        handedOffAt = nil
        input = nil
        live = nil; phase = .idle
        keyboard.finishMeeting()
        publishReservation(false)
    }
    private func updateActivity(_ phase: MeetingAttributes.ContentState.Phase) async {
        let state = MeetingAttributes.ContentState(phase: phase,
            tail: String((liveText.isEmpty ? live?.segments.last?.text ?? "" : liveText).suffix(240)))
        if let id = activity?.id {
            await Self.updateActivity(id: id, type: MeetingAttributes.self, content: ActivityContent(state: state, staleDate: nil))
        }
        if let id = handedOffActivity?.id, let handedOffAt {
            await Self.updateActivity(id: id, type: DictationAttributes.self, content: handoffContent(state, startedAt: handedOffAt))
        }
    }
    private nonisolated static func updateActivity<Attributes: ActivityAttributes>(
        id: String, type: Attributes.Type, content: ActivityContent<Attributes.ContentState>
    ) async {
        await Activity<Attributes>.activities.first { $0.id == id }?.update(content)
    }
    private nonisolated static func endActivity<Attributes: ActivityAttributes>(
        id: String, type: Attributes.Type, content: ActivityContent<Attributes.ContentState>, dismissalPolicy: ActivityUIDismissalPolicy
    ) async {
        await Activity<Attributes>.activities.first { $0.id == id }?.end(content, dismissalPolicy: dismissalPolicy)
    }
    private func handoffContent(_ state: MeetingAttributes.ContentState, startedAt: Date) -> ActivityContent<DictationAttributes.ContentState> {
        ActivityContent(state: .init(startedAt: startedAt, tail: "", phase: .held, meeting: state), staleDate: nil)
    }
    private func beginBackgroundTime() -> UUID {
        let id = UUID()
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save meeting") { [weak self] in
            Task { @MainActor in
                self?.notice = "Processing will continue when Legato is opened again. Recorded files are kept."
                self?.endBackgroundTime(id)
            }
        }
        backgroundTasks[id] = task
        return id
    }
    private func endBackgroundTime(_ id: UUID) {
        if let task = backgroundTasks.removeValue(forKey: id), task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }
    /// Reads the list again, one read at a time (`SerialReload`): the last read wins.
    func refresh() async { await reloads.run { [weak self] in await self?.reload() } }
    private func reload() async {
        do { meetings = try await services.meetings(); revision += 1; search() }
        catch { notice = "Could not load meetings: \(error.localizedDescription)" }
    }
    func search() {
        searchTask?.cancel()
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { searchHits = nil; return }
        let candidates = meetings
        searchTask = Task {
            var hits = Set<UUID>()
            for meeting in candidates {
                guard !Task.isCancelled else { return }
                if await services.store.matches(words, meeting: meeting) { hits.insert(meeting.id) }
            }
            guard !Task.isCancelled else { return }
            searchHits = hits
        }
    }
    func summarize(_ id: UUID) async {
        do { _ = try await services.summarize(meetingID: id) }
        catch { notice = "Summary could not finish: \(error.localizedDescription)" }
        await refresh()
    }

    #if LEGATO_INTERNAL
    func diagnostics() async -> [String: Any] {
        var value: [String: Any] = ["phase": String(describing: phase), "appState": UIApplication.shared.applicationState.rawValue,
            "fixture": fixtureMode, "elapsed": elapsed, "activeMeetingID": (services.activeMeetingID?.uuidString as Any?) ?? NSNull(),
            "microphoneReserved": microphone.microphoneReserved, "keyboardSuspended": keyboard.meetingSuspended,
            "activityState": (handedOffActivity?.activityState ?? activity?.activityState).map { String(describing: $0) } ?? "none",
            "activityID": (handedOffActivity?.id ?? activity?.id) as Any? ?? NSNull()]
        if let diagnostics = input?.diagnostics ?? lastInputDiagnostics,
           let data = try? JSONEncoder().encode(diagnostics) {
            value["microphone"] = try? JSONSerialization.jsonObject(with: data)
        }
        let saved = (try? await services.meetings()) ?? []
        value["meetings"] = await saved.asyncDiagnosticRecords(store: services.store)
        return value
    }
    #endif

    func open() { openRequests += 1; selectedID = services.activeMeetingID ?? selectedID }
}

#if LEGATO_INTERNAL
private extension Array where Element == Meeting {
    func asyncDiagnosticRecords(store: MeetingStore) async -> [[String: Any]] {
        var records: [[String: Any]] = []
        for meeting in self {
            let folder = await store.folder(for: meeting.id)
            var record: [String: Any] = ["id": meeting.id.uuidString, "title": meeting.title, "state": meeting.state.rawValue,
                "duration": meeting.duration, "folder": folder.path, "steps": meeting.completedSteps.map(\.rawValue)]
            if let url = MeetingPlayer.audioURL(in: folder), let file = try? AVAudioFile(forReading: url) {
                record["audioDuration"] = Double(file.length) / file.processingFormat.sampleRate
                record["audioFrames"] = file.length
                record["audioFile"] = url.lastPathComponent
            }
            record["segments"] = ((try? await store.segments(for: meeting.id)) ?? []).count
            records.append(record)
        }
        return records
    }
}
#endif

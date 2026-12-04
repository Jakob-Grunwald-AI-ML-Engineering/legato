import AppKit
import Foundation
import LegatoAppServices
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoMeetings
import LegatoSoniox
import Observation

/// What the Meetings window and the recording island show: the saved meetings, the live one, and the actions on them.
/// The engine (`MeetingServices`) records, summarizes and saves; this class only holds what the views read.
///
/// - **Recording.** `start` opens the microphone, then the system-audio tap, through `MeetingServices`; the live
///   transcript is the session's snapshots. The hotkeys for dictation and the composer ask `refusal` first.
/// - **After stop.** The services run the chain (m4a, speakers, summary), after a stop or at launch; each step they save
///   refreshes the list (`MeetingServices.onMeetingChanged`) so an open window shows it.
/// - **The list** is read from the store and refreshed after every change made here or by the chain; refreshes run one
///   at a time, so an older read never replaces a newer one. `shown` is it narrowed by the sidebar and the search.
@MainActor @Observable
final class MeetingController {
    static let windowID = "meetings"

    enum Phase: Equatable { case idle, starting, recording, stopping }

    /// What the window shows of the meeting that records, as the session last published it.
    struct Live: Equatable {
        var meetingID: UUID
        var segments: [MeetingSegment]
        /// The tentative words of the segment in progress.
        var volatile: String
        var speakers: [PersonID: SpeakerInfo]
        var gaps: [TranscriptGap]
        /// The transcription engine is down (the audio keeps recording).
        var engineError: String?
        var audioError: String?

        init(_ snapshot: MeetingSnapshot) {
            meetingID = snapshot.meeting.id
            segments = snapshot.segments
            volatile = snapshot.volatile[.mixed] ?? ""
            speakers = snapshot.meeting.speakers
            gaps = snapshot.meeting.gaps
            engineError = snapshot.engineErrors[.mixed]
            audioError = snapshot.audioError
        }

        init(meetingID: UUID, segments: [MeetingSegment], volatile: String, speakers: [PersonID: SpeakerInfo], gaps: [TranscriptGap],
             engineError: String? = nil, audioError: String? = nil) {
            (self.meetingID, self.segments, self.volatile, self.speakers, self.gaps) = (meetingID, segments, volatile, speakers, gaps)
            (self.engineError, self.audioError) = (engineError, audioError)
        }
    }

    /// Which half of a meeting the detail shows.
    enum DetailTab: String, CaseIterable { case summary = "Summary", transcript = "Transcript" }

    let services: MeetingServices
    let localHandoff: MeetingLocalHandoff
    let cloudHandoff: MeetingHandoffCloudController
    private(set) var phoneLive: Live?
    private(set) var phase = Phase.idle
    /// Newest first, the recording one included.
    private(set) var meetings: [Meeting] = []
    private(set) var live: Live?
    var detailTab = DetailTab.summary
    /// The details popover (title, client, project, tags) of the open meeting.
    var editingDetails = false
    /// Seconds since the meeting began, ticking while it records.
    private(set) var elapsed: TimeInterval = 0
    private(set) var tapStatus: SystemAudioStatus?
    /// What the last start, stop or action could not do, in words for the user.
    private(set) var notice: String?
    /// The notice stays until it is read (a start that failed).
    private(set) var noticeIsSticky = false
    /// Stopped meetings that have no transcript segment; with the length, what makes a meeting discardable.
    private(set) var emptyTranscripts: Set<UUID> = []
    /// Bumped when a meeting changed on disk, so open detail views reload.
    private(set) var revision = 0
    /// The meeting that records was started by call detection, so the end of the call stops it; never true for a
    /// meeting the user started (the prompt's Record included).
    private(set) var startedAutomatically = false
    /// Set when a start should bring the Meetings window up.
    private(set) var windowRequests = 0
    var selection: UUID?
    var sidebar = MeetingSidebarItem.all
    var query = "" { didSet { if query != oldValue { search() } } }
    /// The meetings whose title, filing, summary or transcript contain every word of the query; nil without a query.
    private(set) var searchHits: Set<UUID>?

    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    @ObservationIgnored private var tapTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private let reloads = SerialReload()
    #if LEGATO_INTERNAL
    @ObservationIgnored private let speakerFixture: MeetingSpeakerFixture?
    var replaysFixtureAudio: Bool { speakerFixture != nil }
    #endif

    init(root: URL, vocabularyURL: URL?, defaults: UserDefaults = .standard) {
        let configuredServices: MeetingServices?
        #if LEGATO_INTERNAL
        speakerFixture = MeetingSpeakerFixture.fromArguments()
        configuredServices = speakerFixture?.services()
        #else
        configuredServices = nil
        #endif
        services = configuredServices ?? Self.makeServices(root: root, vocabularyURL: vocabularyURL, defaults: defaults)
        localHandoff = MeetingLocalHandoff(role: .host, fixture: configuredServices != nil)
        cloudHandoff = MeetingHandoffCloudController(store: services.store, role: .receive, defaults: defaults, fixture: configuredServices != nil)
        services.onMeetingChanged = { [weak self] _ in Task { await self?.refresh() } }
        localHandoff.onReceive = { [weak self] message in await self?.receivePhoneMeeting(message) ?? false }
        localHandoff.onDisconnect = { [weak self] in self?.phoneLive = nil }
        cloudHandoff.onImport = { [weak self] in await self?.refresh() }
    }

    private static func makeServices(root: URL, vocabularyURL: URL?, defaults: UserDefaults) -> MeetingServices {
        var sonioxKey: @Sendable () -> String = { SonioxKey.current() }
        var claudeKeys: any APIKeyStore = KeychainKeyStore()
        var makeSocket: @Sendable () -> any SonioxSocket = { URLSessionSonioxSocket() }
        #if LEGATO_INTERNAL
        if MeetingsFaults.noSonioxKey { sonioxKey = { "" } }
        if MeetingsFaults.noClaudeKey { claudeKeys = MeetingsFaults.NoClaudeKey() }
        if let seconds = MeetingsFaults.dropSonioxAfter {
            let plan = MeetingsFaults.DropOnce(seconds: seconds)
            makeSocket = { MeetingsFaults.DroppingSocket(plan: plan) }
        }
        #endif
        return MeetingServices(
            store: MeetingStore(root: root), settings: MeetingSettings(defaults: defaults),
            sonioxKey: sonioxKey, claudeKeys: claudeKeys, vocabularyURL: vocabularyURL, makeSocket: makeSocket,
            speakerCleanup: MeetingServices.isolatedSpeakerCleanup(executable: MeetingTools.helper),
            liveSpeakers: MeetingServices.onDeviceLiveSpeakers)
    }

    var isRecording: Bool { phase != .idle || services.isRecording }
    /// Why dictation and the composer may not start now; nil when they may.
    var refusal: String? { MeetingArbitration.dictationRefusal(meetingActive: isRecording) }

    /// At launch: marks meetings the app died in as interrupted, finishes cut-off chains, loads the list.
    func bootstrap() {
        Task {
            await services.recover()
            await refresh()
            localHandoff.resume()
            cloudHandoff.start()
        }
    }

    private func receivePhoneMeeting(_ message: MeetingHandoff.Message) async -> Bool {
        do {
            switch message {
            case .live(let update):
                let meeting = update.meeting
                guard try await services.store.importLiveHandoff(update) else { return false }
                let isNew = !meetings.contains { $0.id == meeting.id }
                let segments = update.segments ?? (phoneLive?.meetingID == meeting.id ? phoneLive?.segments : nil) ?? []
                guard localHandoff.connected else { return false }
                phoneLive = Live(meetingID: meeting.id, segments: segments, volatile: update.interim,
                                 speakers: meeting.speakers, gaps: meeting.gaps)
                if isNew || update.segments != nil { await refresh() }
                if isNew, selection == nil, shown.contains(where: { $0.id == meeting.id }) {
                    selection = meeting.id
                    detailTab = .transcript
                }
            case .stopped(let id):
                if phoneLive?.meetingID == id { phoneLive = nil }
                _ = try await services.store.update(id: id) { meeting in
                    if meeting.phoneHandoff == .live { meeting.state = .processing }
                }
                await refresh()
            case .finalized(let handoff):
                if phoneLive?.meetingID == handoff.meeting.id { phoneLive = nil }
                if try await services.store.importFinalizedHandoff(handoff) {
                    await refresh()
                    return true
                }
                return try await services.store.meeting(id: handoff.meeting.id)?.phoneHandoff == .finished
            case .received: return false
            }
        } catch { flash("Could not save an iPhone meeting: \(error.localizedDescription)") }
        return false
    }

    // MARK: Recording

    /// Starts a meeting. Everything that can go wrong before audio is recorded (a refusal, a missing Soniox key, a
    /// denied permission) ends up in `notice` and nothing is kept.
    /// - Parameter automatically: call detection starts it, which also lets the end of the call stop it.
    func start(dictationActive: Bool, automatically: Bool = false) {
        guard !VoiceEnrollmentController.shared.isBusy else { flash("Finish or cancel voice profile setup first.", seconds: nil); return }
        guard phase == .idle else { return }
        phase = .starting
        notice = nil
        startTask = Task {
            var mic: any AudioSource = AutomaticInputSource()
            var system: SystemAudioSource? = SystemAudioSource()
            #if LEGATO_INTERNAL
            if let speakerFixture {
                mic = speakerFixture.microphone()
                system = nil
            }
            #endif
            do {
                let session = try await services.startMeeting(mic: mic, system: system, dictationActive: dictationActive)
                observe(session, system: system)
                phase = .recording
                startedAutomatically = automatically
                titleFromCalendar(session.meetingID)
                windowRequests += 1
                await refresh()
                selection = session.meetingID
                sidebar = .all
                query = ""
            } catch {
                phase = .idle
                flash(Self.describe(error), seconds: nil)
            }
        }
    }

    /// Stops the recording; the after-stop chain reports its steps through `onMeetingChanged`.
    func stop() {
        guard phase == .recording else { return }
        phase = .stopping
        stopObserving()
        Task {
            await services.stopMeeting()
            phase = .idle
            startedAutomatically = false
            live = nil
            await refresh()
        }
    }

    /// Stops the recording and deletes everything of it.
    func discard() {
        guard phase == .recording else { return }
        phase = .stopping
        stopObserving()
        Task {
            await services.discardMeeting()
            phase = .idle
            startedAutomatically = false
            live = nil
            selection = nil
            await refresh()
        }
    }

    /// With the setting on and calendar access, titles the meeting after the event happening now. Started beside the
    /// recording, never waited for; a failed or empty lookup is silent and the meeting keeps its date title.
    private func titleFromCalendar(_ id: UUID) {
        guard services.settings.calendarTitles, CalendarAccess.status == .granted else { return }
        Task {
            let now = Date()
            let events = await Task.detached { CalendarAccess.events(around: now) }.value
            guard let event = CalendarEventChoice.pick(from: events, at: now), await services.applyCalendarEvent(event, to: id) else { return }
            await refresh()
        }
    }

    private func observe(_ session: MeetingSession, system: SystemAudioSource?) {
        live = nil
        elapsed = 0
        snapshotTask = Task { for await snapshot in session.snapshots { live = Live(snapshot) } }
        clockTask = Task {
            while !Task.isCancelled {
                elapsed = session.elapsed
                try? await Task.sleep(for: .seconds(1))
            }
        }
        if let system { tapTask = Task { for await status in system.statuses { tapStatus = status } } }
    }

    private func stopObserving() {
        snapshotTask?.cancel(); clockTask?.cancel(); tapTask?.cancel()
        snapshotTask = nil; clockTask = nil; tapTask = nil
        tapStatus = nil
    }

    /// What the island and the live view warn about while recording: the system-audio permission, a transcript
    /// connection that is down (the audio still records).
    var liveWarning: String? {
        switch tapStatus {
        case .systemAudioSilent: return "The other side is silent. Allow Legato under System Settings, Privacy & Security, System Audio Recording."
        case .failed(let reason): return "System audio stopped: \(reason)"
        default: break
        }
        if live?.engineError != nil { return "Transcription is offline. The audio keeps recording." }
        if let audio = live?.audioError { return "Recording problem: \(audio)" }
        return nil
    }

    func showWindow() { windowRequests += 1 }

    // MARK: Notices

    /// Shows `text` in the island and the window: for `seconds`, or until it is read (`dismissNotice()`) when nil.
    func flash(_ text: String, seconds: Double? = 5) {
        notice = text
        noticeIsSticky = seconds == nil
        noticeTask?.cancel()
        guard let seconds else { return }
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    /// The notice was read.
    func dismissNotice() {
        noticeTask?.cancel()
        notice = nil
        noticeIsSticky = false
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? SonioxError, error == .missingKey {
            return "Add your Soniox key in Settings, API Keys, to record meetings. Nothing was recorded."
        }
        if let error = error as? SystemAudioSourceError {
            if case .coreAudio = error { return "System audio could not start. Allow Legato under System Settings, Privacy & Security, System Audio Recording." }
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: Saved meetings

    /// Reads the list again, one read at a time (`SerialReload`): the last read wins.
    func refresh() async { await reloads.run { [weak self] in await self?.reload() } }

    private func reload() async {
        let read = (try? await services.meetings()) ?? meetings
        var empty = Set<UUID>()
        for meeting in read where meeting.state != .recording {
            if !(await services.store.hasSegments(for: meeting.id)) { empty.insert(meeting.id) }
        }
        meetings = read
        if let id = phoneLive?.meetingID, read.contains(where: { $0.id == id && $0.phoneHandoff == .finished }) {
            phoneLive = nil
        }
        emptyTranscripts = empty
        revision += 1
        if let selection, !meetings.contains(where: { $0.id == selection }) { self.selection = nil }
        search()
    }

    func meeting(_ id: UUID?) -> Meeting? { id.flatMap { id in meetings.first { $0.id == id } } }

    /// The list: narrowed by the sidebar and by the search.
    var shown: [Meeting] {
        meetings.filter { sidebar.includes($0) && (searchHits?.contains($0.id) ?? true) }
    }

    func updateMetadata(_ id: UUID, _ metadata: MeetingMetadata) {
        Task {
            do { try await services.updateMetadata(meetingID: id, metadata) } catch { flash(Self.describe(error)) }
            await refresh()
        }
    }

    func renameSpeaker(_ id: UUID, person: PersonID, to name: String, at anchor: SpeakerNameAnchor? = nil) {
        Task {
            do { try await services.renameSpeaker(meetingID: id, person: person, to: name, at: anchor) } catch { flash(Self.describe(error)) }
            await refresh()
        }
    }

    /// Writes the summary, or writes it again after a failure. The failure stays on the meeting.
    func summarize(_ id: UUID) {
        Task {
            _ = try? await services.summarize(meetingID: id)
            await refresh()
        }
    }

    /// A stopped meeting too short to keep or without a transcript: Discard removes it without asking.
    func canDiscard(_ meeting: Meeting) -> Bool {
        meeting.id != services.activeMeetingID && meeting.isDiscardable(transcriptIsEmpty: emptyTranscripts.contains(meeting.id))
    }

    func delete(_ id: UUID) {
        Task {
            do { try await services.deleteMeeting(id: id) } catch { flash(Self.describe(error)) }
            await refresh()
        }
    }

    // MARK: Search

    private func search() {
        searchTask?.cancel()
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { searchHits = nil; return }
        let candidates = meetings
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            var hits = Set<UUID>()
            for meeting in candidates {
                if Task.isCancelled { return }
                if await services.store.matches(words, meeting: meeting) { hits.insert(meeting.id) }
            }
            if !Task.isCancelled { searchHits = hits }
        }
    }

    #if LEGATO_INTERNAL
    /// Preview only: shows `live` as the live meeting without a session, so the window and island can be drawn.
    func previewLive(_ live: Live, elapsed: TimeInterval) {
        self.live = live
        self.elapsed = elapsed
        phase = .recording
    }
    #endif
}

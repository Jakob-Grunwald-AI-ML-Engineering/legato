import Foundation
import Observation
import os
import Synchronization
import LegatoAgent
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoMeetings
import LegatoMeetingSpeakers
import LegatoRoom
import LegatoSoniox
import LegatoVocabulary
import LegatoVoiceIdentity

/// Why ``MeetingServices`` refused to do something.
public enum MeetingServicesError: Error, Equatable, LocalizedError {
    /// A meeting cannot start now: one records already, or a dictation runs.
    case refused(MeetingStartRefusal)
    case unknownMeeting
    case alreadySummarizing

    public var errorDescription: String? {
        switch self {
        case .refused(let refusal): refusal.message
        case .unknownMeeting: "This meeting no longer exists."
        case .alreadySummarizing: "The summary is already being written."
        }
    }
}

/// What the Mac app calls to record, process and summarize meetings: the factory of ``MeetingSession`` (one Soniox
/// stream with speakers on the mix of the microphone and the system audio), the after-stop chain, and the actions on
/// saved meetings.
///
/// - **Start/stop.** ``startMeeting(title:mic:system:dictationActive:)`` refuses while a meeting or a dictation
///   runs (``MeetingServicesError/refused(_:)``), fails before anything is recorded when the Soniox key is missing,
///   and returns the live session (its `snapshots` drive the transcript). ``stopMeeting()`` stops it and starts the
///   after-stop chain: the CAF recordings become m4a, the speakers are checked against the recording, then the Claude
///   summary when it is automatic.
/// - **Speakers.** After the meeting the recording is diarized on the device (``MeetingSpeakerCleaning``): people the live
///   engine heard as one are split, its duplicates merged, and the user's voice named "Me". Renames survive. If the check
///   cannot run, the meeting keeps the live engine's speakers.
/// - **Title.** A meeting still titled by its date gets a short title from Claude after its first summary
///   (``Meeting/titleIsAutomatic``); the user's own title is never replaced.
/// - **Calendar.** ``applyCalendarEvent(_:to:)`` gives a meeting still titled by its date the title and attendees of the
///   event it is for; that title is final, so the first summary does not retitle it. The lookup is the app's.
/// - **Dictation and composer** ask ``dictationRefusal`` and show its notice while a meeting records.
/// - **Summary.** Claude through the user's key, one request for the transcript (map-reduce only when it would not
///   fit). A failed summary leaves the meeting as it is and keeps the reason in ``Meeting/summaryFailure``;
///   ``summarize(meetingID:)`` is also the retry.
/// - **Launch.** ``recover()`` marks meetings that were recording as interrupted and finishes any after-stop chain
///   that was cut short.
@MainActor @Observable
public final class MeetingServices {
    public let settings: MeetingSettings
    public let store: MeetingStore

    /// The meeting that records now.
    public private(set) var activeMeetingID: UUID?
    /// Its session, for the live transcript.
    public private(set) var session: MeetingSession?
    /// Meetings whose after-stop chain runs.
    public private(set) var processing: Set<UUID> = []
    /// Meetings whose summary is being written.
    public private(set) var summarizing: Set<UUID> = []
    /// The step of the after-stop chain each meeting is in now (``MeetingListLogic/finishingStatus(_:)`` words it).
    public private(set) var runningSteps: [UUID: Meeting.Step] = [:]
    /// Called whenever the after-stop chain saved something of a meeting (a step done, the meeting finished), whoever
    /// started the chain: a stop, or ``recover()`` at launch. The apps reload what an open window shows of it.
    @ObservationIgnored public var onMeetingChanged: (@MainActor (UUID) -> Void)?
    /// Once the after-stop chain has finished saving audio, speakers and any summary.
    @ObservationIgnored public var onMeetingSettled: (@MainActor (UUID) async -> Void)?

    @ObservationIgnored private let sonioxKey: @Sendable () -> String
    @ObservationIgnored private let makeClaude: @Sendable () -> any LLMBackend
    @ObservationIgnored private let makeSocket: @Sendable () -> any SonioxSocket
    @ObservationIgnored private let requestVocabulary: RequestVocabulary?
    @ObservationIgnored private let personalPrompt: @Sendable () -> String
    @ObservationIgnored private let timing: SonioxMeetingEngine.Timing
    @ObservationIgnored private let speakerCleanup: (any MeetingSpeakerCleaning)?
    @ObservationIgnored private let liveSpeakers: LiveMeetingSpeakers?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var chains: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var speakerEdits: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    /// - Parameters:
    ///   - sonioxKey: read when a meeting starts and whenever a stream connects.
    ///   - claudeKeys: where the Claude key lives; the summary asks Claude with it.
    ///   - claudeBackend: replaces the Claude backend (tests).
    ///   - vocabularyURL: the user's vocabulary, sent to Soniox as terms.
    ///   - speakerCleanup: the after-meeting speaker check (the apps pass ``onDeviceSpeakerCleanup``); nil skips the step.
    public init(
        store: MeetingStore, settings: MeetingSettings, sonioxKey: @escaping @Sendable () -> String, claudeKeys: any APIKeyStore,
        claudeBackend: (any LLMBackend)? = nil, vocabularyURL: URL? = nil,
        personalPrompt: @escaping @Sendable () -> String = { ComposerWritingSettings().personalPrompt },
        makeSocket: @escaping @Sendable () -> any SonioxSocket = { URLSessionSonioxSocket() },
        timing: SonioxMeetingEngine.Timing = SonioxMeetingEngine.Timing(),
        speakerCleanup: (any MeetingSpeakerCleaning)? = nil, liveSpeakers: LiveMeetingSpeakers? = nil
    ) {
        self.store = store
        self.settings = settings
        self.sonioxKey = sonioxKey
        self.makeClaude = { claudeBackend ?? ClaudeBackend(keyStore: claudeKeys) }
        self.requestVocabulary = vocabularyURL.map { RequestVocabulary(fileURL: $0) }
        self.personalPrompt = personalPrompt
        self.makeSocket = makeSocket
        self.timing = timing
        self.speakerCleanup = speakerCleanup
        self.liveSpeakers = liveSpeakers
    }

    /// The speaker check of the apps: pyannote segmentation and speaker embeddings on the device, and the user's voice profile.
    public static var onDeviceSpeakerCleanup: any MeetingSpeakerCleaning { MeetingSpeakerCleanup() }

    #if os(macOS)
    public static func isolatedSpeakerCleanup(executable: URL) -> any MeetingSpeakerCleaning {
        IsolatedMeetingSpeakerCleanup(executable: executable, voiceRoot: VoiceIdentityService.defaultRoot)
    }
    #endif

    /// Live matching is opt-in per app. It uses the installed model when available, and the user's voice profile to
    /// tell the user's own speech on a Mac meeting (its embeddings stay in the session's memory).
    public static var onDeviceLiveSpeakers: LiveMeetingSpeakers {
        // On 65 labeled two-second AMI excerpts the largest different-speaker score was 0.585.
        // The extra margin between candidates is a conservative estimate.
        LiveMeetingSpeakers(minimumSimilarity: 0.65, minimumLead: 0.1, userProfile: {
            (try? await VoiceIdentityService.shared.profileSet().matchable(revision: VoiceIdentityService.modelRevision)) ?? []
        }) { samples in
            try await VoiceIdentityService.shared.embedding(samples: samples)
        }
    }

    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "meetings")

    // MARK: Arbitration

    /// A meeting records, or is about to.
    public var isRecording: Bool { activeMeetingID != nil || starting }

    /// What a dictation or composer start says when it is refused because a meeting records; nil when it may go ahead.
    public var dictationRefusal: String? { MeetingArbitration.dictationRefusal(meetingActive: isRecording) }

    // MARK: Recording

    /// A new meeting set up for now: titled by its date (a title the first summary may replace), the default summary
    /// sections ticked.
    public func newMeeting(id: UUID = UUID(), title: String? = nil, date: Date = Date()) -> Meeting {
        Meeting(
            id: id, title: title ?? "Meeting \(date.formatted(date: .abbreviated, time: .shortened))", date: date,
            sections: settings.defaultSectionIDs, titleIsAutomatic: title == nil)
    }

    /// The session for `meeting` without starting it: `mic` (and `system`) summed into one signal for one Soniox
    /// stream with speakers, the sources' audio recorded in the meeting's folder, the Room logged next to it.
    /// - Throws: whatever creating the meeting's folder or log throws.
    public func makeSession(
        meeting: Meeting, mic: any AudioSource, system: (any AudioSource)? = nil,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) async throws -> MeetingSession {
        let key = sonioxKey()
        let folder = try await store.createFolder(for: meeting.id)
        let log = try SessionLog(rootDirectory: await store.logRoot(for: meeting.id), sessionID: "log", secrets: [key])
        let terms = await vocabularyTerms()
        let engine = SonioxMeetingEngine(
            apiKey: sonioxKey, config: SonioxConfig(mode: "Meeting", personalPrompt: personalPrompt(), terms: terms, diarization: true),
            log: log, makeSocket: makeSocket, timing: timing)
        var sources = [MeetingSource(stream: .mic, source: mic)]
        if let system { sources.append(MeetingSource(stream: .system, source: system)) }
        return MeetingSession(
            meeting: meeting, sources: sources, engine: engine, store: store, sink: MeetingAudioWriter(folder: folder),
            clock: clock, liveSpeakers: liveSpeakers)
    }

    /// Starts a meeting and returns its live session.
    /// - Parameter dictationActive: a dictation or composition holds the microphone.
    /// - Throws: ``MeetingServicesError/refused(_:)``; `SonioxError.missingKey` without a Soniox key (nothing is
    ///   recorded); the error of a source that cannot start (a denied permission). A failed start leaves nothing behind.
    @discardableResult
    public func startMeeting(
        title: String? = nil, mic: any AudioSource, system: (any AudioSource)? = nil, dictationActive: Bool = false,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) async throws -> MeetingSession {
        if let refusal = MeetingArbitration.meetingRefusal(dictationActive: dictationActive, meetingActive: isRecording) {
            throw MeetingServicesError.refused(refusal)
        }
        starting = true
        defer { starting = false }
        let meeting = newMeeting(title: title)
        do {
            let session = try await makeSession(meeting: meeting, mic: mic, system: system, clock: clock)
            try await session.start()
            self.session = session
            activeMeetingID = meeting.id
            await speakerCleanup?.beginRecording(id: meeting.id, folder: store.folder(for: meeting.id))
            return session
        } catch {
            try? await store.deleteMeeting(id: meeting.id)
            throw error
        }
    }

    /// Stops the recording and starts the after-stop chain (see ``process(_:)``); `nil` when no meeting records.
    @discardableResult
    public func stopMeeting() async -> Meeting? {
        guard let session else { return nil }
        let meeting = await session.stop()
        self.session = nil
        activeMeetingID = nil
        beginChain(meeting.id)
        return meeting
    }

    /// Stops the recording and deletes everything of the meeting.
    public func discardMeeting() async {
        guard let session else { return }
        if let id = activeMeetingID { await speakerCleanup?.discardRecording(id: id) }
        await session.discard()
        self.session = nil
        activeMeetingID = nil
    }

    /// Titles the meeting after a calendar event: its title, with its attendees for the speaker names. Only a
    /// meeting still titled by its date takes it (a title the user typed stays, also when typed meanwhile), and the
    /// calendar title is not automatic any more, so the summary does not retitle it. Returns whether it was applied.
    @discardableResult
    public func applyCalendarEvent(_ event: CalendarEventInfo, to id: UUID) async -> Bool {
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return false }
        let applied = Mutex(false)
        _ = try? await store.update(id: id) { m in
            guard m.titleIsAutomatic else { return }
            m.title = title
            m.titleIsAutomatic = false
            m.attendees = event.attendees
            applied.withLock { $0 = true }
        }
        return applied.withLock { $0 }
    }

    // MARK: After stop

    /// The after-stop chain finalizes the speaker check and summarizes the corrected transcript when requested.
    /// On Mac the worker checks lossless tracks first so M4A conversion can overlap the summary. A `processing` meeting ends `finished`; an `interrupted` one stays so. A step that fails
    /// is tried again by ``recover()`` (the audio; the speakers while the meeting is unfinished) or by the user
    /// (``summarize(meetingID:)``).
    public func process(_ id: UUID) async {
        guard var meeting = try? await store.meeting(id: id), meeting.state == .processing || meeting.state == .interrupted
        else { return }
        defer {
            runningSteps[id] = nil
            onMeetingChanged?(id)
        }
        if !usesLosslessSpeakers, !meeting.completedSteps.contains(.audio) {
            meeting = await convertAudio(id, showStep: true) ?? meeting
        }
        if speakerCleanup != nil, !meeting.completedSteps.contains(.speakers) {
            runningSteps[id] = .speakers
            if let saved = await cleanSpeakers(id) {
                meeting = saved
                onMeetingChanged?(id)
            }
        }
        // A Mac worker reads the lossless tracks. Once it returns, conversion and summary can overlap.
        let shouldConvert = usesLosslessSpeakers && !meeting.completedSteps.contains(.audio)
        let conversion = shouldConvert ? Task { await self.convertAudio(id, showStep: false) } : nil
        if settings.summarizeAutomatically, !meeting.completedSteps.contains(.summary),
            !((try? await store.segments(for: id)) ?? []).isEmpty
        {
            runningSteps[id] = .summary
            _ = try? await summarize(meetingID: id)
            onMeetingChanged?(id)
        }
        if let conversion {
            if (try? await store.meeting(id: id))?.completedSteps.contains(.audio) == false {
                runningSteps[id] = .audio
            }
            _ = await conversion.value
        }
        _ = try? await store.update(id: id) {
            // A failed conversion must remain recoverable at next launch, even if its summary succeeded.
            if $0.state == .processing, $0.completedSteps.contains(.audio) { $0.state = .finished }
        }
    }

    private var usesLosslessSpeakers: Bool {
        #if os(macOS)
        speakerCleanup is IsolatedMeetingSpeakerCleanup
        #else
        false
        #endif
    }

    private func convertAudio(_ id: UUID, showStep: Bool) async -> Meeting? {
        if showStep { runningSteps[id] = .audio }
        let folder = await store.folder(for: id)
        let converted = await Task.detached(priority: .utility) {
            let report = MeetingAudioWriter.recover(folder: folder)
            guard report.failed.isEmpty else { return false }
            MeetingAudioWriter.discardLossless(in: folder)
            return true
        }.value
        guard converted else { return nil }
        let saved = try? await store.update(id: id) { $0.completedSteps.insert(.audio) }
        onMeetingChanged?(id)
        return saved
    }

    /// Checks the speakers against the recording and saves the result; the step is marked done only when it succeeded. A
    /// failure leaves the live engine's speakers (and the transcript) as they are. Returns the meeting as saved.
    private func cleanSpeakers(_ id: UUID) async -> Meeting? {
        guard let speakerCleanup, let meeting = try? await store.meeting(id: id) else { return nil }
        do {
            let folder = await store.folder(for: id)
            guard await store.hasSegments(for: id) else {
                await speakerCleanup.discardRecording(id: id)
                return try await store.update(id: id) { $0.completedSteps.insert(.speakers) }
            }
            // The helper reads the final transcript itself. In-process cleaners use this snapshot.
            let timed: [MeetingSegment]
            if usesLosslessSpeakers {
                timed = []
            } else {
                let segments = try await store.segments(for: id)
                timed = await Task.detached(priority: .utility) {
                    var timed = segments
                    RoomLogWords.fill(&timed, folder: folder)
                    return timed
                }.value
            }
            let analysis = try await speakerCleanup.analyze(meeting: meeting, segments: timed, folder: folder)

            // A rename or merge made while inference ran must be included in the replacement.
            await lockSpeakerEdits(for: id)
            defer { unlockSpeakerEdits(for: id) }
            guard let saved = try await analysis.save(to: store, id: id) else { return nil }
            let result = saved.result
            let (run, audio, voices) = (analysis.runSeconds, analysis.audioSeconds, analysis.timeline.clusterCount)
            let (parts, merges, added, user) = (result.addedSegments, result.merges.count, result.newPeople.count, result.user != nil)
            Self.log.info(
                "Speakers checked in \(run, format: .fixed(precision: 1)) s for \(audio, format: .fixed(precision: 0)) s of audio: \(voices) voices, \(parts) split parts, \(merges) merges, \(added) new people, user found: \(user) (\(analysis.userEvidence, privacy: .public)), name notes: \(result.nameNotes.count)")
            return saved.meeting
        } catch {
            Self.log.error("Speaker check failed, the meeting keeps the live speakers: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func lockSpeakerEdits(for id: UUID) async {
        if speakerEdits[id] == nil {
            speakerEdits[id] = []
        } else {
            await withCheckedContinuation { speakerEdits[id]?.append($0) }
        }
    }

    private func unlockSpeakerEdits(for id: UUID) {
        if speakerEdits[id]?.isEmpty == false {
            speakerEdits[id]?.removeFirst().resume()
        } else {
            speakerEdits[id] = nil
        }
    }

    /// Waits for the after-stop chain of `id`, if one runs.
    public func waitForProcessing(_ id: UUID) async { await chains[id]?.value }

    /// At launch: meetings still `recording` were cut off (they become `interrupted` with their audio), and a
    /// chain that was cut short runs again.
    public func recover() async {
        let live = activeMeetingID.map { Set([$0]) } ?? []
        let interrupted = (try? await MeetingRecovery.run(store: store, excluding: live)) ?? []
        let saved = (try? await store.meetings()) ?? []
        // Transcript timestamps stop during silence or disconnection. The recorded files, including
        // m4a from an earlier recovery, carry the rest of the meeting's timeline.
        for meeting in saved where meeting.state == .interrupted && meeting.phoneHandoff == nil && !live.contains(meeting.id) {
            let reader = MeetingAudioWriter(folder: await store.folder(for: meeting.id))
            var duration = meeting.duration
            for stream: TranscriptEvent.Stream in [.mic, .system, .mixed] {
                if let seconds = try? await reader.duration(of: stream), seconds.isFinite {
                    duration = max(duration, seconds)
                }
            }
            let lastSegment = ((try? await store.segments(for: meeting.id)) ?? []).map(\.end).max() ?? 0
            duration = max(duration, lastSegment, meeting.gaps.map(\.end).max() ?? 0,
                meeting.pausedRanges.map(\.end).max() ?? 0, meeting.mutedRanges.map(\.end).max() ?? 0)
            if duration > meeting.duration {
                let recoveredDuration = duration
                _ = try? await store.update(id: meeting.id) { $0.duration = max($0.duration, recoveredDuration) }
            }
        }
        let unfinished = saved.filter { $0.state == .processing && $0.phoneHandoff == nil && !live.contains($0.id) }.map(\.id)
        for id in Set(interrupted + unfinished) { beginChain(id) }
    }

    private func beginChain(_ id: UUID) {
        guard chains[id] == nil else { return }
        processing.insert(id)
        chains[id] = Task { [self] in
            await process(id)
            await onMeetingSettled?(id)
            chains[id] = nil
            processing.remove(id)
        }
    }

    // MARK: Summary

    /// Writes the meeting's summary with Claude (its ticked sections, notes, speakers' names and language) and
    /// returns it. This is Summarize, Regenerate and the retry after a failure: a failure is kept in
    /// ``Meeting/summaryFailure`` (the meeting and its transcript stay) and thrown.
    /// - Throws: ``MeetingServicesError/alreadySummarizing``, ``LLMError`` (`unavailable` without a Claude key).
    @discardableResult
    public func summarize(meetingID id: UUID) async throws -> String {
        guard !summarizing.contains(id) else { throw MeetingServicesError.alreadySummarizing }
        summarizing.insert(id)
        defer { summarizing.remove(id) }
        do {
            guard let meeting = try await store.meeting(id: id) else { throw MeetingServicesError.unknownMeeting }
            let segments = try await store.segments(for: id)
            let notes = (try? await store.notes(for: id)) ?? ""
            let picked = settings.sections(for: meeting)
            let ticked = picked.isEmpty ? SummarySection.resolve(SummarySection.defaultIDs, in: SummarySection.builtIns) : picked
            let backend = makeClaude()
            if case .unavailable(let reason) = await backend.availability { throw LLMError.unavailable(reason: reason) }
            let text = try await MeetingSummarizer(
                backend: backend, sections: ticked, notes: notes, language: meeting.locale, speakers: meeting.speakers
            ).summarize(segments: segments)
            let ids = ticked.map(\.id)
            try await store.saveSummary(
                text, backendID: backend.id, sections: ids, speakers: SummarySpeakers(meeting: meeting, segments: segments), for: id)
            try await store.update(id: id) { m in
                if m.sections == nil { m.sections = ids }
                m.completedSteps.insert(.summary)
                m.summaryFailure = nil
            }
            if meeting.titleIsAutomatic { await retitle(id, fromSummary: text, backend: backend) }
            return text
        } catch {
            if !(error is CancellationError) {
                let message = Self.failureText(error)
                _ = try? await store.update(id: id) { $0.summaryFailure = message }
            }
            throw error
        }
    }

    /// Replaces the date title with one Claude suggests from the summary, when the title is still automatic. A
    /// failed or unusable reply keeps the date title. The check is made again when saving, so a title the user
    /// typed meanwhile stays.
    private func retitle(_ id: UUID, fromSummary summary: String, backend: any LLMBackend) async {
        guard let title = await MeetingTitle(backend: backend).title(forSummary: summary) else { return }
        _ = try? await store.update(id: id) { m in
            guard m.titleIsAutomatic else { return }
            m.title = title
            m.titleIsAutomatic = false
        }
    }

    /// What the user reads when a summary failed.
    static func failureText(_ error: any Error) -> String {
        switch error {
        case LLMError.unavailable(let reason):
            reason.contains("No Claude API key")
                ? "Add your Claude API key in Settings, then try the summary again." : "Claude is not available: \(reason)."
        case LLMError.guardrail: "Claude declined to summarize this meeting."
        case LLMError.contextTooLong: "This transcript is too long for Claude to summarize."
        case LLMError.emptyResponse: "Nothing was transcribed, so there is nothing to summarize."
        case LLMError.failed(let message): message
        default: error.localizedDescription
        }
    }

    // MARK: Saved meetings

    /// Newest first.
    public func meetings() async throws -> [Meeting] { try await store.meetings() }

    /// Gives a person of the meeting a name. Another person with that name merges with this one, in the segments
    /// too. The summaries written before it follow: the old name is written as the new one in their text.
    /// While the meeting records the session owns the people and does it.
    /// - Parameter anchor: the turn the rename was opened from: the name follows whoever spoke there after the meeting's
    ///   speaker check (``SpeakerInfo/nameAnchor``).
    public func renameSpeaker(meetingID id: UUID, person: PersonID, to name: String, at anchor: SpeakerNameAnchor? = nil) async throws {
        if id == activeMeetingID, let session {
            await session.renameSpeaker(person, to: name, at: anchor)
            return
        }
        await lockSpeakerEdits(for: id)
        defer { unlockSpeakerEdits(for: id) }
        guard let meeting = try await store.meeting(id: id) else { throw MeetingServicesError.unknownMeeting }
        guard let oldName = meeting.speakers[person]?.name else { return }
        var directory = SpeakerDirectory(meeting: meeting)
        let merge = directory.rename(person, to: name, at: anchor)
        let renamed = directory
        let shownName = renamed.displayName(of: merge?.into ?? person)
        try await store.update(id: id) { m in
            renamed.save(into: &m)
            // A note about the name the person had is settled by the user's own choice.
            m.nameNotes.removeAll { $0.name == oldName }
            for index in m.nameNotes.indices where m.nameNotes[index].other == oldName { m.nameNotes[index].other = shownName }
        }
        if let merge {
            try await store.replaceSegments(merge.apply(to: try await store.segments(for: id)), for: id)
        }
        guard let newName = renamed.displayName(of: merge?.into ?? person), newName != oldName else { return }
        for summary in try await store.summaries(for: id) {
            let text = SummaryNames.replacing(oldName, with: newName, in: summary.text)
            // The text now says the new name, so the summary's speakers do too; a merge still changes who said what.
            var speakers = summary.speakers
            if merge == nil, speakers?.names[person] != nil { speakers?.names[person] = newName }
            guard text != summary.text || speakers != summary.speakers else { continue }
            try await store.saveSummary(text, backendID: summary.backendID, sections: summary.sections, speakers: speakers, for: id)
        }
    }

    /// The newest summary was written with other speakers than the meeting has now (names, or who said what): the
    /// meeting offers Regenerate. False without a summary, and for one written before its speakers were kept.
    public func summarySpeakersChanged(meetingID id: UUID) async -> Bool {
        guard let meeting = try? await store.meeting(id: id),
              let summary = MeetingListLogic.shownSummary(in: (try? await store.summaries(for: id)) ?? []),
              let segments = try? await store.segments(for: id)
        else { return false }
        return MeetingListLogic.speakersChanged(summary, now: SummarySpeakers(meeting: meeting, segments: segments))
    }

    /// Retitles the meeting and files it: client, project and tags (see ``MeetingMetadata``). Throws
    /// ``MeetingServicesError/unknownMeeting`` for a meeting that is gone. Works while the meeting records:
    /// the session saves only the fields it owns.
    @discardableResult
    public func updateMetadata(meetingID id: UUID, _ metadata: MeetingMetadata) async throws -> Meeting {
        guard let meeting = try await store.updateMetadata(id: id, metadata) else { throw MeetingServicesError.unknownMeeting }
        return meeting
    }

    /// Removes a saved meeting and everything of it. A meeting that records is not touched.
    public func deleteMeeting(id: UUID) async throws {
        guard id != activeMeetingID else { return }
        await lockSpeakerEdits(for: id)
        defer { unlockSpeakerEdits(for: id) }
        try await store.deleteMeeting(id: id)
    }

    /// The newest summary, as written; nil when there is none.
    public func summaryText(meetingID id: UUID) async throws -> String? {
        MeetingListLogic.shownSummary(in: try await store.summaries(for: id))?.text
    }

    /// The meeting as Markdown: title, date, duration, summary, notes, transcript (named speakers, gaps noted).
    public func markdown(meetingID id: UUID) async throws -> String {
        try await export(id, withSummary: true)
    }

    /// The header and the transcript only.
    public func transcriptMarkdown(meetingID id: UUID) async throws -> String {
        try await export(id, withSummary: false)
    }

    private func export(_ id: UUID, withSummary: Bool) async throws -> String {
        guard let meeting = try await store.meeting(id: id) else { throw MeetingServicesError.unknownMeeting }
        return MarkdownExporter.markdown(
            meeting: meeting, segments: try await store.segments(for: id),
            summary: withSummary ? try await summaryText(meetingID: id) : nil,
            notes: withSummary ? try await store.notes(for: id) : nil)
    }

    private func vocabularyTerms() async -> [String] {
        await requestVocabulary?.sonioxTerms() ?? []
    }
}

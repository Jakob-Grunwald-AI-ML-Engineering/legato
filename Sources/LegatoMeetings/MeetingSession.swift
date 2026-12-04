import Foundation
import LegatoCore
import Synchronization
import os

/// One captured source of a meeting: where its audio comes from. The sources are summed by a
/// ``MeetingMixer`` into the one signal a single engine transcribes.
public struct MeetingSource: Sendable {
    public var stream: TranscriptEvent.Stream
    public var source: any AudioSource

    public init(stream: TranscriptEvent.Stream, source: any AudioSource) {
        self.stream = stream
        self.source = source
    }
}

/// Everything a live meeting view shows, republished on change (at most four times a second).
public struct MeetingSnapshot: Sendable, Equatable {
    public var meeting: Meeting
    /// Finished segments, ordered by start.
    public var segments: [MeetingSegment]
    /// The tentative text of the segment in progress, under `.mixed`.
    public var volatile: [TranscriptEvent.Stream: String]
    public var mutedStreams: Set<TranscriptEvent.Stream>
    /// The engine failed (under `.mixed`); the audio is still recorded.
    public var engineErrors: [TranscriptEvent.Stream: String]
    /// The recording sink failed; audio may be missing.
    public var audioError: String?
    /// Saving segments or the meeting failed.
    public var saveError: String?
    /// The meeting is paused: every source is silent.
    public var isPaused: Bool
}

/// A running meeting: several ``MeetingSource``s summed by a ``MeetingMixer``, and ONE engine that transcribes
/// the mix, so the transcript is one continuous stream of `.mixed` segments. The engine tells speakers apart
/// (``TranscriptEvent/speaker``); the session turns its labels into people.
///
/// - **One timeline.** The meeting begins when the first source has started (`t0`); each source is routed from
///   the moment it starts, so every recording and every segment time is seconds since `t0`.
/// - **One placement rule.** The ``MeetingMixer`` alone decides where each chunk of a source belongs on the
///   timeline (by its own sample count, re-placed by the clock when the count has gone wrong; see there), and each
///   source's own track follows it: before a chunk is written, the silence between the track's end and the place
///   the mixer gave it is written first (a lead or gap over ``alignmentTolerance``). A source that starts late, that
///   stalls without saying so, or whose clock is slower than the host's so leaves silence in its track exactly where
///   the mix had silence for it, and the track stays as long as the mix and in step with it. A source that reports a
///   restart (``ResumableAudioSource/resumptions``) has its gap filled at once (``fillGap(stream:)``); the track's
///   length (`covered`) is the one counter both fills go by, so a gap is never filled twice. The opposite case, a
///   chunk the mixer places earlier than the track's end (a count that ran ahead of the clock), cannot be undone in
///   a file already written: it is logged and the track runs that much late until a later gap absorbs it. Muted and
///   paused audio is written as silence of the same length, placed the same way.
/// - **The mix.** It is cut every 100 ms, a little behind the clock so late chunks still make it; at the stop
///   it is cut to the stop time, partial last frame included: the mix is exactly as long as the meeting, however
///   long stopping the sources takes. The engine hears it in its own format; the sink records each source
///   and, with several sources, the mix on `.mixed`. With one source its track is the mix.
/// - **Speakers.** The engine labels each final segment with a speaker of its own ("1", "2", …); the first
///   time a label appears it becomes a person (``Meeting/speakers``, "Speaker N"), and the segment names that person.
///   A rename while recording goes through ``renameSpeaker(_:to:at:)``; a person renamed to another's name is merged
///   into that person, in the segments too. The name is bound to the turn it was given at (``SpeakerInfo/nameAnchor``),
///   so the after-meeting cleanup can make it follow that voice.
/// - **Me, live (Mac).** With the microphone and the system audio both recorded, the mixer measures each track's
///   loudness and the session keeps the last minute of it with the mix (``LiveMeetingSpeakers``). A final segment loud
///   on the microphone is the user's, by the rules the after-meeting cleanup uses (``MeetingSelf``), and goes to one
///   person named "Me" whatever label the engine gave it; with a voice profile and an embedder, the labels' microphone
///   speech is compared with it too (``LiveMeetingSpeakers/LiveUser``). A label whose words are mostly the user's gets
///   no person of its own. Remote speech keeps the engine's labels.
/// - **Gaps.** An engine whose connection was down reports the stretch it never heard
///   (``TranscriptEvent/isGap``); the session records it as a ``TranscriptGap`` on the meeting.
/// - **Pause** silences every source (and the mix) and records one ``PausedRange``; **mute** silences one
///   stream and records a ``MutedRange``; the two are independent, and the sink records silence for both.
///   **Discard** stops everything and removes the meeting's folder.
/// - Events are tagged `.mixed` and timed from the event's range, else from `clock`.
/// - An engine that fails or lags never holds the recording back: its feed keeps only the newest ~30 s and is
///   ended when the engine fails, while the sink keeps writing.
/// - Finished segments are saved to the ``MeetingStore`` as they arrive; a merge of two people rewrites the file.
///   Snapshots go out at most four times a second, the newest state always last.
public actor MeetingSession {
    /// Latest state; only the newest unread snapshot is kept.
    public nonisolated let snapshots: AsyncStream<MeetingSnapshot>
    private let snapshotSink: AsyncStream<MeetingSnapshot>.Continuation

    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "meeting-session")
    /// A source's track may end this far from where the mixer placed its next chunk before silence is written to
    /// close the gap: one power frame (``TrackEnergy/frame``, 20 ms), the resolution the after-meeting speaker
    /// cleanup reads the tracks at. Smaller shortfalls carry over and are closed once they add up to more.
    static let alignmentTolerance: TimeInterval = TrackEnergy.frame
    /// How far behind the clock the mix runs, so a chunk that arrives a little late still makes its frame.
    private static let mixLatency: TimeInterval = 0.2
    private static let mixTick: Duration = .milliseconds(50)
    /// The least time between two snapshots.
    private static let snapshotInterval: Duration = .milliseconds(250)
    /// Bounds the extra wait after capture and transcription finish, even if the embedder cannot be cancelled.
    private static let voiceDrainLimit: Duration = .milliseconds(500)

    private var meeting: Meeting
    private let sources: [MeetingSource]
    private let engine: any DictationEngine
    private let locale: Locale?
    private let store: MeetingStore
    private let sink: any MeetingAudioSink
    private let clock: @Sendable () -> TimeInterval
    private let feedCapacity: Int
    private let liveSpeakers: LiveMeetingSpeakers?
    /// The clock value at the meeting's beginning; nil until the first source has started.
    private nonisolated let origin = Mutex<TimeInterval?>(nil)

    private var mixer = MeetingMixer()
    private var mixFormat: AudioFormatSpec?
    /// Where the mix ends: the stop time, once the meeting stops.
    private var mixEnd: TimeInterval?
    private var tickerTask: Task<Void, Never>?
    private var engineFeed: AsyncStream<AudioChunk>.Continuation?
    private var engineTask: Task<Void, Never>?

    // Speakers
    private var directory: SpeakerDirectory
    /// The engine's speaker label → person id.
    private var labelPerson: [String: PersonID] = [:]
    private var voiceTracker: LiveMeetingSpeakers.Tracker?
    /// The user's segments, on a Mac meeting (both tracks); nil otherwise.
    private var liveUser: LiveMeetingSpeakers.LiveUser?
    /// The person the user's segments go to ("Me"), once one was heard.
    private var userPerson: PersonID?
    /// The live label and track of each segment judged for the user, to move it again when its label changes sides.
    private var segmentLabels: [UUID: (label: String, side: MeetingSelf.Side?)] = [:]
    /// The voice profile can be compared (it was loaded and is not empty).
    private var comparesProfile = false
    private var voiceExcerpts: AsyncStream<LiveMeetingSpeakers.Excerpt>.Continuation?
    private var voiceCompletion: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
    private var voiceTask: Task<Void, Never>?

    // Segments
    private var segments: [MeetingSegment] = []
    private var volatile: String?
    /// When the segment in progress was first heard.
    private var firstHeard: TimeInterval?
    private var engineError: String?

    // Mute and pause
    /// When each currently muted stream was muted.
    private var mutedSince: [TranscriptEvent.Stream: TimeInterval] = [:]
    /// When the meeting was paused, while it is.
    private var pausedSince: TimeInterval?

    private var audioError: String?
    private var saveError: String?
    /// Seconds of the meeting timeline each stream's recording covers (offset, audio and silence).
    private var covered: [TranscriptEvent.Stream: TimeInterval] = [:]
    private var sourceFrameEnds: [TranscriptEvent.Stream: Double] = [:]
    private var sourceTasks: [Task<Void, Never>] = []
    private var resumeTasks: [Task<Void, Never>] = []
    /// Saves run one after another, in the order they were queued.
    private var saveTail: Task<Void, Never>?
    private var lastPublish: ContinuousClock.Instant?
    private var publishTask: Task<Void, Never>?
    private var started = false
    private var stopped = false
    private var tearingDown = false
    private var discarded = false

    /// - Parameters:
    ///   - locale: the language `engine` prepares for; nil lets it choose.
    ///   - clock: an increasing clock in seconds, on any origin. The meeting begins when the first source has
    ///     started; times are measured from there.
    ///   - feedCapacity: how many source-sized chunks (~20 ms) the engine's feed holds before the oldest are
    ///     dropped (~30 s); it holds a fifth as many 100 ms frames of the mix.
    public init(
        meeting: Meeting, sources: [MeetingSource], engine: any DictationEngine, locale: Locale? = nil,
        store: MeetingStore, sink: any MeetingAudioSink,
        clock: @escaping @Sendable () -> TimeInterval, feedCapacity: Int = 1_500,
        liveSpeakers: LiveMeetingSpeakers? = nil
    ) {
        self.meeting = meeting
        meetingID = meeting.id
        self.sources = sources
        self.engine = engine
        self.locale = locale
        self.directory = SpeakerDirectory(meeting: meeting)
        self.store = store
        self.sink = sink
        self.clock = clock
        self.feedCapacity = max(1, feedCapacity)
        self.liveSpeakers = liveSpeakers
        (snapshots, snapshotSink) = AsyncStream.makeStream(of: MeetingSnapshot.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// The meeting this session records.
    public nonisolated let meetingID: UUID

    /// Seconds since the meeting began; 0 before it has. The same timeline as the segments and mute ranges.
    public nonisolated var elapsed: TimeInterval {
        guard let t0 = origin.withLock({ $0 }) else { return 0 }
        return max(0, clock() - t0)
    }

    /// Prepares the engine, starts every source (each is routed as soon as it has started), and saves the
    /// meeting as `recording`. If anything fails, or the calling task is cancelled (checked after the engine
    /// and after each source, since a model load cannot be interrupted), the sources already running are
    /// stopped and the error is rethrown.
    public func start() async throws {
        guard !started else { return }
        started = true
        do {
            let format = try await engine.prepare(locale: locale)
            // A model load cannot be interrupted; once it returns, a cancelled start stops here.
            try Task.checkCancellation()
            mixFormat = format
            mixer = MeetingMixer(sampleRate: format.sampleRate)
            for entry in sources {
                try Task.checkCancellation()
                let chunks = try await entry.source.start(format: format)
                let startedAt = clock()
                let t0 = origin.withLock { o -> TimeInterval in
                    if o == nil { o = startedAt }
                    return o!
                }
                await beginSource(entry, chunks: chunks, offset: max(0, startedAt - t0))
            }
            try Task.checkCancellation()
            origin.withLock { if $0 == nil { $0 = clock() } }
            meeting.state = .recording
            try await store.create(meeting)
            beginLiveSpeakers(format)
            beginEngine(format)
            startTicker()
        } catch {
            await teardown(flushMix: false)
            throw error
        }
        publishNow()
    }

    /// A source restarted (it calls this through ``ResumableAudioSource/resumptions``): in the mix its next
    /// sample comes no earlier than now, however short the gap; its own track has what it is missing, up to now,
    /// filled with silence at once, where shortfalls under ``MeetingSilence/tolerance`` are left to the next chunk's
    /// placement (see the type's notes), which also covers chunks delivered right after the restart.
    public func fillGap(stream: TranscriptEvent.Stream) async {
        guard started, !stopped, !tearingDown, let have = covered[stream] else { return }
        let now = elapsed
        mixer.skip(stream, until: now)
        let missing = MeetingSilence.deficit(elapsed: now, delivered: have)
        guard missing > 0 else { return }
        covered[stream] = have + missing
        await writeSilence(missing, stream: stream)
    }

    /// Mutes or unmutes one stream. Manual and automatic mute both come through here. Nothing changes once the
    /// meeting has stopped.
    public func setMuted(_ muted: Bool, stream: TranscriptEvent.Stream) {
        guard started, !stopped else { return }
        if muted {
            guard mutedSince[stream] == nil else { return }
            mutedSince[stream] = elapsed
            mixer.mute(stream, at: elapsed)
        } else if let since = mutedSince.removeValue(forKey: stream) {
            mixer.unmute(stream, at: elapsed)
            meeting.mutedRanges.append(MutedRange(stream: stream, start: since, end: elapsed))
            saveMeeting()
        }
        publish()
    }

    /// Silences every source until ``resume()``. The recording keeps running (silence on every track), so the
    /// timeline holds; the pause is recorded as one ``PausedRange``, separate from the per-stream mutes.
    public func pause() {
        guard started, !stopped, pausedSince == nil else { return }
        pausedSince = elapsed
        mixer.pause(at: elapsed)
        publish()
    }

    public func resume() {
        guard !stopped, let since = pausedSince else { return }
        pausedSince = nil
        mixer.resume(at: elapsed)
        meeting.pausedRanges.append(PausedRange(start: since, end: elapsed))
        saveMeeting()
        publish()
    }

    /// Ends capture, drains the engine, closes any open mute or pause and finishes the recording. The meeting
    /// is saved as `processing`, ready for the after-stop chain.
    @discardableResult
    public func stop() async -> Meeting {
        guard !stopped else { return meeting }
        stopped = true
        let now = elapsed
        mixEnd = now
        await withTaskCancellationHandler {
            await teardown(flushMix: true)
        } onCancel: {
            Task { await self.endLiveSpeakers() }
        }

        for (stream, since) in mutedSince.sorted(by: { $0.value < $1.value }) {
            meeting.mutedRanges.append(MutedRange(stream: stream, start: since, end: now))
        }
        mutedSince = [:]
        if let since = pausedSince {
            meeting.pausedRanges.append(PausedRange(start: since, end: now))
            pausedSince = nil
        }
        meeting.duration = now
        meeting.state = .processing
        meeting.speakers = directory.speakers
        await saveTail?.value
        do {
            let (muted, paused, gaps, duration, state, speakers) =
                (meeting.mutedRanges, meeting.pausedRanges, meeting.gaps, meeting.duration, meeting.state, meeting.speakers)
            if let merged = try await store.update(id: meeting.id, { m in
                m.mutedRanges = muted
                m.pausedRanges = paused
                m.gaps = gaps
                m.duration = duration
                m.state = state
                for (id, info) in speakers where m.speakers[id] == nil && m.mergedSpeakers[id] == nil { m.speakers[id] = info }
            }) {
                meeting = merged
                directory = SpeakerDirectory(meeting: merged)
            }
        } catch { saveError = "\(error)" }
        do { try await sink.finish() } catch { audioError = "\(error)" }
        publishNow()
        snapshotSink.finish()
        return meeting
    }

    /// Gives a person a name while the meeting runs. Another person with that name merges with this one. The
    /// session owns the people while it records, so the rename goes through it: it shows in the next snapshot, is
    /// saved, and the engine's later labels keep it (they only add people for labels never seen).
    /// - Parameter anchor: the turn the name was given at, which the name follows after the meeting.
    public func renameSpeaker(_ person: PersonID, to name: String, at anchor: SpeakerNameAnchor? = nil) {
        guard !stopped, !discarded, directory.speakers[person] != nil else { return }
        let merge = directory.rename(person, to: name, at: anchor)
        saveSpeakerChange(merge)
    }

    private func saveSpeakerChange(_ merge: SpeakerDirectory.Merge?) {
        directory.save(into: &meeting)
        if let merge {
            // The engine's label for the merged person is the other person's from now on.
            for (label, owner) in labelPerson where owner == merge.from { labelPerson[label] = merge.into }
            if userPerson == merge.from { userPerson = merge.into }
            voiceTracker?.forget(merge.from)
            segments = merge.apply(to: segments)
            let all = segments
            save { [store, id = meeting.id] in try await store.replaceSegments(all, for: id) }
        }
        let (people, merged) = (directory.speakers, directory.merged)
        save { [store, id = meeting.id] in
            try await store.update(id: id) { m in
                m.speakers = people
                m.mergedSpeakers = merged
            }
        }
        publish()
    }

    /// Stops the capture and removes the meeting: its folder and everything recorded or saved in it. Nothing
    /// of the meeting is kept, and a later ``stop()`` does nothing.
    public func discard() async {
        guard !discarded else { return }
        discarded = true
        endLiveSpeakers()
        publishTask?.cancel()
        if !stopped {
            stopped = true
            if started { await teardown(flushMix: false) }
        }
        await saveTail?.value
        try? await sink.finish()  // close the files before their folder goes
        try? await store.deleteMeeting(id: meeting.id)
        snapshotSink.finish()
    }

    // MARK: Sources

    private func beginSource(_ input: MeetingSource, chunks: AsyncStream<AudioChunk>, offset: TimeInterval) async {
        let stream = input.stream
        covered[stream] = offset
        mixer.begin(stream, at: offset)
        if offset > 0 { await writeSilence(offset, stream: stream) }

        sourceTasks.append(Task { [self] in
            for await chunk in chunks { await route(chunk, stream: stream) }
            await sourceEnded(stream)
        })
        if let source = input.source as? any ResumableAudioSource {
            let resumptions = source.resumptions
            resumeTasks.append(Task { [self] in
                for await _ in resumptions { await fillGap(stream: stream) }
            })
        }
    }

    /// Stops the ticker and the sources, cuts the rest of the mix (to ``mixEnd``) when `flushMix`, lets the
    /// engine deliver what is left, then ends it.
    private func teardown(flushMix: Bool) async {
        tearingDown = true
        if !flushMix || Task.isCancelled { endLiveSpeakers() }
        tickerTask?.cancel()
        await tickerTask?.value
        tickerTask = nil
        for entry in sources { await entry.source.stop() }
        for task in sourceTasks { await task.value }
        for task in resumeTasks { task.cancel() }
        if flushMix, let mixEnd { await emitMix(flushingTo: mixEnd) }
        engineFeed?.finish()
        engineFeed = nil
        try? await engine.finish()
        await engineTask?.value
        if flushMix { await drainLiveSpeakers() }
        sourceTasks = []
        resumeTasks = []
        engineTask = nil
    }

    private func route(_ chunk: AudioChunk, stream: TranscriptEvent.Stream) async {
        let silenced = mutedSince[stream] != nil || pausedSince != nil
        let perSecond = chunk.format.sampleRate * Double(max(1, chunk.format.channelCount))
        let seconds = Double(chunk.samples.count) / perSecond
        // The mixer places the chunk (and silences what was muted or paused when it was heard, by its timestamp);
        // the track follows that place.
        let have = covered[stream, default: 0]
        let arrival = elapsed
        let gap = sourceGap(before: chunk, stream: stream, seconds: seconds)
        // A sample-clock jump can also mean the device re-anchored. Only advance through elapsed time.
        let measuredGap = min(gap, max(0, arrival - have - seconds))
        mixer.skip(stream, seconds: measuredGap)
        var lead: TimeInterval = 0
        if let placed = mixer.append(chunk.samples, from: stream, at: arrival) {
            let shift = placed - have
            if shift > Self.alignmentTolerance || (measuredGap > 0 && shift > 0) {
                lead = shift
            } else if shift < -Self.alignmentTolerance {
                let early = String(format: "%.3f", -shift), at = String(format: "%.3f", have)
                Self.log.notice("\(stream.rawValue, privacy: .public) audio placed \(early, privacy: .public) s before its track's end at \(at, privacy: .public) s; the track runs late by that much")
            }
        }
        covered[stream] = have + lead + seconds
        do {
            if lead > 0 { try await sink.writeSilence(seconds: lead, stream: stream) }
            if silenced {
                try await sink.writeSilence(seconds: seconds, stream: stream)
            } else {
                try await sink.write(chunk, stream: stream)
            }
        } catch {
            audioError = "\(error)"
            publish()
        }
    }

    private func sourceGap(before chunk: AudioChunk, stream: TranscriptEvent.Stream, seconds: TimeInterval) -> TimeInterval {
        guard let position = chunk.sourceFramePosition, position.isFinite, seconds > 0 else {
            sourceFrameEnds.removeValue(forKey: stream)
            return 0
        }
        let end = position + seconds * chunk.format.sampleRate
        guard let previousEnd = sourceFrameEnds.updateValue(end, forKey: stream) else { return 0 }
        let skipped = position - previousEnd
        // Resampling can round a callback's duration by a fraction of a frame.
        return skipped > 1 ? skipped / chunk.format.sampleRate : 0
    }

    private func writeSilence(_ seconds: TimeInterval, stream: TranscriptEvent.Stream) async {
        do { try await sink.writeSilence(seconds: seconds, stream: stream) } catch {
            audioError = "\(error)"
            publish()
        }
    }

    /// A source's chunk stream ended without the meeting asking for it (a failed restart): the recording of
    /// that stream stops there.
    private func sourceEnded(_ stream: TranscriptEvent.Stream) {
        guard !tearingDown else { return }
        let name = stream == .mic ? "microphone" : "system audio"
        let message = "The \(name) stopped delivering audio, so the rest of it is not recorded."
        audioError = audioError.map { $0.contains(message) ? $0 : "\($0) \(message)" } ?? message
        publish()
    }

    // MARK: Engine

    private func beginEngine(_ format: AudioFormatSpec) {
        // Newest audio wins: an engine that lags drops the oldest rather than growing without bound.
        let (audio, feed) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(max(1, feedCapacity / 5)))
        engineFeed = feed
        let results = engine.transcribe(audio)
        engineTask = Task { [self] in
            do {
                for try await event in results { handle(event) }
            } catch {
                engineFailed(error)
            }
        }
    }

    private func engineFailed(_ error: any Error) {
        engineError = "\(error)"
        volatile = nil
        // No one reads this feed any more; the sink keeps recording the audio.
        engineFeed?.finish()
        engineFeed = nil
        publish()
    }

    // MARK: The mix

    private func startTicker() {
        tickerTask = Task { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.mixTick)
                if Task.isCancelled { break }
                await emitMix(flushingTo: nil)
            }
        }
    }

    /// Cuts the mix up to `end` (the meeting's length, partial last frame included), or while running up to a
    /// little behind now (never past the stop), and sends it to the engine and the sink.
    private func emitMix(flushingTo end: TimeInterval?) async {
        guard let format = mixFormat else { return }
        let frames: [[Float]]
        if let end {
            frames = mixer.flush(to: end)
        } else {
            frames = mixer.advance(to: min(mixEnd ?? .infinity, max(0, elapsed - Self.mixLatency)))
        }
        let levels = mixer.takeLevels()
        for (index, samples) in frames.enumerated() {
            let chunk = AudioChunk(samples: samples, format: format)
            if case .dropped? = engineFeed?.yield(chunk) {
                // The engine clocks what it receives by sample count. A feed drop can shift its timestamps, so neither
                // the voices nor the tracks' loudness line up with its segments any more.
                endLiveSpeakers()
                voiceTracker = nil
                liveUser = nil
            } else {
                voiceTracker?.append(samples, levels: levels.indices.contains(index) ? levels[index] : [:])
            }
            // With one source, its own track is the mix.
            guard sources.count > 1 else { continue }
            do { try await sink.write(chunk, stream: .mixed) } catch {
                audioError = "\(error)"
                publish()
            }
        }
    }

    // MARK: Speakers

    private func person(for label: String) -> PersonID {
        // A label whose person went into Me gets a person of its own again for speech that is not the user's.
        if let known = labelPerson[label], known != userPerson { return known }
        let before = directory
        let id = directory.add()
        labelPerson[label] = id
        if directory != before {
            meeting.speakers = directory.speakers
            saveMeeting()
        }
        return id
    }

    /// The Mac's two tracks are both recorded: the session can tell the user's segments live.
    private var hasBothTracks: Bool {
        let streams = Set(sources.map(\.stream))
        return streams.contains(.mic) && streams.contains(.system)
    }

    private func beginLiveSpeakers(_ format: AudioFormatSpec) {
        guard liveSpeakers != nil || hasBothTracks, format.sampleRate == Double(LiveMeetingSpeakers.sampleRate), format.channelCount == 1
        else { return }
        voiceTracker = LiveMeetingSpeakers.Tracker(settings: liveSpeakers)
        if hasBothTracks {
            mixer.measuresLevels = true
            liveUser = LiveMeetingSpeakers.LiveUser()
        }
        guard let liveSpeakers else { return }
        let (excerpts, continuation) = AsyncStream.makeStream(
            of: LiveMeetingSpeakers.Excerpt.self, bufferingPolicy: .bufferingNewest(LiveMeetingSpeakers.queuedExcerpts))
        let completion = AsyncStream.makeStream(of: Void.self)
        voiceExcerpts = continuation
        voiceCompletion = completion
        let wantsProfile = hasBothTracks
        voiceTask = Task.detached(priority: .utility) { [weak self] in
            defer { completion.continuation.finish() }
            // Kept in this task's memory only, like every embedding of the meeting.
            let profile = wantsProfile ? await liveSpeakers.userProfile() : []
            if !profile.isEmpty { await self?.profileLoaded() }
            for await excerpt in excerpts {
                let samples = excerpt.samples()
                let power = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
                // Conference speech can be quiet, but digital silence or nonfinite samples are never evidence.
                guard power.isFinite, power > 0 else { continue }
                do {
                    let vector = try await liveSpeakers.embed(samples)
                    guard !Task.isCancelled else { return }
                    guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { continue }
                    if let label = excerpt.userCheck {
                        let scores = profile.filter { $0.count == vector.count }.map { SpeakerClustering.dot($0, vector) }
                        if let best = scores.max() { await self?.recordUserScore(best, label: label, segments: excerpt.segments) }
                        continue
                    }
                    let evidence = LiveMeetingSpeakers.Evidence(range: excerpt.range, vector: vector)
                    await self?.recordVoice(evidence, for: excerpt.person)
                } catch {
                    // A missing model must not hold up the meeting. The after-stop check handles model setup.
                    await self?.endLiveSpeakers()
                    return
                }
            }
        }
    }

    /// Ends the voice embeddings. The tracks' loudness stays: telling the user by the tracks needs no model.
    private func endLiveSpeakers() {
        voiceTask?.cancel()
        voiceTask = nil
        voiceExcerpts?.finish()
        voiceExcerpts = nil
        voiceCompletion?.continuation.finish()
        voiceCompletion = nil
        comparesProfile = false
    }

    private func drainLiveSpeakers() async {
        voiceExcerpts?.finish()
        if let completion = voiceCompletion?.stream, !Task.isCancelled {
            // Waiting on the stream is cancellable even when the detached embedder is not.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in completion {} }
                group.addTask { try? await Task.sleep(for: Self.voiceDrainLimit) }
                await group.next()
                group.cancelAll()
            }
        }
        endLiveSpeakers()
    }

    private func recordVoice(_ evidence: LiveMeetingSpeakers.Evidence, for person: PersonID) {
        guard !discarded, let merge = voiceTracker?.record(evidence, for: person, directory: directory) else { return }
        saveSpeakerChange(directory.merge(merge.from, into: merge.into))
    }

    private func profileLoaded() { comparesProfile = voiceExcerpts != nil }

    /// A label's speech, or some of its segments on their own, was compared with the profile: they are judged again.
    private func recordUserScore(_ score: Float, label: String, segments compared: [UUID]) {
        guard !discarded, var user = liveUser else { return }
        let labelChanged = user.score(score, label: label, segments: compared)
        liveUser = user
        Self.log.info("Live profile check: label \(label, privacy: .public), \(compared.count, privacy: .public) segments, similarity \(score, format: .fixed(precision: 2), privacy: .public)")
        reconsider(label, only: labelChanged ? nil : Set(compared))
    }

    /// The person the user's segments go to: the one named "Me", made on first use.
    private func userPersonID() -> PersonID {
        if let userPerson, directory.speakers[userPerson] != nil { return userPerson }
        let id = directory.speakers.first { $0.value.name == SpeakerReassignment.userName }?.key
            ?? {
                let added = directory.add()
                directory.rename(added, to: SpeakerReassignment.userName)
                return added
            }()
        userPerson = id
        meeting.speakers = directory.speakers
        saveMeeting()
        return id
    }

    /// Judges a final segment for the user (a Mac meeting); returns whether it is the user's.
    private func judgeUser(_ segment: MeetingSegment, label: String?) -> Bool {
        guard var user = liveUser, let tracker = voiceTracker else { return false }
        let key = label ?? ""
        let side = tracker.side(of: segment)
        let words = segment.words?.count ?? segment.text.split(whereSeparator: \.isWhitespace).count
        let wasMostlyUser = user.isMostlyUser(key)
        user.record(label: key, side: side, words: words)
        liveUser = user
        segmentLabels[segment.id] = (key, side)
        if comparesProfile {
            var excerpt: LiveMeetingSpeakers.Excerpt?
            if user.wantsSegmentScore(key, side: side) {
                let run = labelRun(ending: segment, label: key)
                excerpt = tracker.userExcerpt(label: key, in: run.start..<segment.end, segments: run.segments + [segment.id])
            }
            if excerpt == nil, user.wantsScore(key, side: side) {
                excerpt = tracker.userExcerpt(label: key, in: segment.start..<segment.end)
            }
            if let excerpt { voiceExcerpts?.yield(excerpt) }
        }
        if wasMostlyUser != user.isMostlyUser(key) { reconsider(key) }
        return user.isUser(label: key, side: side, segment: segment.id)
    }

    /// The segments of `label` heard right before `segment` with no more than ``LiveMeetingSpeakers/LiveUser/joinGap``
    /// between them, none loud on the system audio and none compared on its own yet: one spoken sentence the engine
    /// cut up. Where the run's speech starts, and its segments. A run a little short of one excerpt also takes up to
    /// ``LiveMeetingSpeakers/LiveUser/edgePad`` of the quiet before it, never reaching into the segment before.
    private func labelRun(ending segment: MeetingSegment, label: String) -> (start: TimeInterval, segments: [UUID]) {
        var start = segment.start
        var run: [UUID] = []
        var floor = -TimeInterval.infinity
        for previous in segments.reversed() {
            guard let heard = segmentLabels[previous.id], heard.label == label, heard.side != .system,
                  liveUser?.hasOwnScore(previous.id) != true, start - previous.end <= LiveMeetingSpeakers.LiveUser.joinGap,
                  previous.start < start
            else {
                floor = previous.end
                break
            }
            start = previous.start
            run.insert(previous.id, at: 0)
        }
        let needed = segment.end - LiveMeetingSpeakers.excerptSeconds
        if needed < start { start = max(needed, start - LiveMeetingSpeakers.LiveUser.edgePad, floor) }
        return (start, run)
    }

    /// The label's segments (or only those in `only`) are judged again (``LiveMeetingSpeakers/LiveUser``, after more of
    /// its words or a comparison with the profile): those that are the user's now go to the user, those that no longer
    /// are go back to the label's own person. A person the user named keeps its segments, but for one compared with the
    /// profile on its own: a live label can mix the user's voice with someone else's. A person left without any segments
    /// goes into the user, unless the user named it.
    private func reconsider(_ label: String, only: Set<UUID>? = nil) {
        guard let judge = liveUser else { return }
        let labelOwner = labelPerson[label].flatMap { $0 == userPerson ? nil : $0 }
        let own = labelOwner.flatMap { directory.isRenamed($0) ? nil : $0 }
        var moved = false
        for index in segments.indices {
            let id = segments[index].id
            guard let heard = segmentLabels[id], heard.label == label, only?.contains(id) ?? true else { continue }
            let speaker = segments[index].speaker
            if judge.isUser(label: label, side: heard.side, segment: id) {
                guard speaker == (judge.hasOwnScore(id) ? labelOwner : own) || speaker == nil else { continue }
                segments[index].speaker = userPersonID()
            } else {
                guard let userPerson, speaker == userPerson else { continue }
                segments[index].speaker = person(for: label)
            }
            moved = true
        }
        guard moved else { return }
        if let own, directory.speakers[own] != nil, !segments.contains(where: { $0.speaker == own }) {
            saveSpeakerChange(directory.merge(own, into: userPersonID()))
        } else {
            saveAllSegments()
            publish()
        }
    }

    private func saveAllSegments() {
        let all = segments
        save { [store, id = meeting.id] in try await store.replaceSegments(all, for: id) }
    }

    // MARK: Events

    private func handle(_ event: TranscriptEvent) {
        if event.isGap {
            if let range = event.range {
                meeting.gaps.append(TranscriptGap(start: range.lowerBound, end: range.upperBound))
                saveMeeting()
                publish()
            }
            return
        }
        let text = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard event.isFinal else {
            volatile = text.isEmpty ? nil : text
            if !text.isEmpty, firstHeard == nil { firstHeard = elapsed }
            publish()
            return
        }
        volatile = nil
        let heardAt = firstHeard
        firstHeard = nil
        guard !text.isEmpty else { return publish() }

        let start: TimeInterval, end: TimeInterval
        if let range = event.range {
            // The engine hears the mix from the meeting's first moment: its times are meeting times.
            (start, end) = (range.lowerBound, range.upperBound)
        } else {
            end = elapsed
            start = min(heardAt ?? end, end)
        }
        var segment = MeetingSegment(stream: .mixed, text: text, start: start, end: end, words: event.words)
        let isUser = judgeUser(segment, label: event.speaker)
        segment.speaker = isUser ? userPersonID() : event.speaker.map(person(for:))
        segments.append(segment)
        save { [store, id = meeting.id, segment] in try await store.appendSegment(segment, to: id) }
        // The user's segments are not evidence for matching the engine's labels.
        if !isUser, let speaker = segment.speaker, let range = event.range,
           let excerpts = voiceTracker?.excerpts(for: speaker, in: range) {
            for excerpt in excerpts { voiceExcerpts?.yield(excerpt) }
        }
        publish()
    }

    // MARK: Saving and publishing

    /// Writes only the fields the session owns, onto the meeting as it is on disk now (a rename survives; so
    /// does a speaker the user renamed or merged away, since the session only adds people the file has never had).
    private func saveMeeting() {
        let (muted, paused, gaps, duration, state, speakers) =
            (meeting.mutedRanges, meeting.pausedRanges, meeting.gaps, meeting.duration, meeting.state, meeting.speakers)
        save { [store, id = meeting.id] in
            try await store.update(id: id) { m in
                m.mutedRanges = muted
                m.pausedRanges = paused
                m.gaps = gaps
                m.duration = duration
                m.state = state
                for (person, info) in speakers where m.speakers[person] == nil && m.mergedSpeakers[person] == nil {
                    m.speakers[person] = info
                }
            }
        }
    }

    private func save(_ work: @escaping @Sendable () async throws -> Void) {
        guard !discarded else { return }
        let previous = saveTail
        saveTail = Task { [self] in
            await previous?.value
            do { try await work() } catch { await saveFailed(error) }
        }
    }

    private func saveFailed(_ error: any Error) {
        saveError = "\(error)"
        publish()
    }

    /// Publishes the state, at most every ``snapshotInterval``: a change within it goes out at its end, so the
    /// newest state always arrives.
    private func publish() {
        guard !discarded, publishTask == nil else { return }
        let wait = lastPublish.map { Self.snapshotInterval - (ContinuousClock.now - $0) } ?? .zero
        if wait <= .zero { return publishNow() }
        publishTask = Task { [self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await publishLater()
        }
    }

    private func publishLater() {
        publishTask = nil
        publishNow()
    }

    private func publishNow() {
        guard !discarded else { return }
        publishTask?.cancel()
        publishTask = nil
        lastPublish = .now
        snapshotSink.yield(
            MeetingSnapshot(
                meeting: meeting, segments: MeetingStore.ordered(segments), volatile: volatile.map { [.mixed: $0] } ?? [:],
                mutedStreams: Set(mutedSince.keys), engineErrors: engineError.map { [.mixed: $0] } ?? [:],
                audioError: audioError, saveError: saveError, isPaused: pausedSince != nil))
    }
}

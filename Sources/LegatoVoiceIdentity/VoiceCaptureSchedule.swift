import Foundation

/// Walks a reading script against the recorded audio, never the wall clock: a step's time is the audio recorded in
/// it, so the countdown, the step ends and the labelled intervals agree with the samples, however late the app
/// gets to look.
///
/// A step starts when the app shows it (``markShown(step:)``), so a label never covers audio from before the reader
/// could see its sentence; the audio between two steps belongs to neither. A quiet step ends after its length. A
/// reading step ends on Next sentence, or, while the dictation engine follows the reading (``Pacing/following``),
/// once ``readShare`` of its words were recognised in order (``hear(_:)``) and the reader paused: no new word for
/// ``settleSeconds`` and no speech for ``pauseSilenceSeconds``, so a fast reader's last words stay in their sentence.
/// The engine's endpoint ends a read sentence at once (never before its last matching word). Words that do not belong
/// to the sentence (a TV, another person, a wrong sentence) never end it, and neither does loudness or silence alone.
/// Without the engine (``Pacing/manual``) only Next sentence ends a reading step; a hint asks for it after a short
/// silence. Loudness only decides whether a step was read at all when the engine did not hear it read (a sentence
/// skipped without speech is not labelled),
/// when a read sentence has paused, and the hints. The whole recording stops at a generous cap (``isOverrun``); the
/// sentences read until then keep their labels.
public struct VoiceCaptureSchedule: Sendable {
    /// What the reading sheet suggests when a sentence takes long, or the reader stopped before it counts as read.
    public enum Hint: Sendable, Equatable {
        /// No speech heard yet: read the sentence aloud, or skip it with Next sentence.
        case readAloud
        /// Speech heard but the sentence not ended by itself (a long pause after part of it, words the engine did not
        /// recognise, or no engine to follow along): press Next sentence when done.
        case finishWithPause
    }
    /// How reading steps end.
    public enum Pacing: Sendable, Equatable {
        /// The dictation engine follows the reading: a sentence ends once most of its words were recognised.
        case following
        /// The engine is not available: the reader presses Next sentence after each sentence.
        case manual
    }

    public let script: VoiceReadingScript
    public let sampleRate: Double
    public private(set) var pacing: Pacing
    /// The current step, shown or waiting to be shown; `script.steps.count` once finished.
    public private(set) var stepIndex = 0
    /// Whether the current step is on screen. The first one is: the sheet shows it before Start.
    public private(set) var stepShown = true
    /// The sample the current step started at (when it was shown).
    public private(set) var stepStart = 0
    /// Samples taken into the recording; audio after the last step is not part of it.
    public private(set) var sampleCount = 0
    public private(set) var intervals: [VoiceRecordingInterval] = []
    /// The recording reached ``capSeconds`` before its last step ended.
    public private(set) var isOverrun = false
    /// Words of the current sentence recognised so far (``Pacing/following``).
    public private(set) var matchedWords = 0
    private var advanceRequested = false
    private var activity = SpeechActivity()
    /// What the engine recognised for the current sentence (earlier sentences' final words are forgotten).
    private var transcript = VoiceHeardTranscript()
    /// Everything the engine recognised in this recording: the profile's word spans come from it.
    private var heard = VoiceHeardTranscript()
    /// For each of ``intervals``, whether the engine followed it to its end.
    private var followed: [Bool] = []
    private var check: VoiceSentenceCheck?
    /// When the current sentence's matched words last grew, in recording milliseconds.
    private var lastMatchMs: Double?
    /// The end of the current sentence's last matching word.
    private var matchEndMs = 0.0
    /// When the engine last recognised a new word (matching or not) since the sentence was shown.
    private var lastWordMs: Double?
    private var wordCount = 0
    private var wordEndMs = 0.0
    /// The engine ended the utterance after the sentence counted as read.
    private var endpointHeard = false
    /// The share of the current step done, for ``progress``; it only grows.
    private var stepShare = 0.0
    private let frameLength: Int
    private var frameEnergy: Float = 0
    private var frameFill = 0

    /// Share of a sentence's words that counts as read.
    public static let readShare = 0.8
    /// Once read, a sentence ends after this long without a new recognised word (or its arrival, if later)…
    public static let settleSeconds = 0.7
    /// …and this long without speech, unless the engine ends the utterance first.
    public static let pauseSilenceSeconds = 0.4
    /// In a room that never goes quiet (a TV, other people), neither of the above comes: once read, a sentence also
    /// ends after this long without a new matching word. Longer than the engine's usual delay for a reader's last
    /// words, so a fast reader's tail still lands in its sentence. An estimate.
    public static let noisyRoomSettleSeconds = 1.5
    /// Following along: time without a new matching word, after some, that brings up the Next sentence hint.
    public static let longPauseSeconds = 8.0
    /// Manual pacing: silence after speech that brings up the Next sentence hint.
    public static let manualPauseSeconds = 1.5
    /// Heard words start no earlier than this before their sentence was shown (the engine's times are not exact).
    static let shownSlackMs = 250.0
    /// The most a step not yet ended adds to ``progress``, so the bar fills only when the last step ends.
    static let partialStepShare = 0.95
    /// Speech a reading step needs before its hint asks to finish it rather than to read it: this share of its
    /// estimate, and never under ``minimumSpeechSeconds``, so a cough or the tail of the last sentence does not count
    /// as reading it.
    public static let speechShare = 0.2
    public static let minimumSpeechSeconds = 0.6

    public init(script: VoiceReadingScript, sampleRate: Double = 16000, pacing: Pacing = .following) {
        self.script = script; self.sampleRate = sampleRate; self.pacing = pacing
        frameLength = max(1, Int(sampleRate / 50))
        check = script.steps.first?.prompt.map(VoiceSentenceCheck.init(sentence:))
    }

    /// The longest a recording runs: four times its plan, and at least four minutes.
    public var capSeconds: Double { max(240, script.plannedSeconds * 4) }
    public var isFinished: Bool { stepIndex >= script.steps.count }
    public var currentStep: VoiceScriptStep? { isFinished ? nil : script.steps[stepIndex] }
    /// Seconds of audio recorded in the current step since it was shown.
    public var stepElapsed: Double { stepShown ? Double(sampleCount - stepStart) / sampleRate : 0 }
    /// 1-based number of the sentence being read, or the last one read during a pause.
    public var sentence: Int { script.steps.prefix(min(stepIndex + 1, script.steps.count)).filter { $0.prompt != nil }.count }
    /// 1-based number of the quiet pause being held, or the last one held while reading.
    public var pause: Int { script.steps.prefix(min(stepIndex + 1, script.steps.count)).filter { $0.prompt == nil }.count }
    /// The whole recording, by its steps: every finished step counts as one, the current one by its share done (the
    /// sentence's words heard, or without the engine its speech against the estimate; the pause's time), never
    /// fully. Full only once the last step ended, and it never moves back.
    public var progress: Double {
        guard !isFinished else { return 1 }
        return min(1, (Double(stepIndex) + stepShare) / Double(max(1, script.steps.count)))
    }
    /// The share of the current sentence's words heard: 0 until a word of it is recognised, and 0 in a quiet step or
    /// before the step is shown. Nil without the engine (``Pacing/manual``): nothing is followed.
    public var wordProgress: Double? {
        guard pacing == .following else { return nil }
        guard let check, check.wordCount > 0, currentStep?.prompt != nil, stepShown else { return 0 }
        return min(1, Double(matchedWords) / Double(check.wordCount))
    }
    /// Whole seconds left in a quiet step, as the countdown shows them.
    public var quietRemaining: Int {
        guard let step = currentStep, step.prompt == nil else { return 0 }
        return max(0, Int((step.seconds - stepElapsed).rounded(.up)))
    }
    /// A hint for a reading step: Next sentence after a pause following part of it (``longPauseSeconds`` without a new
    /// matching word while following along, so a pause to think mid-sentence brings no nudge;
    /// ``manualPauseSeconds`` of silence without the engine), and past its tolerant maximum either that or, with
    /// nothing heard yet, to read it aloud; past the maximum, not while the reader is still going (a matching word
    /// within ``noisyRoomSettleSeconds``, or without the engine speech within ``manualPauseSeconds``).
    public var hint: Hint? {
        guard let step = currentStep, step.prompt != nil, stepShown else { return nil }
        let spoke = activity.speechSeconds >= requiredSpeech(step)
        switch pacing {
        case .following:
            if matchedWords > 0, let last = lastMatchMs, nowMs - last >= Self.longPauseSeconds * 1000 { return .finishWithPause }
        case .manual:
            if spoke, activity.silenceSeconds >= Self.manualPauseSeconds { return .finishWithPause }
        }
        guard stepElapsed >= step.maximumSeconds else { return nil }
        // A slow reader past the maximum is still reading: no hint until they pause.
        switch pacing {
        case .following:
            if let last = lastMatchMs, nowMs - last < Self.noisyRoomSettleSeconds * 1000 { return nil }
        case .manual:
            if spoke, activity.silenceSeconds < Self.manualPauseSeconds { return nil }
        }
        // Following along, only the sentence's own words show it was read: a TV's loudness is not reading.
        let read = pacing == .following ? matchedWords > 0 : spoke
        return read ? .finishWithPause : .readAloud
    }
    /// 1-based numbers of the sentences labelled as read.
    public var readSentences: [Int] {
        let prompts = script.steps.compactMap(\.prompt)
        var numbers: [Int] = []
        var search = 0
        for interval in intervals where interval.kind == .reading {
            guard let index = prompts[search...].firstIndex(of: interval.prompt ?? "") else { continue }
            numbers.append(index + 1); search = index + 1
        }
        return numbers
    }
    /// Seconds of audio labelled as reading.
    public var readingSeconds: Double {
        intervals.filter { $0.kind == .reading }.reduce(0) { $0 + ($1.endMs - $1.startMs) } / 1000
    }
    /// The audio a profile is computed from, one group of spans per sentence read. A sentence the engine followed
    /// counts only the words that matched it, slightly padded (``VoiceReadingSpans``), so a TV, another person or a
    /// wrong sentence inside its interval is left out; one read without the engine counts its whole interval.
    public var enrollmentParts: [[VoiceRecordingInterval]] {
        zip(intervals, followed).compactMap { interval, followed in
            guard interval.kind == .reading else { return nil }
            guard followed else { return [interval] }
            return VoiceReadingSpans.spans(of: interval, heard: heard.words(from: interval.startMs - Self.shownSlackMs))
        }
    }
    /// Seconds of audio in ``enrollmentParts``: what the minimum reading for a profile counts.
    public var enrollmentSeconds: Double {
        enrollmentParts.joined().reduce(0) { $0 + ($1.endMs - $1.startMs) } / 1000
    }
    /// The samples of each group of ``enrollmentParts``, its spans joined; groups without audio are left out.
    public static func audio(of parts: [[VoiceRecordingInterval]], in samples: [Float], sampleRate: Double = 16000) -> [[Float]] {
        let perMs = sampleRate / 1000
        return parts.map { spans in
            spans.flatMap { span -> ArraySlice<Float> in
                let start = min(samples.count, max(0, Int(span.startMs * perMs)))
                return samples[start..<min(samples.count, max(start, Int(span.endMs * perMs)))]
            }
        }.filter { !$0.isEmpty }
    }

    private var nowMs: Double { Double(sampleCount) / sampleRate * 1000 }

    /// The app shows `step`: from here its audio belongs to it. Ignored for any other step, or once shown.
    public mutating func markShown(step: Int) {
        guard step == stepIndex, !stepShown, !isFinished else { return }
        stepShown = true; stepStart = sampleCount; advanceRequested = false
        activity.startStep()
        transcript.forget(before: nowMs - 1000)
        check = currentStep?.prompt.map(VoiceSentenceCheck.init(sentence:))
        matchedWords = 0
        resetStep()
        refreshMatch()
    }

    /// Next sentence on `step`: ends that reading step at the next frame. Ignored when another step is current (a
    /// tap meant for the sentence before), in a pause, and in the first second of a sentence, so a double tap does
    /// not skip one.
    public mutating func requestAdvance(step: Int) {
        guard step == stepIndex, stepShown, currentStep?.prompt != nil, stepElapsed >= 1 else { return }
        advanceRequested = true
    }

    /// An answer of the dictation engine, arriving now (at the current sample). Ignored without the engine.
    public mutating func hear(_ update: VoiceHeardUpdate) {
        guard pacing == .following else { return }
        heard.apply(update)
        guard !isFinished, !isOverrun else { return }
        transcript.apply(update)
        refreshMatch()
        if update.endpoint, isRead { endpointHeard = true }
        endStepIfDue()
    }

    /// The engine stopped (no key, no network, no credits, a dropped connection): from now on reading steps end only
    /// on Next sentence, and the sentence being read counts its whole interval.
    public mutating func followAlongLost() {
        guard pacing == .following else { return }
        pacing = .manual
        transcript = VoiceHeardTranscript(); matchedWords = 0
        resetStep()
    }

    /// Takes samples into the recording and returns how many were taken: all of them, unless the script finished
    /// or reached its cap inside `samples` (the rest are after the recording).
    @discardableResult
    public mutating func consume<S: Collection>(_ samples: S) -> Int where S.Element == Float {
        let cap = Int(capSeconds * sampleRate)
        var taken = 0
        for sample in samples {
            guard !isFinished, !isOverrun else { break }
            guard sampleCount < cap else { stopAtCap(); break }
            sampleCount += 1; taken += 1
            frameEnergy += sample * sample; frameFill += 1
            guard frameFill == frameLength else { continue }
            activity.observe(rms: (frameEnergy / Float(frameLength)).squareRoot(), frameSeconds: Double(frameLength) / sampleRate,
                             quiet: currentStep?.prompt == nil || !stepShown)
            frameEnergy = 0; frameFill = 0
            noteProgress()
            endStepIfDue()
        }
        if sampleCount >= cap, !isFinished { stopAtCap() }
        return taken
    }

    private func requiredSpeech(_ step: VoiceScriptStep) -> Double { max(Self.minimumSpeechSeconds, step.seconds * Self.speechShare) }

    /// Enough of the current sentence's words were heard.
    private var isRead: Bool {
        guard pacing == .following, let check, check.wordCount > 0, stepShown, currentStep?.prompt != nil else { return false }
        return Double(matchedWords) >= Self.readShare * Double(check.wordCount)
    }

    /// Read, and the reader paused: no new word for ``settleSeconds`` and no speech for ``pauseSilenceSeconds``; or,
    /// in a room that keeps talking, no new matching word for ``noisyRoomSettleSeconds``.
    private var pausedAfterReading: Bool {
        guard isRead else { return false }
        if let lastMatch = lastMatchMs, nowMs - lastMatch >= Self.noisyRoomSettleSeconds * 1000 { return true }
        guard let last = lastWordMs else { return false }
        return nowMs - last >= Self.settleSeconds * 1000 && activity.silenceSeconds >= Self.pauseSilenceSeconds
    }

    /// Forgets what the current step heard (a new step, or the engine lost).
    private mutating func resetStep() {
        lastMatchMs = nil; matchEndMs = 0; lastWordMs = nil; wordCount = 0; wordEndMs = 0
        endpointHeard = false
    }

    private mutating func refreshMatch() {
        guard pacing == .following, stepShown, let check, currentStep?.prompt != nil else { return }
        let words = transcript.words(from: Double(stepStart) / sampleRate * 1000 - Self.shownSlackMs)
        // Any new word, the sentence's or not, means the reader may still be speaking.
        let newestEnd = words.compactMap(\.endMs).max() ?? 0
        if words.count > wordCount || newestEnd > wordEndMs { lastWordMs = max(nowMs, newestEnd) }
        wordCount = words.count; wordEndMs = max(wordEndMs, newestEnd)
        // In reading order and from the reading's start, so a TV's or a bystander's common words ("the", "and") neither
        // fill the bar nor end the sentence.
        let match = check.reading(words.map(\.text))
        let matchedEnd = zip(words, match.heard).filter(\.1).compactMap(\.0.endMs).max() ?? 0
        if match.matched > matchedWords { lastMatchMs = max(nowMs, matchedEnd) }
        matchedWords = match.matched; matchEndMs = matchedEnd
        noteProgress()
    }

    private mutating func noteProgress() {
        guard stepShown, let step = currentStep else { return }
        let share: Double
        if step.prompt == nil {
            share = stepElapsed / max(0.001, step.seconds)
        } else if pacing == .following, let check, check.wordCount > 0 {
            share = Double(matchedWords) / Double(check.wordCount)
        } else {
            share = activity.speechSeconds / step.speechSeconds
        }
        stepShare = max(stepShare, min(Self.partialStepShare, share))
    }

    private mutating func endStepIfDue() {
        guard stepShown, let step = currentStep else { return }
        if step.prompt != nil {
            let endpoint = endpointHeard && isRead && nowMs >= matchEndMs
            guard advanceRequested || endpoint || pausedAfterReading else { return }
        } else {
            guard stepElapsed >= step.seconds else { return }
        }
        endStep()
    }

    /// Ends the current step now, labelling it.
    private mutating func endStep() {
        guard stepShown, let step = currentStep else { return }
        label(step)
        stepIndex += 1; stepShown = false; advanceRequested = false
        matchedWords = 0; stepShare = 0
        resetStep()
        activity.startStep()
    }

    private mutating func label(_ step: VoiceScriptStep) {
        let start = Double(stepStart) / sampleRate * 1000
        if let prompt = step.prompt {
            // A sentence skipped without reading it is not labelled as read. One the engine heard read counts however
            // quiet it was: whispering can stay under the loudness gate for a whole sentence.
            guard isRead || activity.speechSeconds >= Self.minimumSpeechSeconds else { return }
            intervals.append(.init(kind: .reading, startMs: start, endMs: nowMs, prompt: prompt))
            followed.append(pacing == .following)
        } else {
            intervals.append(.init(kind: .quiet, startMs: start, endMs: nowMs))
            followed.append(false)
        }
    }

    /// The cap: the sentence being read keeps what was read of it; a pause cut short is not labelled.
    private mutating func stopAtCap() {
        guard !isOverrun else { return }
        isOverrun = true
        if stepShown, let step = currentStep, step.prompt != nil { label(step) }
    }
}

/// Speech or silence, frame by frame, against the room's noise floor. The floor starts at a quiet room's level and
/// drops at once to any quieter frame. While the user reads it barely rises, so a long sentence is never mistaken
/// for silence; in a quiet pause it settles on the room's level within seconds, so a car or TV that is always
/// there does not count as speech afterwards.
struct SpeechActivity: Sendable {
    private(set) var floor: Float = 0.001
    private(set) var speechSeconds = 0.0
    private(set) var silenceSeconds = 0.0
    /// Speech is this many times the floor's level (about 12 dB) and above an absolute minimum.
    static let ratio: Float = 4
    static let minimumLevel: Float = 0.004

    mutating func startStep() { speechSeconds = 0; silenceSeconds = 0 }
    mutating func observe(rms: Float, frameSeconds: Double, quiet: Bool) {
        let current = floor
        floor = rms < current ? max(rms, 0.00001) : current + (rms - current) * (quiet ? 0.01 : 0.0002)
        if rms > max(current * Self.ratio, Self.minimumLevel) {
            speechSeconds += frameSeconds; silenceSeconds = 0
        } else {
            silenceSeconds += frameSeconds
        }
    }
}

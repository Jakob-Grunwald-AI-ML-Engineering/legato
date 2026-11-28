import Foundation

/// Walks a reading script against the recorded audio, never the wall clock: a step's time is the audio recorded in
/// it, so the countdown, the step ends and the labelled intervals agree with the samples, however late the app
/// gets to look.
///
/// A step starts when the app shows it (``markShown(step:)``), so a label never covers audio from before the reader
/// could see its sentence; the audio between two steps belongs to neither. A quiet step ends after its length. A
/// reading step ends on Next sentence, or when the reader has spoken nearly all of the sentence (``readShare``) and then
/// stayed silent for a moment (``pauseSeconds``), never before half its estimated time. With less speech heard it never
/// ends by itself, however long the silence: silence cannot tell a finished sentence from a pause to think, so a pause
/// mid-sentence or a TV filling part of a sentence never moves on. After a long silence (``longPauseSeconds``) it asks
/// for Next sentence instead. It never ends on a timeout: past its tolerant maximum it only offers a hint. The whole
/// recording stops at a generous cap (``isOverrun``), so it cannot run forever.
public struct VoiceCaptureSchedule: Sendable {
    /// What the reading sheet suggests when a sentence takes long, or the reader stopped before it counts as read.
    public enum Hint: Sendable, Equatable {
        /// No speech heard yet: read the sentence aloud, or skip it with Next sentence.
        case readAloud
        /// Speech heard but the sentence not ended by itself (a long pause after part of it, a slow reader, or a loud
        /// room): press Next sentence when done.
        case finishWithPause
    }

    public let script: VoiceReadingScript
    public let sampleRate: Double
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
    private var advanceRequested = false
    private var activity = SpeechActivity()
    private let frameLength: Int
    private var frameEnergy: Float = 0
    private var frameFill = 0

    /// Silence that ends a reading step once ``readShare`` of the sentence was heard.
    public static let pauseSeconds = 1.2
    /// Speech that counts as the sentence read: this share of its estimated speech time
    /// (``VoiceScriptStep/speechSeconds``). An estimate: high so that a pause late in a sentence does not end it; a
    /// reader who speaks faster than the estimate presses Next sentence when the hint asks.
    public static let readShare = 0.85
    /// Silence after part of a sentence that brings up the Next sentence hint (the step does not end by itself).
    public static let longPauseSeconds = 3.0
    /// Speech a reading step needs before its hint asks to finish it rather than to read it: this share of its
    /// estimate, and never under ``minimumSpeechSeconds``, so a cough or the tail of the last sentence does not count
    /// as reading it.
    public static let speechShare = 0.2
    public static let minimumSpeechSeconds = 0.6

    public init(script: VoiceReadingScript, sampleRate: Double = 16000) {
        self.script = script; self.sampleRate = sampleRate
        frameLength = max(1, Int(sampleRate / 50))
    }

    /// The longest a recording runs: four times its plan, and at least four minutes.
    public var capSeconds: Double { max(240, script.plannedSeconds * 4) }
    public var isFinished: Bool { stepIndex >= script.steps.count }
    public var currentStep: VoiceScriptStep? { isFinished ? nil : script.steps[stepIndex] }
    /// Seconds of audio recorded in the current step since it was shown.
    public var stepElapsed: Double { stepShown ? Double(sampleCount - stepStart) / sampleRate : 0 }
    /// 1-based number of the sentence being read, or the last one read during a pause.
    public var sentence: Int { script.steps.prefix(min(stepIndex + 1, script.steps.count)).filter { $0.prompt != nil }.count }
    /// The whole recording, by the planned lengths: finished steps count fully, the current one up to its plan.
    public var progress: Double {
        guard !isFinished else { return 1 }
        let done = script.steps.prefix(stepIndex).reduce(0) { $0 + $1.seconds } + min(stepElapsed, script.steps[stepIndex].seconds)
        return min(1, done / max(1, script.plannedSeconds))
    }
    /// Speech heard in the current reading step against the speech that counts as reading it (``readShare``): 0
    /// until the reader speaks, whatever the time, and 0 in a quiet step or before the step is shown.
    public var speechProgress: Double {
        guard let step = currentStep, step.prompt != nil, stepShown else { return 0 }
        return min(1, activity.speechSeconds / readSpeech(step))
    }
    /// Whole seconds left in a quiet step, as the countdown shows them.
    public var quietRemaining: Int {
        guard let step = currentStep, step.prompt == nil else { return 0 }
        return max(0, Int((step.seconds - stepElapsed).rounded(.up)))
    }
    /// A hint for a reading step: Next sentence after a long silence following part of it, and past its tolerant
    /// maximum either that or, with nothing heard yet, to read it aloud. It goes when the reader speaks again (until the
    /// maximum).
    public var hint: Hint? {
        guard let step = currentStep, step.prompt != nil, stepShown else { return nil }
        let heard = activity.speechSeconds >= requiredSpeech(step)
        if heard, activity.silenceSeconds >= Self.longPauseSeconds { return .finishWithPause }
        guard stepElapsed >= step.maximumSeconds else { return nil }
        return heard ? .finishWithPause : .readAloud
    }

    /// The app shows `step`: from here its audio belongs to it. Ignored for any other step, or once shown.
    public mutating func markShown(step: Int) {
        guard step == stepIndex, !stepShown, !isFinished else { return }
        stepShown = true; stepStart = sampleCount; advanceRequested = false
        activity.startStep()
    }

    /// Next sentence on `step`: ends that reading step at the next frame. Ignored when another step is current (a
    /// tap meant for the sentence before), in a pause, and in the first second of a sentence, so a double tap does
    /// not skip one.
    public mutating func requestAdvance(step: Int) {
        guard step == stepIndex, stepShown, currentStep?.prompt != nil, stepElapsed >= 1 else { return }
        advanceRequested = true
    }

    /// Takes samples into the recording and returns how many were taken: all of them, unless the script finished
    /// or reached its cap inside `samples` (the rest are after the recording).
    @discardableResult
    public mutating func consume<S: Collection>(_ samples: S) -> Int where S.Element == Float {
        let cap = Int(capSeconds * sampleRate)
        var taken = 0
        for sample in samples {
            guard !isFinished, !isOverrun else { break }
            guard sampleCount < cap else { isOverrun = true; break }
            sampleCount += 1; taken += 1
            frameEnergy += sample * sample; frameFill += 1
            guard frameFill == frameLength else { continue }
            activity.observe(rms: (frameEnergy / Float(frameLength)).squareRoot(), frameSeconds: Double(frameLength) / sampleRate,
                             quiet: currentStep?.prompt == nil || !stepShown)
            frameEnergy = 0; frameFill = 0
            endStepIfDue()
        }
        if sampleCount >= cap, !isFinished { isOverrun = true }
        return taken
    }

    private func requiredSpeech(_ step: VoiceScriptStep) -> Double { max(Self.minimumSpeechSeconds, step.seconds * Self.speechShare) }
    private func readSpeech(_ step: VoiceScriptStep) -> Double { max(requiredSpeech(step), step.speechSeconds * Self.readShare) }

    private mutating func endStepIfDue() {
        guard stepShown, let step = currentStep else { return }
        let elapsed = stepElapsed
        let start = Double(stepStart) / sampleRate * 1000, end = Double(sampleCount) / sampleRate * 1000
        if let prompt = step.prompt {
            let speech = activity.speechSeconds, silence = activity.silenceSeconds
            let pause = speech >= readSpeech(step) ? Self.pauseSeconds : .infinity
            let finishedSpeaking = silence >= pause && elapsed >= step.seconds / 2
            guard advanceRequested || finishedSpeaking else { return }
            // A sentence skipped without reading it is not labelled as read.
            if activity.speechSeconds >= Self.minimumSpeechSeconds {
                intervals.append(.init(kind: .reading, startMs: start, endMs: end, prompt: prompt))
            }
        } else {
            guard elapsed >= step.seconds else { return }
            intervals.append(.init(kind: .quiet, startMs: start, endMs: end))
        }
        stepIndex += 1; stepShown = false; advanceRequested = false
        activity.startStep()
    }
}

/// Speech or silence, frame by frame, against the room's noise floor. The floor starts at a quiet room's level and
/// drops at once to any quieter frame. While the user reads it barely rises, so a long sentence is never mistaken
/// for silence; in a quiet pause it settles on the room's level within seconds, so a car or TV that is always
/// there does not count as speech afterwards. In a room too loud to tell, a sentence ends on Next sentence.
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

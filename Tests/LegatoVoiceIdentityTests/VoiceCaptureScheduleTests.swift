import Foundation
import Testing
@testable import LegatoVoiceIdentity

/// The recording's schedule runs on recorded audio. A step starts when it is shown, a reading step ends by itself only
/// when the reader stops after nearly all of it (otherwise on Next sentence), and the labels match what was spoken.
@Suite struct VoiceCaptureScheduleTests {
    private let rate = 16000.0
    private func samples(_ seconds: Double) -> Int { Int((seconds * 16000).rounded()) }
    private func speech(_ seconds: Double, level: Float = 0.1) -> [Float] {
        (0..<samples(seconds)).map { sin(Float($0) * 0.09) * level * 1.41 }
    }
    private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0.0005, count: samples(seconds)) }
    private func script(_ steps: [VoiceScriptStep]) -> VoiceReadingScript { VoiceReadingScript(language: "en", steps: steps, nextCursor: 0) }
    /// Shows the next step at once, as the sheet does on its next look.
    private func show(_ schedule: inout VoiceCaptureSchedule) { schedule.markShown(step: schedule.stepIndex) }

    @Test func quietStepsLastTheirAudioTimeFromWhenShownAndLaterAudioIsNotTaken() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .quiet, seconds: 10), .init(kind: .quiet, seconds: 10)]))
        // However the audio arrives (tiny chunks, one large burst), each pause lasts 10 s of audio.
        for _ in 0..<500 { schedule.consume(silence(0.01)) }
        #expect(schedule.stepIndex == 0 && schedule.quietRemaining == 5)
        schedule.consume(silence(6))
        #expect(schedule.stepIndex == 1 && !schedule.stepShown)
        // The next pause starts when it is shown, 1 s later here; the audio in between belongs to neither.
        schedule.consume(silence(1)); show(&schedule)
        let taken = schedule.consume(silence(30))
        #expect(schedule.isFinished && taken == Int(10 * rate))
        #expect(schedule.intervals == [.init(kind: .quiet, startMs: 0, endMs: 10_000), .init(kind: .quiet, startMs: 12_000, endMs: 22_000)])
        #expect(schedule.progress == 1)
    }

    /// About 90% of the sentence's estimated speech, then 1.2 s of silence: read, on to the next one.
    @Test func aReadingStepEndsWhenTheReaderStopsNotOnAShortPause() throws {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("One."), seconds: 8), .init(kind: .reading("Two."), seconds: 8)]))
        // 2.5 + 3.36 s of an estimated 6.5 s of speech.
        schedule.consume(silence(0.3))
        schedule.consume(speech(2.5)); schedule.consume(silence(0.6)); schedule.consume(speech(3.36))
        // Speech with a breath in it keeps the sentence going, and so does a second of silence after it.
        #expect(schedule.stepIndex == 0 && schedule.speechProgress == 1)
        schedule.consume(silence(1.1))
        #expect(schedule.stepIndex == 0)
        schedule.consume(silence(0.4))
        // 1.2 s of silence after the sentence moves on: 0.3 + 2.5 + 0.6 + 3.36 + 1.2 s.
        #expect(schedule.stepIndex == 1)
        let end = try #require(schedule.intervals.first).endMs
        #expect(abs(end - 7_960) <= 40)
        #expect(schedule.intervals[0] == .init(kind: .reading, startMs: 0, endMs: end, prompt: "One."))
    }

    /// Below ``VoiceCaptureSchedule/readShare`` no silence ends a sentence: the reader may be thinking, or read fast
    /// and left words out. A long silence asks for Next sentence, and the sentence ends when it is pressed.
    @Test func aSentenceHeardOnlyInPartNeverEndsByItselfAndAsksForNextSentence() throws {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("Long."), seconds: 10), .init(kind: .quiet, seconds: 10)]))
        // 6.4 s of an estimated 8.5 s of speech (75%): a pause of a second or two neither ends it nor asks anything.
        schedule.consume(speech(6.4)); schedule.consume(silence(2.9))
        #expect(schedule.stepIndex == 0 && schedule.hint == nil)
        // Three seconds of silence bring up the hint, and the sentence stays however long the silence lasts.
        schedule.consume(silence(0.2))
        #expect(schedule.stepIndex == 0 && schedule.hint == .finishWithPause)
        schedule.consume(silence(30))
        #expect(schedule.stepIndex == 0 && schedule.hint == .finishWithPause && schedule.intervals.isEmpty)
        // Next sentence ends it, labelled read up to the press.
        schedule.requestAdvance(step: 0); schedule.consume(silence(0.02))
        #expect(schedule.stepIndex == 1)
        let label = try #require(schedule.intervals.first)
        #expect(label.prompt == "Long." && abs(label.endMs - 39_520) <= 40)
    }

    /// A TV or somebody else in the room fills about half the sentence and stops: no silence after it moves on.
    @Test func aBurstOfOtherSpeechOverHalfASentenceNeverEndsIt() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("TV."), seconds: 10), .init(kind: .quiet, seconds: 10)]))
        // 4.2 s of an estimated 8.5 s of speech.
        schedule.consume(silence(1))
        for _ in 0..<3 { schedule.consume(speech(1.4, level: 0.05)); schedule.consume(silence(0.2)) }
        #expect(schedule.speechProgress > 0.5 && schedule.speechProgress < 0.65)
        for _ in 0..<60 {
            schedule.consume(silence(1))
            #expect(schedule.stepIndex == 0)
        }
        #expect(schedule.hint == .finishWithPause && schedule.intervals.isEmpty)
    }

    /// The tester read about 45% of a sentence, paused at its comma or to think, and read on: the sentence holds
    /// however long the pause (from three seconds on with the Next sentence hint), and both parts are labelled with it.
    @Test(arguments: [1.2, 1.6, 2.5, 3, 6])
    func aPauseMidSentenceDoesNotSkipAhead(_ pause: Double) throws {
        let first = VoiceReadingPrompts.english[2], second = VoiceReadingPrompts.english[3]
        let estimate = VoiceReadingScript.readingSeconds(for: first)
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading(first), seconds: estimate),
                                                           .init(kind: .reading(second), seconds: estimate)]))
        // The first part: 45% of the sentence's estimated speech (about half of what counts as read), in whole 20 ms
        // frames so the pause after it is exactly its length.
        let part = ((estimate - VoiceReadingScript.startSeconds) * 0.45 * 50).rounded() / 50
        schedule.consume(silence(0.8)); schedule.consume(speech(part))
        #expect(schedule.speechProgress > 0.5 && schedule.speechProgress < 0.6)
        schedule.consume(silence(pause))
        #expect(schedule.stepIndex == 0 && schedule.stepElapsed >= estimate / 2)
        #expect(schedule.hint == (pause >= VoiceCaptureSchedule.longPauseSeconds ? .finishWithPause : nil))
        // Reading on clears the hint; the rest of the sentence (90% in all) and 1.2 s of silence end it.
        schedule.consume(speech(part)); schedule.consume(silence(0.4))
        #expect(schedule.stepIndex == 0 && schedule.speechProgress == 1 && schedule.hint == nil)
        schedule.consume(silence(0.9))
        #expect(schedule.stepIndex == 1)
        let read = 0.8 + part + pause + part + VoiceCaptureSchedule.pauseSeconds
        let label = try #require(schedule.intervals.first)
        #expect(schedule.intervals.map(\.prompt) == [first] && label.startMs == 0)
        #expect(abs(label.endMs - read * 1000) <= 40)
    }

    @Test func theSentenceBarShowsSpeechHeardNotTimePassed() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("A."), seconds: 9.5), .init(kind: .quiet, seconds: 10)]))
        // Silence for longer than the estimate: nothing heard, so the bar stays empty.
        schedule.consume(silence(12))
        #expect(schedule.speechProgress == 0)
        // 3.4 s of the 6.8 s that count as reading it (85% of 8 s): half full, and full only from 6.8 s.
        schedule.consume(speech(3.4))
        #expect(abs(schedule.speechProgress - 0.5) < 0.01)
        schedule.consume(speech(3.3))
        #expect(schedule.speechProgress > 0.98 && schedule.speechProgress < 1)
        schedule.consume(speech(0.2))
        #expect(schedule.speechProgress == 1)
        schedule.consume(silence(1.3))
        #expect(schedule.stepIndex == 1 && schedule.speechProgress == 0)
    }

    @Test func aLateStartNeverMovesOnBeforeTheReaderSpeaksAndShowsAHint() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("Late."), seconds: 9), .init(kind: .quiet, seconds: 10)]))
        schedule.consume(silence(10))
        #expect(schedule.stepIndex == 0 && schedule.hint == nil)
        // Well past its tolerant maximum and nothing said: the sentence stays, with a hint to read it.
        schedule.consume(silence(10))
        #expect(schedule.stepIndex == 0 && schedule.hint == .readAloud)
        // A cough is not reading the sentence.
        schedule.consume(speech(0.3)); schedule.consume(silence(3))
        #expect(schedule.stepIndex == 0)
        schedule.consume(speech(6.5))
        #expect(schedule.stepIndex == 0 && schedule.hint == .finishWithPause)
        schedule.consume(silence(1.5))
        #expect(schedule.stepIndex == 1)
        #expect(abs((schedule.intervals.first?.endMs ?? 0) - 31_000) <= 40)
    }

    @Test func aSlowReaderIsNeverCutOffMidSpeech() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("Slow."), seconds: 9), .init(kind: .quiet, seconds: 10)]))
        // Reading with breaths for 40 s, far past 1.6 times the estimate: the sentence goes on, with a hint.
        for _ in 0..<20 { schedule.consume(speech(1.7, level: 0.05)); schedule.consume(silence(0.3)) }
        #expect(schedule.stepIndex == 0 && schedule.hint == .finishWithPause)
        schedule.consume(silence(1.3))
        #expect(schedule.stepIndex == 1 && abs((schedule.intervals.first?.endMs ?? 0) - 40_900) <= 40)
    }

    @Test func theLastSentenceEndsOnlyAfterItsSpeechEnds() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("A."), seconds: 5), .init(kind: .reading("B."), seconds: 5)]))
        schedule.consume(speech(3)); schedule.consume(silence(1.3))
        #expect(schedule.stepIndex == 1)
        show(&schedule)
        let shown = Double(schedule.sampleCount) / rate * 1000
        schedule.consume(speech(25))
        #expect(!schedule.isFinished)
        let taken = schedule.consume(silence(3))
        #expect(schedule.isFinished && abs(Double(taken) / rate - 1.2) <= 0.03)
        #expect(schedule.intervals.last?.prompt == "B." && schedule.intervals.last?.startMs == shown)
        #expect(abs(schedule.intervals.last!.endMs - (shown + 26_200)) <= 40)
    }

    @Test func backgroundSpeechInAPauseStaysQuietAndTheNextSentenceStartsWhenShown() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("A."), seconds: 6), .init(kind: .quiet, seconds: 10),
                                                           .init(kind: .reading("B."), seconds: 6)]))
        schedule.consume(speech(4)); schedule.consume(silence(1.3))
        #expect(schedule.stepIndex == 1 && !schedule.stepShown)
        schedule.consume(silence(0.1)); show(&schedule)
        let quietStart = Double(schedule.sampleCount) / rate * 1000
        // Somebody talks in the room during the pause: it stays 10 s and is labelled quiet.
        schedule.consume(silence(1)); schedule.consume(speech(4, level: 0.05)); schedule.consume(silence(5.5))
        #expect(schedule.stepIndex == 2 && !schedule.stepShown)
        #expect(schedule.intervals.dropFirst().first == .init(kind: .quiet, startMs: quietStart, endMs: quietStart + 10_000))
        // Audio before B is shown is in no step: a reader who has not seen B yet is not labelled as reading it.
        schedule.consume(silence(0.5)); schedule.consume(speech(2)); schedule.consume(silence(5))
        #expect(schedule.stepIndex == 2 && schedule.intervals.count == 2)
        show(&schedule)
        let readingStart = Double(schedule.sampleCount) / rate * 1000
        schedule.consume(silence(0.4)); schedule.consume(speech(4)); schedule.consume(silence(1.3))
        #expect(schedule.isFinished && schedule.intervals.count == 3)
        #expect(schedule.intervals.last?.startMs == readingStart && schedule.intervals.last?.prompt == "B.")
    }

    @Test func nextSentenceAppliesOnlyToTheStepOnScreen() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("A."), seconds: 8), .init(kind: .reading("B."), seconds: 8),
                                                           .init(kind: .quiet, seconds: 10)]))
        schedule.consume(speech(2))
        schedule.requestAdvance(step: 0); schedule.consume(speech(0.1))
        #expect(schedule.stepIndex == 1)
        // A second tap meant for A, before B is on screen, does not skip B.
        schedule.requestAdvance(step: 0); schedule.consume(silence(0.1)); show(&schedule)
        schedule.requestAdvance(step: 1); schedule.consume(silence(0.5))
        #expect(schedule.stepIndex == 1)
        // Skipping B without reading it moves on, but B is not labelled as read.
        schedule.consume(silence(1)); schedule.requestAdvance(step: 1); schedule.consume(silence(0.05))
        #expect(schedule.stepIndex == 2)
        #expect(schedule.intervals.map(\.prompt) == ["A."])
        // Next sentence does nothing in a pause.
        show(&schedule)
        schedule.requestAdvance(step: 2); schedule.consume(silence(1))
        #expect(schedule.stepIndex == 2 && schedule.quietRemaining == 9)
    }

    @Test func aRecordingThatNeverFinishesStopsAtItsCap() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("A."), seconds: 5)]))
        #expect(schedule.capSeconds == 240)
        let taken = schedule.consume(silence(300))
        #expect(schedule.isOverrun && !schedule.isFinished && taken == Int(240 * rate))
        #expect(schedule.consume(silence(1)) == 0)
    }

    @Test func progressOnlyMovesForward() {
        var schedule = VoiceCaptureSchedule(script: VoiceReadingScript.setting(language: "en", cursor: 0))
        var last = 0.0
        var tick = 0
        while !schedule.isFinished {
            tick += 1
            schedule.consume(tick % 20 < 15 ? speech(0.25) : silence(0.25))
            show(&schedule)
            #expect(schedule.progress >= last)
            last = schedule.progress
            #expect(tick < 2000)
        }
        #expect(last == 1)
    }

    /// A simulated reader in front of the sheet: it sees a step 0.1 s after the step begins, starts reading after its
    /// reaction time (one starts very late), reads with short breaths and stops at a comma halfway for 1 to 2 s (one
    /// reads very slowly, the last one reads at length). The first and every fourth sentence are read faster than the
    /// estimate, so they never count as read: the reader presses Next sentence a second after the hint asks. Somebody
    /// talks in the room during each pause. Every word lands in the right label.
    @Test(arguments: [VoiceReadingScript.setting(language: "en", cursor: 0), VoiceReadingScript.firstSetup(language: "de")])
    func labelsMatchWhatWasSpoken(_ script: VoiceReadingScript) {
        var schedule = VoiceCaptureSchedule(script: script)
        let frame = 0.02
        let sentences = script.steps.compactMap(\.prompt)
        func reader(_ sentence: Int) -> (reaction: Double, seconds: Double, comma: Double, fast: Bool) {
            let estimate = VoiceReadingScript.readingSeconds(for: sentences[sentence])
            let comma = 1 + Double(sentence % 3) * 0.5
            if sentence == 1 { return (11, estimate, comma, false) }                     // starts late
            if sentence == 2 { return (1, estimate * 2.5, comma, false) }                // reads slowly
            if sentence == sentences.count - 1 { return (0.8, estimate * 3, comma, false) } // a long last sentence
            if sentence % 4 == 0 { return (0.6, estimate * 0.6, comma, true) }           // reads fast
            return (0.6 + Double(sentence % 3) * 0.4, estimate, comma, false)
        }
        /// Whether the reader is speaking `reading` seconds after starting a sentence they read for `seconds`, with
        /// breaths and a pause of `comma` seconds halfway.
        func talks(at reading: Double, for seconds: Double, comma pause: Double) -> Bool {
            let comma = seconds / 2
            if reading >= comma && reading < comma + pause { return false }
            let spoken = reading >= comma + pause ? reading - pause : reading
            return spoken >= 0 && spoken < seconds && spoken.truncatingRemainder(dividingBy: 2) < 1.7
        }
        var shownStep = -1, shownAt = 0, lag = 0
        var hintSince: Int?
        var pressed: Set<Int> = []
        var spoken: [(ms: Double, step: Int)] = []
        var ticks = 0
        while !schedule.isFinished {
            ticks += 1
            #expect(ticks < 30_000)
            if ticks >= 30_000 { return }
            if !schedule.stepShown {
                lag += 1
                if lag >= 5 { schedule.markShown(step: schedule.stepIndex); lag = 0 }
            }
            if schedule.stepShown, schedule.stepIndex != shownStep { shownStep = schedule.stepIndex; shownAt = schedule.sampleCount; hintSince = nil }
            var talking = false
            if schedule.stepShown {
                let since = Double(schedule.sampleCount - shownAt) / rate
                if script.steps[shownStep].prompt != nil {
                    let sentence = script.steps.prefix(shownStep).filter { $0.prompt != nil }.count
                    let (reaction, seconds, comma, fast) = reader(sentence)
                    talking = talks(at: since - reaction, for: seconds, comma: comma)
                    // A fast reader who has finished presses Next sentence a second after the hint asks.
                    hintSince = schedule.hint == .finishWithPause ? hintSince ?? schedule.sampleCount : nil
                    let finished = since - reaction >= seconds + comma
                    if fast, finished, let hint = hintSince, Double(schedule.sampleCount - hint) / rate >= 1 {
                        schedule.requestAdvance(step: shownStep); pressed.insert(sentence)
                    }
                } else {
                    talking = since >= 2 && since < 8
                }
            }
            if talking { spoken.append((Double(schedule.sampleCount) / rate * 1000, shownStep)) }
            schedule.consume(talking ? speech(frame, level: script.steps[shownStep].prompt == nil ? 0.05 : 0.1) : silence(frame))
        }
        #expect(!schedule.isOverrun)
        // The fast readers' sentences ended on Next sentence; the others ended by themselves.
        #expect(pressed == Set(sentences.indices.filter { reader($0).fast }) && !pressed.isEmpty)
        #expect(schedule.intervals.filter { $0.kind == .reading }.map(\.prompt) == sentences)
        #expect(schedule.intervals.filter { $0.kind == .quiet }.count == script.steps.count - sentences.count)
        for (ms, step) in spoken {
            let expected = script.steps[step]
            let label = schedule.intervals.first { $0.startMs <= ms && ms + frame * 1000 <= $0.endMs }
            #expect(label?.prompt == expected.prompt && label?.kind == (expected.prompt == nil ? .quiet : .reading),
                    "speech at \(ms) ms of step \(step)")
        }
        // Each quiet label is exactly its 10 s pause.
        for quiet in schedule.intervals where quiet.kind == .quiet { #expect(abs(quiet.endMs - quiet.startMs - 10_000) <= 1) }
    }
}

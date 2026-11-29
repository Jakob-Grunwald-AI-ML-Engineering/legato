import Foundation
import Testing
@testable import LegatoVoiceIdentity

/// The recording's schedule runs on recorded audio. A step starts when it is shown; a reading step ends once most of
/// its words were recognised by the dictation engine (injected here as word events), on the engine's endpoint, or on
/// Next sentence, and never on loudness, silence or words that do not belong to it.
@Suite struct VoiceCaptureScheduleTests {
    private let rate = 16000.0
    private func samples(_ seconds: Double) -> Int { Int((seconds * 16000).rounded()) }
    private func speech(_ seconds: Double, level: Float = 0.1) -> [Float] {
        (0..<samples(seconds)).map { sin(Float($0) * 0.09) * level * 1.41 }
    }
    private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0.0005, count: samples(seconds)) }
    private func script(_ steps: [VoiceScriptStep]) -> VoiceReadingScript { VoiceReadingScript(language: "en", steps: steps, nextCursor: 0) }
    private func reading(_ sentence: String) -> VoiceScriptStep { .init(kind: .reading(sentence), seconds: VoiceReadingScript.readingSeconds(for: sentence)) }
    /// Shows the next step at once, as the sheet does on its next look.
    private func show(_ schedule: inout VoiceCaptureSchedule) { schedule.markShown(step: schedule.stepIndex) }
    private func nowMs(_ schedule: VoiceCaptureSchedule) -> Double { Double(schedule.sampleCount) / rate * 1000 }
    private func words(_ sentence: String) -> [String] { sentence.split(separator: " ").map(String.init) }

    /// Speaks `words` one by one (0.4 s each); the engine reports each as final as it ends.
    private func say(_ words: [String], _ schedule: inout VoiceCaptureSchedule, level: Float = 0.1) {
        for word in words {
            let start = nowMs(schedule)
            schedule.consume(speech(0.4, level: level))
            schedule.hear(.init(tokens: [.init(text: " " + word, startMs: start, endMs: nowMs(schedule), isFinal: true)]))
        }
    }

    static let first = VoiceReadingPrompts.english[2]   // "Please remind me to call the dentist, buy fresh bread, …" (21 words)
    static let second = VoiceReadingPrompts.english[3]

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

    /// 80% of the words, read with a long pause at the comma: the pause neither ends the sentence nor skips ahead;
    /// once 80% is heard it ends 0.7 s after the last matching word, labelled from shown to that end.
    @Test(arguments: [1.2, 3.0, 8.0])
    func eightyPercentOfTheWordsEndsTheSentenceEvenWithAPauseMidSentence(_ pause: Double) throws {
        let sentence = Self.first, all = words(sentence)
        let needed = Int((Double(all.count) * VoiceCaptureSchedule.readShare).rounded(.up))
        var schedule = VoiceCaptureSchedule(script: script([reading(sentence), reading(Self.second)]))
        schedule.consume(silence(0.5))
        say(Array(all.prefix(needed / 2)), &schedule)
        let half = try #require(schedule.wordProgress)
        #expect(half > 0.35 && half < 0.5)
        schedule.consume(silence(pause))
        #expect(schedule.stepIndex == 0)
        #expect(schedule.hint == (pause >= VoiceCaptureSchedule.longPauseSeconds ? .finishWithPause : nil))
        // Reading on clears the hint; one word short of 80% still holds the sentence however long the silence.
        say(Array(all[(needed / 2)..<(needed - 1)]), &schedule)
        #expect(schedule.hint == nil)
        schedule.consume(silence(2))
        #expect(schedule.stepIndex == 0)
        say([all[needed - 1]], &schedule)
        let lastWord = nowMs(schedule)
        schedule.consume(silence(0.6))
        #expect(schedule.stepIndex == 0)
        schedule.consume(silence(0.2))
        #expect(schedule.stepIndex == 1 && schedule.wordProgress == 0)
        let label = try #require(schedule.intervals.first)
        #expect(label.prompt == sentence && label.startMs == 0 && abs(label.endMs - (lastWord + 700)) <= 21)
    }

    /// A fast reader (240 words a minute) reads straight through while the engine answers in bursts: 80% of the words
    /// arrive while the last ones are still being spoken, and the rest only after the reader stopped. The sentence
    /// holds until the reader paused, so its label ends after its last word and the late words count for it.
    @Test func aFastReadersLastWordsStayInTheirSentence() throws {
        let all = words(Self.first)
        let needed = Int((Double(all.count) * VoiceCaptureSchedule.readShare).rounded(.up))
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        schedule.consume(silence(0.5))
        var spoken: [VoiceHeardToken] = []
        for (index, word) in all.enumerated() {
            let start = nowMs(schedule)
            schedule.consume(speech(0.25))
            spoken.append(.init(text: " " + word, startMs: start, endMs: nowMs(schedule), isFinal: true))
            // The engine sends the first 80% at once, four words before the reader is done.
            if index == all.count - 5 { schedule.hear(.init(tokens: Array(spoken.prefix(needed)))) }
            #expect(schedule.stepIndex == 0)
        }
        #expect(schedule.wordProgress ?? 0 >= VoiceCaptureSchedule.readShare)
        let lastEnd = try #require(spoken.last?.endMs)
        schedule.consume(silence(0.3))
        #expect(schedule.stepIndex == 0)
        schedule.consume(silence(0.2))
        #expect(schedule.stepIndex == 1)
        // The engine's last words arrive after the sentence ended; they still belong to it.
        schedule.hear(.init(tokens: Array(spoken.dropFirst(needed))))
        let label = try #require(schedule.intervals.first)
        #expect(label.endMs >= lastEnd + VoiceCaptureSchedule.pauseSilenceSeconds * 1000 - 21)
        #expect(spoken.allSatisfy { label.contains(ms: $0.startMs ?? -1) && ($0.endMs ?? .infinity) <= label.endMs })
        let spans = try #require(schedule.enrollmentParts.first)
        #expect(spans.count == 1 && (spans.first?.endMs ?? 0) >= lastEnd)
    }

    /// The reader goes on after 80% with words the engine has not answered yet: new words keep the sentence open too.
    @Test func newWordsAfterEightyPercentKeepTheSentenceOpen() {
        let all = words(Self.first)
        let needed = Int((Double(all.count) * VoiceCaptureSchedule.readShare).rounded(.up))
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(Array(all.prefix(needed)), &schedule)
        // Quiet audio (a soft voice the level does not count), but the engine still hears words: no end yet.
        for word in all.dropFirst(needed) {
            let start = nowMs(schedule)
            schedule.consume(silence(0.5))
            schedule.hear(.init(tokens: [.init(text: " " + word, startMs: start, endMs: nowMs(schedule), isFinal: true)]))
            #expect(schedule.stepIndex == 0)
        }
        schedule.consume(silence(0.6))
        #expect(schedule.stepIndex == 0)
        schedule.consume(silence(0.15))
        #expect(schedule.stepIndex == 1)
    }

    /// "Home with TV on": the TV keeps talking (loud audio, words that are not the sentence's), so the reader's pause is
    /// never silent and new words keep coming. Once read, the sentence still ends 1.5 s after its last matching word.
    @Test func aTalkingRoomDoesNotHoldAReadSentence() {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(all, &schedule)
        let lastMatch = nowMs(schedule)
        let tv = ["tonight", "weather", "rain", "across", "the", "north", "later", "sunny"]
        var index = 0
        while schedule.stepIndex == 0, nowMs(schedule) - lastMatch < 3000 {
            let start = nowMs(schedule)
            schedule.consume(speech(0.25, level: 0.08))
            schedule.hear(.init(tokens: [.init(text: " " + tv[index % tv.count], startMs: start, endMs: nowMs(schedule), isFinal: true)]))
            index += 1
        }
        #expect(schedule.stepIndex == 1)
        let waited = nowMs(schedule) - lastMatch
        #expect(waited >= VoiceCaptureSchedule.noisyRoomSettleSeconds * 1000 && waited <= VoiceCaptureSchedule.noisyRoomSettleSeconds * 1000 + 300)
    }

    /// Following along, a pause to think brings no nudge: the Next sentence hint appears only after a long silence
    /// without a matching word, or past the sentence's tolerant maximum.
    @Test func followingAlongTheHintWaitsForALongSilence() {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(Array(all.prefix(10)), &schedule)
        #expect(schedule.hint == nil)
        schedule.consume(silence(3))
        #expect(schedule.hint == nil)
        schedule.consume(silence(4.9))
        #expect(schedule.hint == nil)
        schedule.consume(silence(0.1))
        #expect(schedule.hint == .finishWithPause)
        // Reading on clears it; past the tolerant maximum it is back for a reader still on the sentence.
        say([all[10]], &schedule)
        #expect(schedule.hint == nil && schedule.stepElapsed < schedule.currentStep?.maximumSeconds ?? 0)
        schedule.consume(silence((schedule.currentStep?.maximumSeconds ?? 0) - schedule.stepElapsed + 0.05))
        #expect(schedule.hint == .finishWithPause && schedule.stepIndex == 0)
    }

    /// The profile hears only the reading: a wrong sentence read first and a TV talking inside the sentence's interval
    /// are left out; the spans are the words that read the sentence, padded and merged.
    @Test func theProfileHearsOnlyTheWordsThatReadTheSentence() throws {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        schedule.consume(silence(0.5))
        // A wrong sentence (sharing "the", "and" and "at" with this one), then the TV.
        let wrong = nowMs(schedule)
        say(words(VoiceReadingPrompts.english[1]), &schedule, level: 0.06)
        let tv = nowMs(schedule)
        say(words("Heavy rain expected tonight along coast, strong winds north"), &schedule, level: 0.05)
        schedule.consume(silence(1))
        // The reader reads the sentence; the TV talks in its middle.
        let read = nowMs(schedule)
        say(Array(all.prefix(10)), &schedule)
        let tvAgain = nowMs(schedule)
        say(["breaking", "news", "tonight", "weather"], &schedule, level: 0.05)
        let readOn = nowMs(schedule)
        say(Array(all.dropFirst(10)), &schedule)
        let readEnd = nowMs(schedule)
        schedule.consume(silence(1))
        #expect(schedule.stepIndex == 1 && schedule.intervals.first?.startMs == 0)
        let parts = schedule.enrollmentParts
        let spans = try #require(parts.first)
        #expect(parts.count == 1 && spans.count == 2)
        func covered(_ ms: Double) -> Bool { spans.contains { $0.contains(ms: ms) } }
        let pad = VoiceReadingSpans.paddingMs
        #expect(stride(from: wrong, to: read - pad, by: 20).allSatisfy { !covered($0) })
        #expect(stride(from: tvAgain + pad, to: readOn - pad, by: 20).allSatisfy { !covered($0) })
        #expect(stride(from: read, to: tvAgain, by: 20).allSatisfy(covered))
        #expect(stride(from: readOn, to: readEnd, by: 20).allSatisfy(covered))
        #expect(tv > wrong && abs(schedule.enrollmentSeconds - ((tvAgain - read) + (readEnd - readOn) + 4 * pad) / 1000) < 0.01)
        #expect(schedule.readingSeconds - schedule.enrollmentSeconds > 12)
    }

    /// Without the engine nothing tells the reading apart: a sentence read in manual pacing counts its whole interval,
    /// also after the engine was lost mid-recording; one it followed keeps its word spans.
    @Test func withoutTheEngineTheProfileUsesTheWholeInterval() throws {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second), reading("Short one.")]))
        say(words(Self.first), &schedule)
        schedule.consume(silence(1)); show(&schedule)
        schedule.followAlongLost()
        schedule.consume(speech(6)); schedule.requestAdvance(step: 1); schedule.consume(silence(0.1))
        let intervals = schedule.intervals
        let parts = schedule.enrollmentParts
        #expect(parts.count == 2 && parts[1] == [intervals[1]])
        #expect(parts[0].count == 1 && (parts[0].first?.endMs ?? .infinity) < intervals[0].endMs)
        // The audio of each part, its spans joined.
        let samples = (0..<32000).map(Float.init)
        let audio = VoiceCaptureSchedule.audio(of: [[.init(kind: .reading, startMs: 0, endMs: 100), .init(kind: .reading, startMs: 200, endMs: 300)],
                                                    [], [.init(kind: .reading, startMs: 1900, endMs: 2500)]], in: samples)
        #expect(audio.count == 2 && audio[0].count == 3200 && audio[0][1600] == 3200 && audio[1] == Array(samples[30400..<32000]))
    }

    /// The engine's endpoint ends a read sentence at once; below 80% it changes nothing.
    @Test func theEnginesEndpointEndsAReadSentenceAtOnce() {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(Array(all.prefix(10)), &schedule)
        schedule.hear(.init(tokens: [], endpoint: true))
        #expect(schedule.stepIndex == 0)
        say(Array(all.dropFirst(10)), &schedule)
        #expect(schedule.stepIndex == 0)
        schedule.hear(.init(tokens: [], endpoint: true))
        #expect(schedule.stepIndex == 1 && schedule.intervals.count == 1)
    }

    /// A TV talks loudly through the sentence: neither its words nor its loudness move on; the sheet asks to read.
    @Test func televisionWordsDuringReadingNeverEndTheSentence() {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), .init(kind: .quiet, seconds: 10)]))
        let tv = words("And now the weather for tonight, with heavy rain expected along the coast and strong winds in the north, so drive carefully.")
        for _ in 0..<4 { say(tv, &schedule, level: 0.08); schedule.consume(silence(1)) }
        #expect(schedule.stepIndex == 0)
        #expect((schedule.wordProgress ?? 1) < VoiceCaptureSchedule.readShare)
        for _ in 0..<30 { schedule.consume(silence(1)); #expect(schedule.stepIndex == 0) }
        // Nothing of the sentence was heard, so the hint asks to read it, not to finish it.
        #expect(schedule.intervals.isEmpty && schedule.hint == .readAloud)
    }

    /// A TV's common words count only where they fit the sentence in order, so they barely move its bar.
    @Test func televisionWordsBarelyFillTheBar() {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        let tv = words("And now the weather for tonight, with heavy rain expected along the coast and strong winds in the north.")
        for _ in 0..<3 { say(tv, &schedule, level: 0.08) }
        #expect((schedule.wordProgress ?? 1) <= 0.15)
    }

    /// Whispering can stay under the loudness gate for a whole sentence: read by its words, it is still labelled.
    @Test func aWhisperedSentenceIsLabelledWhenItsWordsWereHeard() {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(words(Self.first), &schedule, level: 0.002)
        schedule.consume(silence(1))
        #expect(schedule.stepIndex == 1 && schedule.intervals.count == 1 && schedule.readSentences == [1])
    }

    /// A slow reader past the sentence's maximum gets no hint while still reading; it comes once they pause.
    @Test func pastTheMaximumTheHintWaitsForAPause() throws {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        let maximum = try #require(schedule.currentStep?.maximumSeconds)
        // Fifteen words (below 80%), one every 1.7 s: past the maximum before the last one.
        for word in all.prefix(15) { schedule.consume(silence(1.3)); say([word], &schedule) }
        #expect(schedule.stepElapsed > maximum && schedule.stepIndex == 0 && schedule.hint == nil)
        schedule.consume(silence(VoiceCaptureSchedule.noisyRoomSettleSeconds))
        #expect(schedule.hint == .finishWithPause)
    }

    /// The reader reads the next sentence instead: its words never end this one.
    @Test func aWrongSentenceDoesNotEndTheSentence() {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        say(words(Self.second), &schedule)
        say(words(VoiceReadingPrompts.english[9]), &schedule)
        schedule.hear(.init(tokens: [], endpoint: true))
        schedule.consume(silence(5))
        #expect(schedule.stepIndex == 0 && (schedule.wordProgress ?? 1) < 0.5)
    }

    /// Provisional words count while they stand and are replaced by the engine's next answer: a hypothesis that is
    /// revised to other words takes its share back, and only the words that stand end the sentence.
    @Test func provisionalWordsThatAreRevisedTakeTheirShareBack() {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second)]))
        schedule.consume(speech(6))
        let guess = all.prefix(18).enumerated().map { VoiceHeardToken(text: " " + $1, startMs: Double($0) * 300, endMs: Double($0) * 300 + 250, isFinal: false) }
        schedule.hear(.init(tokens: guess))
        #expect((schedule.wordProgress ?? 0) > 0.8)
        // The next answer keeps only the first ten words as final and revises the rest into something else.
        let final = Array(guess.prefix(10)).map { VoiceHeardToken(text: $0.text, startMs: $0.startMs, endMs: $0.endMs, isFinal: true) }
        schedule.hear(.init(tokens: final + [.init(text: " something", startMs: 3000, endMs: 3400, isFinal: false),
                                             .init(text: " different", startMs: 3400, endMs: 3800, isFinal: false)]))
        #expect(schedule.stepIndex == 0 && abs((schedule.wordProgress ?? 0) - 10.0 / Double(all.count)) < 0.01)
        schedule.consume(silence(1))
        #expect(schedule.stepIndex == 0)
        say(Array(all.dropFirst(10)), &schedule)
        schedule.consume(silence(0.8))
        #expect(schedule.stepIndex == 1)
    }

    /// A word split across pieces ("den" + "tist,") is one word, with umlauts, case and punctuation folded.
    @Test func wordPiecesJoinIntoWords() {
        var transcript = VoiceHeardTranscript()
        transcript.apply(.init(tokens: [.init(text: "Please", startMs: 0, endMs: 300, isFinal: true),
                                        .init(text: " den", startMs: 400, endMs: 500, isFinal: true),
                                        .init(text: "tist,", startMs: 500, endMs: 700, isFinal: false)]))
        #expect(transcript.words(from: 0).map(\.text) == ["Please", "dentist,"])
        #expect(transcript.words(from: 350).map(\.text) == ["dentist,"])
        #expect(transcript.words(from: 350).first?.endMs == 700)
    }

    @Test func matchingIsOrderTolerantFoldedAndForgiving() {
        let check = VoiceSentenceCheck(sentence: "Eine ruhige Straße in der Abenddämmerung hat ihre eigene Musik.")
        #expect(check.wordCount == 10)
        // Case, punctuation, ß/ss and order do not matter; a small misspelling of a longer word counts.
        #expect(check.match(["MUSIK", "strasse", "Abenddämerung", "ruhige,"]).matched == 4)
        // A compound the engine split counts once; an unrelated word never counts.
        let split = check.match(["Abend", "dämmerung", "Fernseher"])
        #expect(split.matched == 1 && split.heard == [true, true, false])
        // Each sentence word counts once, however often it is heard ("der" three times), and "hart" is near "hat".
        #expect(check.match(["der", "der", "der", "die", "hart"]).matched == 2)
    }

    @Test func wordsHeardBeforeASentenceIsShownDoNotCountForIt() {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("Short one."), seconds: 4), reading(Self.first)]))
        say(["Short", "one."], &schedule)
        schedule.consume(silence(0.8))
        #expect(schedule.stepIndex == 1 && !schedule.stepShown)
        // The reader read ahead before the sentence was on screen: those words belong to no sentence.
        say(Array(all.prefix(18)), &schedule)
        show(&schedule)
        #expect(schedule.wordProgress == 0)
        say(Array(all.prefix(15)), &schedule)
        schedule.consume(silence(1))
        #expect(schedule.stepIndex == 1 && !schedule.isFinished)
    }

    /// The engine stops mid-recording: the sentence never ends by itself again, even with every word read; a hint asks
    /// for Next sentence after a short silence, and Next sentence moves on.
    @Test func withoutTheEngineSentencesEndOnlyOnNextSentence() throws {
        let all = words(Self.first)
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first), reading(Self.second), .init(kind: .quiet, seconds: 10)]))
        say(Array(all.prefix(8)), &schedule)
        schedule.followAlongLost()
        #expect(schedule.pacing == .manual && schedule.wordProgress == nil)
        say(Array(all.dropFirst(8)), &schedule)
        schedule.hear(.init(tokens: [], endpoint: true))
        schedule.consume(silence(1.4))
        #expect(schedule.stepIndex == 0 && schedule.hint == nil)
        schedule.consume(silence(0.2))
        #expect(schedule.hint == .finishWithPause)
        schedule.consume(silence(20))
        #expect(schedule.stepIndex == 0)
        schedule.requestAdvance(step: 0); schedule.consume(silence(0.02))
        #expect(schedule.stepIndex == 1 && schedule.intervals.first?.prompt == Self.first)
        // Loudness alone never ends a sentence either.
        show(&schedule)
        schedule.consume(speech(12)); schedule.consume(silence(5))
        #expect(schedule.stepIndex == 1)
    }

    @Test func aLateStartNeverMovesOnAndShowsAHint() {
        var schedule = VoiceCaptureSchedule(script: script([.init(kind: .reading("Late."), seconds: 9), .init(kind: .quiet, seconds: 10)]))
        schedule.consume(silence(10))
        #expect(schedule.stepIndex == 0 && schedule.hint == nil)
        schedule.consume(silence(10))
        #expect(schedule.stepIndex == 0 && schedule.hint == .readAloud)
        say(["Late."], &schedule)
        schedule.consume(silence(0.8))
        #expect(schedule.stepIndex == 1)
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

    /// The cap stops a recording whose reader forgot Next sentence: what was read is kept, the sentence being read
    /// included, and the sentences read are named.
    @Test func theCapKeepsTheSentencesReadSoFar() throws {
        let prompts = Array(VoiceReadingPrompts.english.prefix(4))
        var schedule = VoiceCaptureSchedule(script: script(prompts.map(reading)), pacing: .manual)
        #expect(schedule.capSeconds == 240)
        for index in 0..<2 {
            schedule.consume(speech(6)); schedule.requestAdvance(step: index); schedule.consume(silence(0.1)); show(&schedule)
        }
        // The third sentence is read and Next sentence never pressed.
        schedule.consume(speech(6))
        let taken = schedule.consume(silence(300))
        #expect(schedule.isOverrun && !schedule.isFinished && schedule.sampleCount == Int(240 * rate) && taken > 0)
        #expect(schedule.consume(silence(1)) == 0)
        #expect(schedule.readSentences == [1, 2, 3])
        #expect(schedule.intervals.last?.prompt == prompts[2] && schedule.intervals.last?.endMs == 240_000)
        #expect(schedule.readingSeconds > VoiceIdentityService.minimumReadingSeconds)
    }

    @Test func aCapWithNothingReadKeepsNothing() {
        var schedule = VoiceCaptureSchedule(script: script([reading(Self.first)]))
        schedule.consume(silence(300))
        #expect(schedule.isOverrun && schedule.intervals.isEmpty && schedule.readSentences.isEmpty && schedule.readingSeconds == 0)
    }

    /// The overall bar follows the steps, not the clock: each step ended counts as one, the current one by the share of
    /// its words heard (or its pause's time), so a slow reader never sees it full before the last sentence ends.
    @Test func progressFollowsTheStepsAndOnlyMovesForward() {
        let script = VoiceReadingScript.setting(language: "en", cursor: 0)
        let steps = Double(script.steps.count)
        var schedule = VoiceCaptureSchedule(script: script)
        var last = 0.0, said = -1, tick = 0
        while !schedule.isFinished {
            tick += 1
            let step = schedule.stepIndex
            if let prompt = schedule.currentStep?.prompt, schedule.stepShown, said != step {
                said = step
                // A slow reader: half the sentence, a long pause, then the rest. Half the words are half the step.
                let all = words(prompt)
                say(Array(all.prefix(all.count / 2)), &schedule)
                let half = schedule.progress
                #expect(abs(half - (Double(step) + Double(all.count / 2) / Double(all.count)) / steps) < 0.03)
                schedule.consume(silence(20))
                #expect(schedule.stepIndex == step && schedule.progress == half && schedule.progress < 1)
                say(Array(all.dropFirst(all.count / 2)), &schedule)
            }
            schedule.consume(silence(0.25))
            if schedule.stepIndex > step { #expect(abs(schedule.progress - Double(schedule.stepIndex) / steps) < 0.001) }
            show(&schedule)
            #expect(schedule.progress >= last && (schedule.isFinished || schedule.progress < 1))
            last = schedule.progress
            #expect(tick < 2000)
            if tick >= 2000 { return }
        }
        #expect(last == 1)
    }

    /// Without the engine, the current sentence counts by its speech against the estimate, still never fully.
    @Test func progressWithoutTheEngineCountsSpeechNotTime() {
        let script = script([reading(Self.first), reading(Self.second)])
        var schedule = VoiceCaptureSchedule(script: script, pacing: .manual)
        schedule.consume(silence(30))
        #expect(schedule.progress == 0)
        schedule.consume(speech(60))
        #expect(schedule.progress < 0.5 && schedule.progress > 0.45)
        schedule.requestAdvance(step: 0); schedule.consume(silence(0.1))
        #expect(schedule.progress == 0.5)
    }

    /// A whole setting recording read sentence by sentence, someone talking in each pause: each sentence ends by
    /// itself after its words, and every label holds its own sentence's words.
    @Test(arguments: [VoiceReadingScript.setting(language: "en", cursor: 0), VoiceReadingScript.firstSetup(language: "de")])
    func labelsMatchWhatWasRead(_ script: VoiceReadingScript) {
        var schedule = VoiceCaptureSchedule(script: script)
        var spoken: [(ms: Double, step: Int)] = []
        var ticks = 0
        while !schedule.isFinished {
            ticks += 1
            #expect(ticks < 5000)
            if ticks >= 5000 { return }
            schedule.consume(silence(0.1))
            show(&schedule)
            let step = schedule.stepIndex
            guard let current = schedule.currentStep else { break }
            if let prompt = current.prompt {
                schedule.consume(silence(0.6))
                for word in words(prompt) where schedule.stepIndex == step {
                    spoken.append((nowMs(schedule), step))
                    say([word], &schedule)
                }
            } else {
                schedule.consume(silence(2)); spoken.append((nowMs(schedule), step)); say(["weather", "news"], &schedule, level: 0.05)
                schedule.consume(silence(9))
            }
        }
        #expect(!schedule.isOverrun)
        #expect(schedule.intervals.filter { $0.kind == .reading }.map(\.prompt) == script.steps.compactMap(\.prompt))
        for (ms, step) in spoken {
            let label = schedule.intervals.first { $0.contains(ms: ms) }
            #expect(label?.prompt == script.steps[step].prompt && label?.kind == (script.steps[step].prompt == nil ? .quiet : .reading))
        }
        for quiet in schedule.intervals where quiet.kind == .quiet { #expect(abs(quiet.endMs - quiet.startMs - 10_000) <= 1) }
    }
}

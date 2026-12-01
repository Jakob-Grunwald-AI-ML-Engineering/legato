import Foundation
import Synchronization
import Testing
import LegatoAgent
import LegatoComposerDoc
import LegatoCore
import LegatoKeyboardCore
@testable import LegatoAppServices

private final class Upper: SentenceCleaning {
    let inputs = Mutex<[String]>([])
    let slow: Set<String>
    init(slow: Set<String> = []) { self.slow = slow }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        inputs.withLock { $0.append(input.text) }
        if slow.contains(input.text) { try await Task.sleep(for: .seconds(10)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text.prefix(1).uppercased() + input.text.dropFirst())
    }
}
/// Cleans like a model that tidies a fragment into a sentence: each sentence starts with a capital and the text ends with a full
/// stop. Records each input with its instructions.
private final class Punct: SentenceCleaning {
    let inputs = Mutex<[(text: String, instructions: String?, context: DictationCleanupContext?)]>([])
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        inputs.withLock { $0.append((input.text, input.dictation?.instructions, input.dictation)) }
        var text = ""
        var capital = true
        for character in input.text {
            text.append(capital && character.isLetter ? Character(character.uppercased()) : character)
            if character.isLetter { capital = false }
            if ".!?".contains(character) { capital = true }
        }
        if let last = text.last, !".!?".contains(last) { text += "." }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: text)
    }
    var count: Int { inputs.withLock { $0.count } }
}
/// Punct behind a gate: a call waits while the gate is shut, and fails instead when `fails` is set.
private final class Gated: SentenceCleaning {
    let punct = Punct()
    let shut = Mutex(false)
    let fails = Mutex(false)
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        while shut.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
        if fails.withLock({ $0 }) { throw CancellationError() }
        return try await punct.clean(input)
    }
    var count: Int { punct.count }
}
/// Punct one call at a time: call `n` (counting from 0, in arrival order) waits until `released` is above `n`.
private final class Stepped: SentenceCleaning {
    let punct = Punct()
    let arrived = Mutex(0)
    let released = Mutex(0)
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        let index = arrived.withLock { value in defer { value += 1 }; return value }
        while released.withLock({ $0 }) <= index { try await Task.sleep(for: .milliseconds(2)) }
        return try await punct.clean(input)
    }
    func release() { released.withLock { $0 += 1 } }
    var calls: Int { arrived.withLock { $0 } }
    var count: Int { punct.count }
}
private final class PreviewThenFail: SentenceCleaning {
    let release = Mutex(false)

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        while !release.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
        throw SentenceCleanupError.providerError
    }

    func cleanLine(_ input: SentenceCleanupInput, progress: @escaping SentenceCleanupProgress) async throws -> ValidatedSentence {
        await progress(SentenceCleanupPreview("We leave "))
        return try await clean(input)
    }
}

private func line(_ sequence: Int, _ text: String) -> DictationRouteLine {
    .init(sequence: sequence, text: text, words: text.split(separator: " ").map { Word(text: String($0)) }, reason: "endpoint")
}
@MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline { if condition() { return }; try await Task.sleep(for: .milliseconds(2)) }
    if !condition() { Issue.record("Timed out waiting for condition") }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct StagedLiveTests {
    private func staged(_ cleaner: any SentenceCleaning, timeout: Duration = .milliseconds(200)) -> DictationPipeline {
        DictationPipeline(cleaner: cleaner, liveTimeout: timeout, stagedLive: true)
    }

    private func manual(_ cleaner: any SentenceCleaning, clock: any Clock<Duration> = ContinuousClock(),
                        pauseSends: Bool = false) -> DictationPipeline {
        DictationPipeline(cleaner: cleaner, clock: clock, liveSend: { .manual },
                          pauseSends: { pauseSends }, liveTimeout: .milliseconds(200), stagedLive: true)
    }

    @Test func aManualRunIgnoresPausesAndSentenceEndsUntilSendNowFlushesAfterTheFinalizeBoundary() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        await pipeline.receive(line(0, "we should ship it on friday after the review."))
        pipeline.boundary("endpoint")
        // A pause may start a speculative cleanup of the open unit, but nothing is sent or published by it.
        #expect(pipeline.liveRun?.snapshot.segments.first?.ready == false, "Neither a sentence end nor a pause sends in manual mode")
        await pipeline.sendNow()
        #expect(pipeline.liveRun?.snapshot.segments.first?.ready == false, "The unit waits for the finalize boundary")
        // The words the cut made final arrive before the boundary and belong to the sent unit.
        await pipeline.receive(.init(sequence: 1, text: "and the budget", words: [], reason: "finalize"))
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0.last } == "we should ship it on friday after the review. and the budget")
        // Words after the cut start the next unit.
        await pipeline.receive(line(2, "next thing"))
        #expect(pipeline.liveRun?.snapshot.segments.map(\.id) == [0, 2])
        await pipeline.reset()
    }

    @Test func aSpeculativeCleanupAtAPauseIsReusedByTheTapWhenNothingWasAdded() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        var events: [(String, [String: Any])] = []
        pipeline.diagnostics = { event, fields in events.append((event, fields)) }
        await pipeline.receive(line(0, "we should ship it on friday."))
        pipeline.boundary("endpoint")
        try await until { cleaner.inputs.withLock { $0.count } == 1 }
        #expect(pipeline.liveRun?.snapshot.segments.first?.ready == false, "Nothing is published by the speculation")
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0.count } == 1, "The tap reuses the request")
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We should ship it on friday.")
        #expect(events.first { $0.0 == "live2.cleanup" }?.1["speculation"] as? String == "landed")
        await pipeline.reset()
    }

    @Test func aSpeculativeCleanupIsDroppedWhenWordsWereAddedBeforeTheTap() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        var events: [(String, [String: Any])] = []
        pipeline.diagnostics = { event, fields in events.append((event, fields)) }
        await pipeline.receive(line(0, "we should ship it on friday."))
        pipeline.boundary("endpoint")
        try await until { cleaner.inputs.withLock { $0.count } == 1 }
        await pipeline.receive(line(1, "and the budget"))
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0 } == ["we should ship it on friday.", "we should ship it on friday. and the budget"])
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We should ship it on friday. and the budget")
        #expect(events.first { $0.0 == "live2.cleanup" }?.1["speculation"] as? String == "grew")
        await pipeline.reset()
    }

    @Test func shortUnitsAndAutoRunsStartNoSpeculation() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        await pipeline.receive(line(0, "ship it friday"))
        pipeline.boundary("endpoint")
        try await Task.sleep(for: .milliseconds(50))
        #expect(cleaner.inputs.withLock { $0.isEmpty })
        await pipeline.reset()
    }

    @Test func sendNowSendsAfterTheTimeoutWhenNoFinalizeBoundaryComes() async throws {
        let cleaner = Upper()
        let clock = VirtualClock()
        let pipeline = manual(cleaner, clock: clock)
        pipeline.cutRecognizer = { true }
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.sendNow()
        try await until { clock.sleeperCount > 0 }
        #expect(cleaner.inputs.withLock { $0.isEmpty })
        clock.advance(by: DictationPipeline.sendCutWait)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0 } == ["ship it friday"])
        await pipeline.reset()
    }

    @Test func sendRawNowPublishesTheOpenAndTheWaitingUnitsRawAndIgnoresTheirLateCleanup() async throws {
        let cleaner = Upper(slow: ["first unit stays slow"])
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        await pipeline.receive(line(0, "first unit stays slow"))
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { cleaner.inputs.withLock { $0 } == ["first unit stays slow"] }
        await pipeline.receive(line(1, "second unit raw"))
        await pipeline.sendRawNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.allSatisfy { $0.ready == true } == true }
        let segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.text) == ["first unit stays slow", "second unit raw"])
        #expect(cleaner.inputs.withLock { $0 } == ["first unit stays slow"], "The open unit is never sent for cleanup")
        await pipeline.reset()
    }

    @Test func discardNowKeepsTheOpenUnitForTheUndoWindowThenEmptiesItAndNeverCleansIt() async throws {
        let cleaner = Upper()
        let clock = VirtualClock()
        let pipeline = manual(cleaner, clock: clock)
        pipeline.cutRecognizer = { true }
        await pipeline.discardNow()
        #expect(pipeline.liveRun == nil, "Nothing to discard")
        await pipeline.receive(line(0, "never mind all of this"))
        await pipeline.discardNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.discarded == true }
        var unit = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(unit.text == "never mind all of this" && unit.closed == true && unit.ready == false)
        try await until { clock.sleeperCount > 0 }
        clock.advance(by: .seconds(DictationPipeline.discardUndoSeconds))
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        unit = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(unit.text.isEmpty && unit.discarded == nil)
        #expect(cleaner.inputs.withLock { $0.isEmpty })
        await pipeline.reset()
    }

    /// #347: the undo reverses the swipe. The words are the open unit again, pending in the preview and not cleaned; the next send
    /// cleans them like any open unit.
    @Test func undoDiscardNowPutsTheWordsBackAsTheOpenUnitAndTheNextSendCleansThem() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        await pipeline.receive(line(0, "bring it back"))
        await pipeline.discardNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.discarded == true }
        await pipeline.undoDiscardNow()
        var unit = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(unit.text == "bring it back" && unit.discarded == nil && unit.closed == false && unit.ready == false)
        #expect(cleaner.inputs.withLock { $0.isEmpty }, "The undo cleans nothing")
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        unit = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(unit.text == "Bring it back")
        #expect(cleaner.inputs.withLock { $0 } == ["bring it back"])
        await pipeline.reset()
    }

    @Test func sendNowSendsAtOnceWhenThereIsNothingToCutAndIsIgnoredWithoutAnOpenUnit() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { false }
        await pipeline.sendNow()
        #expect(pipeline.liveRun == nil)
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0 } == ["ship it friday"])
        await pipeline.reset()
    }

    /// Chunk mode (`staged` here): a pause cleans the open unit ahead and shows it, and sends nothing.
    @Test func aPauseCleansTheOpenUnitAheadAndShowsItWithoutSendingIt() async throws {
        let cleaner = Upper()
        let pipeline = staged(cleaner)
        await pipeline.receive(line(0, "ship it friday"))
        #expect(cleaner.inputs.withLock { $0.isEmpty }, "Nothing is cleaned before a pause")
        pipeline.boundary("endpoint")
        try await until { pipeline.liveRun?.snapshot.segments.first?.text == "Ship it friday" }
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.staged == true && !snapshot.complete)
        #expect(snapshot.segments.first == .init(id: 0, text: "Ship it friday", final: true, ready: false, closed: false))
        // The next words join the open unit, raw after the cleaned part.
        await pipeline.receive(line(1, "and the budget"))
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["Ship it friday and the budget"])
        await pipeline.reset()
    }

    @Test func theStopCleansEverythingNotSentAndEveryUnitIsReadyWhenTheTakeEnds() async throws {
        let cleaner = Upper()
        let pipeline = staged(cleaner)
        await pipeline.receive(line(0, "we should ship it on friday."))
        await pipeline.receive(line(1, "uh and the budget"))
        await pipeline.finishTake()
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.complete)
        #expect(snapshot.segments.map(\.text) == ["We should ship it on friday. uh and the budget"])
        #expect(snapshot.segments.allSatisfy { $0.ready == true && $0.cleaned })
        #expect(cleaner.inputs.withLock { $0.count } == 1, "Six words and a sentence end are too few for a pass: the stop's one call")
    }

    @Test func aCleanupThatRunsOutOfTimeIsTypedAsItsRawWords() async throws {
        let cleaner = Upper(slow: ["this one never comes back in time."])
        let pipeline = staged(cleaner)
        await pipeline.receive(line(0, "this one never comes back in time."))
        await pipeline.finishTake()
        let segment = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(segment.ready == true && segment.text == "this one never comes back in time." && !segment.cleaned)
        await pipeline.reset()
    }

    // MARK: Chunk mode (clean as I speak, send when I tap)

    /// `longPause`: short by default, so a pause after a few words still passes soon (`LiveChunking.longPause`).
    /// `timeout` only guards a hang: these cleaners all answer once their gate opens, and at the start of a full parallel run the
    /// pool stalls for seconds, so a short one races the gate it waits for. Tests of the timeout itself pass a short one.
    private func chunked(_ cleaner: any SentenceCleaning, pauseSends: Bool = false, longPause: Duration = .milliseconds(20),
                         timeout: Duration = .seconds(30), cutWait: Duration = DictationPipeline.sendCutWait) -> DictationPipeline {
        let pipeline = DictationPipeline(cleaner: cleaner, liveSend: { .sentence },
                                         pauseSends: { pauseSends }, liveTimeout: timeout, sendCutWait: cutWait, stagedLive: true,
                                         chunkLongPause: longPause)
        pipeline.cutRecognizer = { false }
        return pipeline
    }

    /// Three pauses, three passes: the preview shows each cleaned, settled sentences are frozen (the next pass cleans only the
    /// words after them), and nothing reaches the field.
    private func spokenWithThreePauses(_ cleaner: Punct, _ pipeline: DictationPipeline) async throws {
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. bring the charts"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 1 && pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts." }
        await pipeline.receive(line(1, "please. and fuel"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 2 && pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts please. And fuel." }
        await pipeline.receive(line(2, "for two days"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 3 && pipeline.liveRun?.snapshot.segments.first?.text.hasSuffix("two days.") == true }
    }

    @Test func chunkModeCleansInThePreviewButNeverSendsWithoutATapAndTheTapSendsOnePiece() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner, pipeline)
        var segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.text) == ["We leave at five. Bring the charts please. And fuel for two days."])
        #expect(segments.map(\.ready) == [false] && segments.map(\.closed) == [false], "Nothing goes to the field before the tap")
        #expect(cleaner.inputs.withLock { $0.map(\.text) } == ["we leave at five. bring the charts",
                                                               "we leave at five. bring the charts please. and fuel",
                                                               "bring the charts please. and fuel for two days"],
                "A frozen sentence is not cleaned again")
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.text) == ["We leave at five. Bring the charts please. And fuel for two days."], "One piece")
        #expect(cleaner.count == 4, "The tap's final whole pass")
        await pipeline.reset()
    }

    /// A tap runs a final whole pass: one line request over all of the unit's raw words, frozen sentences included, with a line's
    /// continuous context (the earlier units as previous lines, the text before the unit). Its result is the draft.
    @Test func chunkModeATapCleansTheWholeUnitFromItsRawWordsWithTheConversation() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "good morning team"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 1 && pipeline.liveRun?.snapshot.segments.first?.text == "Good morning team." }
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        let first = try #require(pipeline.liveRun?.snapshot)
        pipeline.acknowledgeDelivery(.init(runID: first.runID, version: first.version, stats: .init(), delivered: true,
                                           deliveredThrough: first.segments.first?.id))
        var sequence = 1
        for text in ["we leave at five. bring the charts", "please. and fuel", "for two days"] {
            let before = cleaner.count
            await pipeline.receive(line(sequence, text)); sequence += 1
            pipeline.boundary("endpoint")
            try await until { cleaner.count == before + 1 && pipeline.liveRun?.snapshot.segments.last?.cleaning == nil }
        }
        #expect(cleaner.inputs.withLock { $0.last?.text } == "bring the charts please. and fuel for two days", "The passes froze a sentence")
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.last?.ready == true }
        let whole = try #require(cleaner.inputs.withLock { $0.last })
        #expect(whole.text == "we leave at five. bring the charts please. and fuel for two days", "All raw words, the frozen ones too")
        #expect(whole.instructions == nil)
        #expect(whole.context?.previousLines == ["Good morning team."], "The conversation so far")
        #expect(whole.context?.textBeforeCursor == "Good morning team.")
        #expect(pipeline.liveRun?.snapshot.segments.last?.text == "We leave at five. Bring the charts please. And fuel for two days.")
        await pipeline.reset()
    }

    /// The tap's whole pass fails or runs out of time: the draft is the preview's cleaned text as it showed it (the passes, then
    /// the raw words said since), never all raw words, and no word is lost.
    @Test(arguments: [false, true]) func chunkModeATapWhoseWholePassFailsKeepsThePreviewsCleanedText(timesOut: Bool) async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner, timeout: .milliseconds(500))
        try await spokenWithThreePauses(cleaner.punct, pipeline)
        await pipeline.receive(line(3, "thanks"))
        let displayed = try shown(pipeline)
        #expect(displayed == "We leave at five. Bring the charts please. And fuel for two days. thanks")
        if timesOut { cleaner.shut.withLock { $0 = true } } else { cleaner.fails.withLock { $0 = true } }
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        let draft = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(draft.text == displayed && draft.editPreview == true)
        #expect(draft.cleaning == nil)
        cleaner.shut.withLock { $0 = false }
        await pipeline.reset()
    }

    /// Nothing in chunk mode is applied later from a pass the preview did not show: a pass still running at the tap is dropped
    /// when it lands, and should the tap's whole pass fail, the draft is exactly what the preview showed.
    @Test func chunkModeATapNeverRevealsAPassThePreviewDidNotShow() async throws {
        let cleaner = Stepped()
        let pipeline = chunked(cleaner, longPause: .seconds(3600), timeout: .milliseconds(500))
        var dropped: [String] = []
        pipeline.diagnostics = { event, fields in if event == "live2.chunk.dropped" { dropped.append(fields["reason"] as? String ?? "") } }
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. then bring the charts."))
        try await until { cleaner.calls == 1 }
        let displayed = try shown(pipeline)
        #expect(displayed == "we leave at five. then bring the charts.", "The pass is still running: the preview shows the raw words")
        await pipeline.sendNow(editPreview: true)
        try await until { cleaner.calls == 2 }
        // The whole pass (call 1) is held back past the timeout; the draft does not wait for the running pass (call 0).
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. then bring the charts.", "What the preview showed")
        cleaner.release()
        try await until { !dropped.isEmpty }
        #expect(dropped == ["superseded"] || dropped == ["unitClosed"])
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. then bring the charts.", "The late pass changes nothing")
        cleaner.release()
        await pipeline.reset()
    }

    /// A pass that lands while words keep arriving shows its cleaned part at once, the words said meanwhile raw after it; it
    /// waits neither for the next pass nor for a tap.
    @Test func chunkModeAPassLandingWhileWordsArriveShowsAtOnce() async throws {
        let cleaner = Stepped()
        let pipeline = chunked(cleaner, longPause: .seconds(3600))
        var dropped = 0
        pipeline.diagnostics = { event, _ in if event == "live2.chunk.dropped" { dropped += 1 } }
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. then bring the charts."))
        try await until { cleaner.calls == 1 }
        await pipeline.receive(line(1, "and fuel for"))
        await pipeline.receive(line(2, "two days"))
        cleaner.release()
        try await until { (try? self.shown(pipeline)) == "We leave at five. Then bring the charts. and fuel for two days" }
        #expect(cleaner.count == 1, "Shown before any later pass")
        #expect(dropped == 0)
        // The tap's whole pass (and any follow-up) cleans on; the tap starts from what the preview showed.
        cleaner.release(); cleaner.release()
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        await pipeline.reset()
    }

    /// A pass landing while a tap's cut still waits for the recognizer shows at once, and the tap starts from it.
    /// The cut ends only at the finalize below: at the start of a full parallel run the pool stalls for seconds, and a cut that
    /// gave up (1.5 s) before the pass landed drops the pass, which this test is not about.
    @Test func chunkModeAPassLandingDuringATapsCutShows() async throws {
        let cleaner = Stepped()
        let pipeline = chunked(cleaner, longPause: .seconds(3600), cutWait: .seconds(30))
        pipeline.cutRecognizer = { true }
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. then bring the charts."))
        try await until { cleaner.calls == 1 }
        let tap = Task { await pipeline.sendNow(editPreview: true) }
        try await Task.sleep(for: .milliseconds(20))
        cleaner.release()
        try await until { (try? self.shown(pipeline)) == "We leave at five. Then bring the charts." }
        pipeline.boundary("finalize")
        await tap.value
        try await until { cleaner.calls == 2 }
        cleaner.release()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Then bring the charts.")
        await pipeline.reset()
    }

    /// A pass keeps the conversation going: the sentences already frozen are its previous lines and stand before it.
    @Test func chunkModePassesCarryTheFrozenSentencesAsContext() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner, pipeline)
        let contexts = cleaner.inputs.withLock { $0.map(\.context) }
        #expect(contexts.first??.previousLines == [], "Nothing before the first pass")
        let third = try #require(contexts.last ?? nil)
        #expect(third.previousLines == ["We leave at five."])
        #expect(third.textBeforeCursor.hasSuffix("We leave at five."))
        await pipeline.reset()
    }

    /// The stop delivers as the sentence mode always did: the frozen sentences and the words no pass saw, cleaned once more as a
    /// bounded window, go in as one piece.
    @Test func chunkModeStopDeliversOnePieceCleaningOnlyWhatNoPassSaw() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner, pipeline)
        await pipeline.receive(line(3, "thanks"))
        await pipeline.finishTake()
        #expect(cleaner.inputs.withLock { $0.last?.text } == "and fuel for two days thanks", "Only the words after the frozen ones")
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["We leave at five. Bring the charts please. And fuel for two days thanks."])
        #expect(pipeline.liveRun?.complete == true && pipeline.liveRun?.snapshot.segments.allSatisfy { $0.ready == true } == true)
        await pipeline.reset()
    }

    /// The characters a snapshot segment marks as being cleaned (`LiveSegment.cleaning`).
    private func cleaning(_ pipeline: DictationPipeline) -> String? {
        guard let segment = pipeline.liveRun?.snapshot.segments.first, let range = segment.cleaning else { return nil }
        return String(Array(segment.text)[range])
    }

    /// Every admitted pause of a long chunk take starts a pass, whatever came before in the run: passes that landed, a tap
    /// whose draft the keyboard typed, a swipe-left whose undo window ended, a Stop and the next start.
    @Test func chunkModeKeepsPassingAtEveryPauseAfterATapADiscardAndAResume() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        var sequence = 0
        func speakAndPause(_ text: String) async throws {
            let before = cleaner.count
            await pipeline.receive(line(sequence, text)); sequence += 1
            pipeline.boundary("endpoint")
            try await until { cleaner.count == before + 1 }
            #expect(cleaner.count == before + 1, "A pass at the pause after \"\(text)\"")
        }
        for text in ["we leave at five", "bring the charts", "and fuel for two days", "the forecast looks fine"] {
            try await speakAndPause(text)
        }
        // A tap: the draft is cleaned and waits in the preview. Until the keyboard has typed it, a pause starts no pass and the
        // log says why.
        let skips = Mutex<[String]>([])
        pipeline.diagnostics = { event, fields in
            if event == "live2.chunk.skip", let reason = fields["guard"] as? String { skips.withLock { $0.append(reason) } }
        }
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        let calls = cleaner.count
        await pipeline.receive(line(sequence, "then we cross")); sequence += 1
        pipeline.boundary("endpoint")
        try await until { skips.withLock { $0 }.contains("pendingPreview") }
        #expect(skips.withLock { $0 } == ["fewWords", "pendingPreview"] && cleaner.count == calls,
                "Too few words for the pause; the long pause finds the draft still waiting")
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        pipeline.acknowledgeDelivery(.init(runID: snapshot.runID, version: snapshot.version, stats: .init(), delivered: true,
                                           deliveredThrough: snapshot.segments.first?.id))
        try await speakAndPause("to the island")
        // A swipe left, and its undo window ends.
        await pipeline.discardNow()
        try await until { pipeline.liveRun?.snapshot.segments.last?.discarded == true }
        try await until { pipeline.liveRun?.snapshot.segments.contains { $0.discarded == true } == false }
        for text in ["no wait", "we stay one more night"] { try await speakAndPause(text) }
        // A Stop, and the next start.
        await pipeline.pauseTake()
        try await until { pipeline.isPaused }
        pipeline.beginTake()
        for text in ["and leave on monday", "early in the morning"] { try await speakAndPause(text) }
        try await until { pipeline.liveRun?.snapshot.segments.last?.text
            == "No wait we stay one more night and leave on monday early in the morning." }
        await pipeline.reset()
    }

    @Test(arguments: [false, true]) func cleanupProgressStaysInThePreview(chunkMode: Bool) async throws {
        let cleaner = PreviewThenFail()
        let pipeline = chunkMode ? chunked(cleaner) : DictationPipeline(cleaner: cleaner, liveSend: { .manual },
                                                                       liveTimeout: .seconds(30), stagedLive: true)
        pipeline.cutRecognizer = { false }
        let raw = "um we leave at five. bring the charts"
        await pipeline.receive(line(0, raw))
        if chunkMode {
            pipeline.boundary("endpoint")
        } else {
            await pipeline.sendNow()
        }
        try await until { pipeline.liveRun?.snapshot.segments.first?.cleanupPreview != nil }
        if chunkMode { await pipeline.receive(line(1, "and fuel")) }
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        var take = StagedDictation()
        take.receive(snapshot)
        let layout = take.previewLayout
        let waiting = try #require(layout.waiting.first)
        #expect(layout.text == "We leave at five. bring the charts" + (chunkMode ? " and fuel" : ""))
        #expect(String(Array(layout.text)[waiting]) == "at five. bring the charts")
        #expect(snapshot.segments.first?.text == raw + (chunkMode ? " and fuel" : ""))
        #expect(snapshot.segments.first?.ready == false)
        if chunkMode { await pipeline.sendRawNow() }
        cleaner.release.withLock { $0 = true }
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.first?.cleanupPreview == nil)
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == raw + (chunkMode ? " and fuel" : ""))
        await pipeline.reset()
    }

    /// The words in a pass shimmer until it lands: the whole window, not the frozen sentences, not words said meanwhile.
    @Test func chunkModeMarksTheWordsInAPassUntilItLands() async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        cleaner.shut.withLock { $0 = true }
        await pipeline.receive(line(0, "we leave at five. bring the charts"))
        pipeline.boundary("endpoint")
        try await until { self.cleaning(pipeline) != nil }
        #expect(cleaning(pipeline) == "we leave at five. bring the charts")
        await pipeline.receive(line(1, "please. and fuel"))
        #expect(cleaning(pipeline) == "we leave at five. bring the charts", "Words said during the pass are not in it")
        cleaner.shut.withLock { $0 = false }
        // Those words end a sentence: they queued one follow-up pass, which starts when the first lands.
        try await until { cleaner.count == 2 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil
            && pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts please. And fuel." }
        pipeline.boundary("endpoint")
        #expect(cleaner.count == 2 && cleaning(pipeline) == nil, "Nothing new at the pause: no pass")
        // The third pass starts after the frozen sentence.
        cleaner.shut.withLock { $0 = true }
        await pipeline.receive(line(2, "for two days"))
        pipeline.boundary("endpoint")
        try await until { self.cleaning(pipeline) != nil }
        #expect(cleaning(pipeline) == "Bring the charts please. And fuel. for two days")
        cleaner.shut.withLock { $0 = false }
        try await until { cleaner.count == 3 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        await pipeline.reset()
    }

    /// The reasons of the passes a chunk run started (`live2.chunk.trigger`).
    private final class Reasons: Sendable {
        let list = Mutex<[String]>([])
    }
    private func triggers(_ pipeline: DictationPipeline) -> Reasons {
        let reasons = Reasons()
        pipeline.diagnostics = { event, fields in
            if event == "live2.chunk.trigger", let reason = fields["reason"] as? String { reasons.list.withLock { $0.append(reason) } }
        }
        return reasons
    }

    /// A pass needs `LiveChunking.minWords` new final words and an endpoint or a sentence end; `maxWords` of run-on speech pass
    /// alone; a pause after fewer words waits for the long pause.
    @Test func chunkModePassesAtEnoughWordsWithAnEndpointOrASentenceEndOrAtManyWords() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner, longPause: .seconds(3600))
        let reasons = triggers(pipeline)
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. bring"))
        #expect(cleaner.count == 0, "A sentence end after five words: no pass")
        await pipeline.receive(line(1, "the charts and"))
        try await until { cleaner.count == 1 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        await pipeline.receive(line(2, "the fuel and the water for the boat"))
        #expect(cleaner.count == 1, "Eight new words, no sentence end, no endpoint: no pass")
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 2 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        await pipeline.receive(line(3, "and then we sail along the coast past the old lighthouse and the harbour wall until"))
        #expect(cleaner.count == 2, "Sixteen run-on words: no pass")
        await pipeline.receive(line(4, "we reach the bay"))
        try await until { cleaner.count == 3 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        await pipeline.receive(line(5, "and anchor"))
        pipeline.boundary("endpoint")
        #expect(cleaner.count == 3, "A pause after two words: no pass before the long pause")
        #expect(reasons.list.withLock { $0 } == ["sentence+words", "endpoint+words", "words"])
        await pipeline.reset()
    }

    /// After a long pause (`LiveChunking.longPause`) any new final words pass, however few.
    @Test func chunkModePassesAfterALongPauseOverFewWords() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner, longPause: .milliseconds(100))
        let reasons = triggers(pipeline)
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave"))
        pipeline.boundary("endpoint")
        #expect(cleaner.count == 0)
        try await until { cleaner.count == 1 }
        #expect(reasons.list.withLock { $0 } == ["longPause"])
        try await Task.sleep(for: .milliseconds(250))
        #expect(cleaner.count == 1, "Nothing new: no second pass")
        await pipeline.reset()
    }

    /// Words still being recognised (the head) never enter a pass: its window ends at the last final word.
    @Test func chunkModePassesNeverTakeWordsStillBeingRecognised() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        await pipeline.receive(.init(sequence: 0, text: "we leave at five.", words: [], reason: "endpoint",
                                     remainingTail: "bring the charts and the fuel and the water for two days."))
        try await until { cleaner.count == 1 }
        #expect(cleaner.inputs.withLock { $0.map(\.text) } == ["we leave at five."])
        await pipeline.reset()
    }

    /// Triggers while a pass runs queue exactly one follow-up, over everything final by then.
    @Test func chunkModeTriggersDuringAPassQueueOneFollowUp() async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner, longPause: .seconds(3600))
        let reasons = triggers(pipeline)
        pipeline.beginTake()
        cleaner.shut.withLock { $0 = true }
        await pipeline.receive(line(0, "we leave at five and bring the charts."))
        try await until { self.cleaning(pipeline) != nil }
        await pipeline.receive(line(1, "then we fuel up and check the forecast."))
        await pipeline.receive(line(2, "and cast off at six."))
        pipeline.boundary("endpoint")
        cleaner.shut.withLock { $0 = false }
        try await until { cleaner.count == 2 && pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        try await Task.sleep(for: .milliseconds(50))
        #expect(cleaner.count == 2, "One follow-up, not one per trigger")
        #expect(cleaner.punct.inputs.withLock { $0.map(\.text) } == [
            "we leave at five and bring the charts.",
            "we leave at five and bring the charts. then we fuel up and check the forecast. and cast off at six."])
        #expect(reasons.list.withLock { $0 } == ["sentence+words", "sentence+words", "sentence+words", "endpoint+sentence+words"])
        await pipeline.reset()
    }

    /// What the keyboard's preview shimmers for the pipeline's snapshot: `StagedDictation`'s layout, as the row marks it.
    private func shimmering(_ pipeline: DictationPipeline) -> [String] {
        guard let snapshot = pipeline.liveRun?.snapshot else { return [] }
        var take = StagedDictation()
        take.receive(snapshot)
        let layout = take.previewLayout
        let text = Array(layout.text)
        let marks = layout.marks(for: layout.text) ?? []
        #expect(marks.indices.filter { marks[$0] == .waiting } == layout.waiting.flatMap { Array($0) })
        return layout.waiting.map { String(text[$0]) }
    }

    /// Whatever started it, a pass's words shimmer in the keyboard's preview until it lands, while new segments and the head keep
    /// arriving; frozen sentences and words said after it never do. The follow-up that starts as it lands shimmers at once.
    @Test(arguments: ["sentence+words", "endpoint+words", "words", "longPause"])
    func chunkModeShimmersEveryPassUntilItLands(_ kind: String) async throws {
        let cleaner = Stepped()
        let pipeline = chunked(cleaner, longPause: kind == "longPause" ? .milliseconds(30) : .seconds(3600))
        let reasons = triggers(pipeline)
        pipeline.beginTake()
        let first: String
        switch kind {
        case "sentence+words": first = "we leave at five and bring the charts."
        case "endpoint+words": first = "we leave at five and bring the charts"
        case "words": first = "we leave at five and bring the charts and the fuel and the water for the long trip out west"
        default: first = "we leave"
        }
        await pipeline.receive(line(0, first))
        if kind.hasPrefix("endpoint") || kind == "longPause" { pipeline.boundary("endpoint") }
        try await until { !self.shimmering(pipeline).isEmpty }
        #expect(reasons.list.withLock { $0 } == [kind])
        #expect(shimmering(pipeline) == [first])
        // Words keep coming while it runs: final segments, the head. Only the pass's words shimmer.
        await pipeline.receive(line(1, "then we sail"))
        pipeline.tailChanged("along the")
        #expect(shimmering(pipeline) == [first], "Words said during the pass are not in it")
        await pipeline.receive(line(2, "along the coast to the bay."))
        pipeline.tailChanged("past")
        #expect(shimmering(pipeline) == [first], "Words said during the pass are not in it")
        // A trigger during the pass queues one follow-up: it starts as the pass lands and shimmers at once.
        pipeline.boundary("endpoint")
        try await Task.sleep(for: .milliseconds(60))
        cleaner.release()
        try await until { cleaner.count == 1 && cleaner.calls == 2 }
        let landed = try #require(pipeline.liveRun?.snapshot.segments.first?.text)
        #expect(landed.hasSuffix("then we sail along the coast to the bay."), "The landed pass, then the raw words said since")
        #expect(shimmering(pipeline) == [landed], "The follow-up cleans the landed pass again and the words since")
        cleaner.release()
        try await until { cleaner.count == 2 && self.shimmering(pipeline).isEmpty }
        #expect(pipeline.liveRun?.snapshot.segments.first?.cleaning == nil, "Landed: nothing shimmers")
        await pipeline.reset()
    }

    @Test func chunkModeAFailedPassClearsTheMark() async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        cleaner.shut.withLock { $0 = true }
        cleaner.fails.withLock { $0 = true }
        await pipeline.receive(line(0, "we leave at five"))
        pipeline.boundary("endpoint")
        try await until { self.cleaning(pipeline) != nil }
        cleaner.shut.withLock { $0 = false }
        try await until { pipeline.liveRun?.snapshot.segments.first?.cleaning == nil }
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "we leave at five" && cleaner.count == 0)
        await pipeline.reset()
    }

    /// After a tap the preview keeps the text it showed and all of it shimmers until the final whole pass lands, also when the
    /// last pass covered everything.
    @Test func chunkModeATapShimmersTheWholePreviewUntilTheWholePassLands() async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner.punct, pipeline)
        cleaner.shut.withLock { $0 = true }
        await pipeline.receive(line(3, "thanks"))
        await pipeline.sendNow(editPreview: true)
        let segment = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(segment.closed == true && segment.ready == false)
        #expect(segment.text == "We leave at five. Bring the charts please. And fuel for two days. thanks", "The text it showed")
        #expect(cleaning(pipeline) == segment.text, "All of it, the frozen sentences too")
        #expect(shimmering(pipeline) == [segment.text])
        cleaner.shut.withLock { $0 = false }
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.first?.cleaning == nil && shimmering(pipeline).isEmpty)
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts please. And fuel for two days thanks.")
        await pipeline.reset()

        // Nothing new since the last pass: the whole pass still runs and all of it shimmers.
        let gated = Gated()
        let covered = chunked(gated)
        try await spokenWithThreePauses(gated.punct, covered)
        gated.shut.withLock { $0 = true }
        await covered.sendNow(editPreview: true)
        let text = "We leave at five. Bring the charts please. And fuel for two days."
        #expect(covered.liveRun?.snapshot.segments.first?.text == text)
        #expect(cleaning(covered) == text && shimmering(covered) == [text])
        gated.shut.withLock { $0 = false }
        try await until { covered.liveRun?.snapshot.segments.first?.ready == true }
        #expect(gated.count == 4)
        await covered.reset()

        // No pass yet: the raw words the preview showed shimmer, all of them.
        let early = Gated()
        let fresh = chunked(early, longPause: .seconds(3600))
        fresh.beginTake()
        await fresh.receive(line(0, "we leave"))
        early.shut.withLock { $0 = true }
        await fresh.sendNow(editPreview: true)
        #expect(shimmering(fresh) == ["we leave"])
        early.shut.withLock { $0 = false }
        try await until { fresh.liveRun?.snapshot.segments.first?.ready == true }
        #expect(fresh.liveRun?.snapshot.segments.first?.text == "We leave.")
        await fresh.reset()
    }

    /// The keyboard's tap composes a draft: it starts from the cleaned text the preview showed, not from the raw words.
    @Test func chunkModeTapComposesADraftFromTheShownText() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. bring the charts"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 1 && pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts." }
        await pipeline.receive(line(1, "please"))
        await pipeline.sendNow(editPreview: true)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        let draft = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(draft.editPreview == true && draft.text == "We leave at five. Bring the charts please.")
        #expect(draft.previewSource == "We leave at five. Bring the charts. please", "The transition starts from what the preview showed")
        await pipeline.reset()
    }

    /// Holding the preview to speak an instruction drops the live cleanup, frozen sentences included: the raw words are cleaned
    /// afresh with it, as in tap mode.
    @Test func chunkModeHoldWithAnInstructionCleansAgainFromTheRawWords() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner, pipeline)
        let runID = try #require(pipeline.liveRun?.runID)
        let hold = KeyboardRequest.PreviewHold(id: UUID().uuidString, runID: runID)
        #expect(pipeline.beginPreviewHold(hold, anchor: nil))
        pipeline.endPreviewHold(hold, anchor: nil, instructions: "make it formal")
        try await until { cleaner.count == 4 }
        let last = try #require(cleaner.inputs.withLock { $0.last })
        #expect(last.text == "we leave at five. bring the charts please. and fuel for two days" && last.instructions == "make it formal")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.first?.editPreview == true)
        #expect(cleaner.count == 4)
        await pipeline.reset()
    }

    /// The text the preview shows for the run's first unit.
    private func shown(_ pipeline: DictationPipeline) throws -> String {
        try #require(pipeline.liveRun?.snapshot.segments.first?.text)
    }

    /// Swipe right: what the preview shows is what lands, at once and with no further call: the frozen sentences and the last
    /// pass cleaned, then any raw words said since, as displayed.
    @Test func chunkModeSwipeRightInsertsExactlyWhatThePreviewShows() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner, pipeline)
        var displayed = try shown(pipeline)
        await pipeline.sendRawNow()
        var segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.ready) == [true] && segments.map(\.text) == [displayed])
        #expect(displayed == "We leave at five. Bring the charts please. And fuel for two days.")
        #expect(cleaner.count == 3, "No call: the passes' text as shown")
        await pipeline.reset()

        // A raw tail no pass saw lands raw after the cleaned part, as displayed.
        let tailCleaner = Punct()
        let tail = chunked(tailCleaner)
        try await spokenWithThreePauses(tailCleaner, tail)
        await tail.receive(line(3, "thanks"))
        displayed = try shown(tail)
        #expect(displayed == "We leave at five. Bring the charts please. And fuel for two days. thanks")
        await tail.sendRawNow()
        segments = try #require(tail.liveRun?.snapshot.segments)
        #expect(segments.map(\.ready) == [true] && segments.map(\.text) == [displayed])
        #expect(segments.first?.cleaning == nil && tailCleaner.count == 3)
        await tail.reset()

        // No pass yet: the preview shows the raw words, and they land.
        let rawCleaner = Punct()
        let fresh = chunked(rawCleaner)
        fresh.beginTake()
        await fresh.receive(line(0, "we leave at five"))
        displayed = try shown(fresh)
        await fresh.sendRawNow()
        #expect(fresh.liveRun?.snapshot.segments.map(\.text) == ["we leave at five"] && displayed == "we leave at five")
        #expect(fresh.liveRun?.snapshot.segments.first?.ready == true && rawCleaner.count == 0)
        await fresh.reset()
    }

    /// A pass still running at the swipe is not waited for, and its late result changes nothing that landed.
    @Test func chunkModeSwipeRightDuringAPassInsertsTheShownTextWithoutWaiting() async throws {
        let cleaner = Gated()
        let pipeline = chunked(cleaner)
        try await spokenWithThreePauses(cleaner.punct, pipeline)
        cleaner.shut.withLock { $0 = true }
        await pipeline.receive(line(3, "thanks."))
        try await until { self.cleaning(pipeline) != nil }
        let displayed = try shown(pipeline)
        await pipeline.sendRawNow()
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == [displayed])
        #expect(pipeline.liveRun?.snapshot.segments.first?.ready == true)
        cleaner.shut.withLock { $0 = false }
        try await until { cleaner.count == 4 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == [displayed], "The late pass changes nothing")
        await pipeline.reset()
    }

    /// Swipe left discards for the undo window, and the undo shows the words cleaned again, as the preview had them.
    @Test func chunkModeSwipeLeftDiscardsWithUndo() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. bring the charts"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 1 && pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts." }
        await pipeline.discardNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.discarded == true }
        await pipeline.undoDiscardNow()
        let unit = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(unit.text == "We leave at five. Bring the charts." && unit.closed == false && unit.ready == false)
        #expect(cleaner.count == 1)
        await pipeline.reset()
    }

    // MARK: Tap mode

    /// Tap mode cleans ahead at pauses, but the tap sends the whole text as one piece, reusing the background result.
    @Test func aTapSendsEverythingSpokenAsOnePieceAndReusesTheBackgroundCleanup() async throws {
        let cleaner = Punct()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { false }
        await pipeline.receive(line(0, "we met at the harbour today."))
        pipeline.boundary("endpoint")
        await pipeline.receive(line(1, "the boat looks fine. the engine needs work"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 2 }
        #expect(pipeline.liveRun?.snapshot.segments.first?.text == "we met at the harbour today. the boat looks fine. the engine needs work",
                "The preview shows the raw words until the tap")
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        let segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.text) == ["We met at the harbour today. The boat looks fine. The engine needs work."])
        #expect(cleaner.count == 2, "The tap reused the pause's cleanup")
        await pipeline.reset()
    }

    /// Holding the preview to speak an instruction drops the background cleanup: the words are cleaned afresh with it.
    @Test func aHoldWithAnInstructionDiscardsTheBackgroundCleanup() async throws {
        let cleaner = Punct()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { false }
        await pipeline.receive(line(0, "we met at the harbour today"))
        pipeline.boundary("endpoint")
        try await until { cleaner.count == 1 }
        let runID = try #require(pipeline.liveRun?.runID)
        let hold = KeyboardRequest.PreviewHold(id: UUID().uuidString, runID: runID)
        #expect(pipeline.beginPreviewHold(hold, anchor: nil))
        pipeline.endPreviewHold(hold, anchor: nil, instructions: "make it formal")
        try await until { cleaner.count == 2 }
        let second = try #require(cleaner.inputs.withLock { $0.last })
        #expect(second.text == "we met at the harbour today" && second.instructions == "make it formal")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.count == 2)
        await pipeline.reset()
    }

    // MARK: Pause (the mic key in manual mode)

    @Test func aPausedManualRunKeepsItsWordsPendingAndTheNextStartAppendsToTheSameUnit() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        let runID = try #require(pipeline.liveRun?.runID)
        await pipeline.pauseTake()
        var snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(pipeline.isPaused && snapshot.paused == true && !snapshot.complete)
        #expect(snapshot.segments.map(\.ready) == [false], "Nothing is cleaned or sent by the pause")
        #expect(cleaner.inputs.withLock { $0.isEmpty })
        // The next start continues the run: same id, no new run, and the words join the open unit.
        pipeline.beginTake()
        snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(!pipeline.isPaused && snapshot.paused == nil && snapshot.runID == runID)
        await pipeline.receive(line(1, "and the budget"))
        #expect(pipeline.liveRun?.snapshot.segments.count == 1)
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0 } == ["ship it friday and the budget"], "Both parts are cleaned as one unit")
        #expect(pipeline.liveRun?.runID == runID && pipeline.liveRun?.complete == false, "The take goes on after the send")
        await pipeline.reset()
    }

    @Test func aTapWhilePausedCleansTheWordsAndEndsTheRun() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { Issue.record("Nothing listens while paused: there is no cut"); return true }
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.pauseTake()
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.complete == true }
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.segments.map(\.text) == ["Ship it friday"] && snapshot.segments.allSatisfy { $0.ready == true })
        #expect(snapshot.paused == nil && !pipeline.isPaused)
        // The next start is a new run.
        pipeline.beginTake()
        await pipeline.receive(line(1, "next take"))
        #expect(pipeline.liveRun?.runID != snapshot.runID)
        await pipeline.reset()
    }

    @Test func aSwipeWhilePausedInsertsTheWordsRawWithNoCleanup() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.pauseTake()
        await pipeline.sendRawNow()
        try await until { pipeline.liveRun?.complete == true }
        let segment = try #require(pipeline.liveRun?.snapshot.segments.first)
        #expect(segment.text == "ship it friday" && !segment.cleaned && segment.ready == true)
        #expect(cleaner.inputs.withLock { $0.isEmpty })
        await pipeline.reset()
    }

    @Test func theSessionEndingCompletesAPausedRunWithItsWordsCleaned() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.pauseTake()
        await pipeline.finishTake()
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.complete && snapshot.paused == nil && !pipeline.isPaused)
        #expect(snapshot.segments.map(\.text) == ["Ship it friday"], "End of take cleans what was pending, as a Stop does")
        await pipeline.reset()
    }

    @Test func aPauseWithNothingPendingEndsTheTakeLikeAStop() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { false }
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        await pipeline.pauseTake()
        #expect(pipeline.liveRun?.complete == true && !pipeline.isPaused, "Everything was sent: nothing to hold")
        await pipeline.reset()
    }

    /// "Stop sends to field" on: Stop ends the take and delivers what is left, in tap mode and in chunk mode.
    @Test(arguments: [true, false]) func withPauseSendsAStopEndsTheTakeAndDelivers(manual: Bool) async throws {
        let cleaner = Punct()
        let pipeline = manual ? self.manual(cleaner, pauseSends: true) : chunked(cleaner, pauseSends: true)
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        await pipeline.pauseTake()
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.complete && snapshot.paused == nil && !pipeline.isPaused)
        #expect(snapshot.segments.map(\.text) == ["Ship it friday."] && snapshot.segments.allSatisfy { $0.ready == true })
        await pipeline.reset()
    }

    /// Chunk mode, "Stop sends to field" off (the default): Stop pauses like tap mode. Nothing goes to the field, a pass over
    /// the words no pass saw shows them cleaned in the preview, and the next start continues the same run.
    @Test func aChunkModeStopPausesKeepsTheCleanedPreviewAndTheNextStartContinues() async throws {
        let cleaner = Punct()
        let pipeline = chunked(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "we leave at five. bring the charts"))
        let runID = try #require(pipeline.liveRun?.runID)
        await pipeline.pauseTake()
        #expect(pipeline.isPaused && pipeline.liveRun?.snapshot.paused == true && pipeline.liveRun?.complete == false)
        try await until { pipeline.liveRun?.snapshot.segments.first?.text == "We leave at five. Bring the charts." }
        var segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.map(\.ready) == [false] && segments.map(\.closed) == [false], "Nothing is sent by the pause")
        #expect(cleaner.count == 1)
        pipeline.beginTake()
        #expect(!pipeline.isPaused && pipeline.liveRun?.runID == runID && pipeline.liveRun?.snapshot.paused == nil)
        await pipeline.receive(line(1, "please"))
        segments = try #require(pipeline.liveRun?.snapshot.segments)
        #expect(segments.count == 1 && segments.first?.text == "We leave at five. Bring the charts. please", "The words join the unit")
        await pipeline.sendNow()
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["We leave at five. Bring the charts please."])
        #expect(pipeline.liveRun?.runID == runID)
        await pipeline.reset()
    }

    @Test func aSpeculativeCleanupStartedAtThePauseIsReusedAfterTheResume() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.cutRecognizer = { true }
        pipeline.beginTake()
        await pipeline.receive(line(0, "we should ship it friday"))
        await pipeline.pauseTake()
        try await until { cleaner.inputs.withLock { $0.count } == 1 }
        pipeline.beginTake()
        await pipeline.sendNow()
        pipeline.boundary("finalize")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(cleaner.inputs.withLock { $0.count } == 1, "An unchanged text keeps its request across pause and resume")
        await pipeline.reset()
    }

    @Test func aRunTheKeyboardStoppedFollowingIsNeverPausedOrResumed() async throws {
        let cleaner = Upper()
        let pipeline = manual(cleaner)
        pipeline.beginTake()
        await pipeline.receive(line(0, "ship it friday"))
        let runID = try #require(pipeline.liveRun?.runID)
        // The keyboard went to another field before the stop: the stop ends the run.
        pipeline.acknowledgeDelivery(.init(runID: runID, version: 1, stats: .init(), delivered: false, ended: true))
        await pipeline.pauseTake()
        #expect(pipeline.liveRun?.complete == true && !pipeline.isPaused)
        await pipeline.reset()

        // Or while paused: it ends at once.
        pipeline.beginTake()
        await pipeline.receive(line(1, "next thing here"))
        let second = try #require(pipeline.liveRun?.runID)
        await pipeline.pauseTake()
        #expect(pipeline.isPaused)
        pipeline.acknowledgeDelivery(.init(runID: second, version: 1, stats: .init(), delivered: false, ended: true))
        try await until { pipeline.liveRun?.complete == true }
        #expect(!pipeline.isPaused)
        pipeline.beginTake()
        await pipeline.receive(line(2, "third take"))
        #expect(pipeline.liveRun?.runID != second)
        await pipeline.reset()
    }

    /// A session reset that drops a run before it ended says so (`live2.run.drop`): otherwise the run just has no `live2.run.end`.
    @Test func aResetThatDropsAnUnfinishedRunIsLogged() async throws {
        let pipeline = manual(Upper())
        var drops: [[String: Any]] = []
        pipeline.diagnostics = { event, fields in if event == "live2.run.drop" { drops.append(fields) } }
        pipeline.beginTake()
        await pipeline.receive(line(0, "words that wait"))
        await pipeline.pauseTake()
        await pipeline.reset()
        #expect(drops.count == 1 && drops.first?["paused"] as? Bool == true && drops.first?["sentences"] as? Int == 1)
        pipeline.beginTake()
        await pipeline.receive(line(1, "a take that ends"))
        await pipeline.finishTake()
        await pipeline.reset()
        #expect(drops.count == 1, "a run that ended is not dropped")
    }
}

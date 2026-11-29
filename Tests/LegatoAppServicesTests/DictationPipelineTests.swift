import Foundation
import Synchronization
import Testing
import LegatoAgent
import LegatoCore
import LegatoComposerDoc
import LegatoKeyboardCore
@testable import LegatoAppServices

private final class StubCleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    let warms = Mutex(0)
    let slow: Set<Int>
    init(slow: Set<Int> = []) { self.slow = slow }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        inputs.withLock { $0.append(input) }
        if slow.contains(input.sequence) { try await Task.sleep(for: .seconds(10)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text.capitalized + ".")
    }
    func warmDictation(_ style: DictationCleanupStyle) async { warms.withLock { $0 += 1 } }
}
/// The first two calls take 200 ms, later ones return at once; everything is upper-cased.
private final class SlowFirstCleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        let n = inputs.withLock { $0.append(input); return $0.count }
        if n <= 2 { try await Task.sleep(for: .milliseconds(200)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text.uppercased())
    }
}
private final class FnCleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    let transform: @Sendable (SentenceCleanupInput) -> String
    /// The first this many calls take 200 ms.
    let slowFirst: Int
    init(slowFirst: Int = 0, _ transform: @escaping @Sendable (SentenceCleanupInput) -> String) { self.slowFirst = slowFirst; self.transform = transform }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        let n = inputs.withLock { $0.append(input); return $0.count }
        if n <= slowFirst { try await Task.sleep(for: .milliseconds(200)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: transform(input))
    }
}
/// Drops fillers the way the model does: an all-filler unit comes back empty.
private final class UnitCleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        inputs.withLock { $0.append(input) }
        let fillers: Set<String> = ["um", "uh", "so", "yeah"]
        let words = input.text.split(separator: " ").map(String.init).filter { !fillers.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
        let text = words.joined(separator: " ")
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: text.prefix(1).uppercased() + text.dropFirst())
    }
}
private func routeLine(_ sequence: Int, _ text: String, reason: String = "endpoint") -> DictationRouteLine {
    .init(sequence: sequence, text: text, words: text.split(separator: " ").map { Word(text: String($0)) }, reason: reason)
}
/// Polls until `condition` holds, for at most 10 s of real time (a slow runner fails fast instead of hanging the suite).
@MainActor private func until(_ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline { if condition() { return }; try await Task.sleep(for: .milliseconds(2)) }
    if !condition() { Issue.record("Timed out waiting for condition") }
}

private actor LiveHistory: HistoryStore {
    private var entries: [DictationEntry] = []
    func append(_ entry: DictationEntry) { entries.append(entry) }
    func upsert(_ entry: DictationEntry) {
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
    }
    func recent(limit: Int) -> [DictationEntry] { Array(entries.suffix(limit)) }
    func delete(id: UUID) { entries.removeAll { $0.id == id } }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct DictationPipelineTests {
    @Test func aSecondTapResendsTheCleanedDraftAndNewSpeechAsOneEditableText() async throws {
        let firstDraft = "Let's meet on Tuesday at ten."
        let revisedDraft = "Let's meet on Wednesday at ten."
        let cleaner = FnCleaner { $0.sequence == 0 ? firstDraft : revisedDraft }
        let pipeline = DictationPipeline(history: LiveHistory(), cleaner: cleaner, sendMode: { .live },
                                        supportsLive: true, liveSend: { .manual }, stagedLive: true)
        let firstOperation = UUID(), secondOperation = UUID()
        pipeline.beginTake()
        await pipeline.receive(routeLine(0, "um let's meet Tuesday at ten"))
        await pipeline.sendNow(editPreview: true, operationID: firstOperation)
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }
        #expect(pipeline.liveRun?.snapshot.previewDiagnosticRevision()?.operationID == firstOperation)

        let runID = try #require(pipeline.liveRun?.runID)
        let anchor = KeyboardRequest.PreviewAnchor(runID: runID, unitID: 0)
        await pipeline.receive(routeLine(1, "Actually make that Wednesday."))
        await pipeline.sendNow(editPreview: true, preview: anchor, operationID: secondOperation)
        try await until { pipeline.liveRun?.snapshot.segments.first?.text == revisedDraft }

        let input = try #require(cleaner.inputs.withLock { $0.last })
        #expect(input.text == firstDraft + " Actually make that Wednesday.")
        #expect(input.dictation?.previousLines == [])
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == [revisedDraft])
        let revision = try #require(pipeline.liveRun?.snapshot.previewDiagnosticRevision())
        #expect(revision.operationID == secondOperation)
        #expect(revision.phase == .ready)
        #expect(revision.inputCharacters == input.text.count)
        #expect(revision.resultCharacters == revisedDraft.count)
    }

    @Test func heldInstructionsCanReviseAnExistingPreviewWithoutMoreDraftSpeech() async throws {
        let cleaner = FnCleaner { $0.dictation?.instructions == "make it uppercase" ? $0.text.uppercased() : $0.text }
        let pipeline = DictationPipeline(history: LiveHistory(), cleaner: cleaner, sendMode: { .live },
                                        supportsLive: true, liveSend: { .manual }, stagedLive: true)
        pipeline.beginTake()
        await pipeline.receive(routeLine(0, "Meet by the ferry."))
        let runID = try #require(pipeline.liveRun?.runID)
        let first = KeyboardRequest.PreviewHold(id: "first", runID: runID)
        #expect(pipeline.beginPreviewHold(first, anchor: nil))
        pipeline.endPreviewHold(first, anchor: nil, instructions: "")
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }

        let anchor = KeyboardRequest.PreviewAnchor(runID: runID, unitID: 0)
        let second = KeyboardRequest.PreviewHold(id: "second", runID: runID)
        #expect(pipeline.beginPreviewHold(second, anchor: anchor))
        pipeline.endPreviewHold(second, anchor: anchor, instructions: "make it uppercase")
        await pipeline.receive(routeLine(1, "bring a blue bag"))
        try await until { pipeline.liveRun?.snapshot.segments.first?.ready == true }

        let inputs = cleaner.inputs.withLock { $0 }
        #expect(inputs.count == 2)
        #expect(inputs.last?.text == "Meet by the ferry.")
        #expect(inputs.last?.dictation?.instructions == "make it uppercase")
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["MEET BY THE FERRY.", "bring a blue bag"])
    }

    @Test func macLiveHistoryKeepsOneEntryForFinalSegmentsAndCleanup() async throws {
        let history = LiveHistory()
        let pipeline = DictationPipeline(history: history, cleaner: UnitCleaner(), sendMode: { .live },
            supportsLive: true, groupsLiveHistory: true)
        pipeline.beginTake()
        await pipeline.receive(routeLine(0, "um bring the laptop"))
        await pipeline.receive(routeLine(1, "and the charger"))
        pipeline.tailChanged("unfinished words")
        await pipeline.settleHistory()
        let checkpoint = try #require(await history.recent(limit: 10).first)
        #expect(checkpoint.text == "um bring the laptop and the charger")
        #expect(await history.recent(limit: 10).count == 1)
        pipeline.tailChanged("")
        await pipeline.finishTake()
        await pipeline.settleHistory()
        let finished = try #require(await history.recent(limit: 10).first)
        #expect(finished.id == checkpoint.id)
        #expect(finished.text == "Bring the laptop and the charger")
        #expect(finished.rawText == "um bring the laptop and the charger")
        #expect(await history.recent(limit: 10).count == 1)

        pipeline.beginTake()
        await pipeline.receive(routeLine(2, "second dictation"))
        await pipeline.finishTake()
        await pipeline.settleHistory()
        let entries = await history.recent(limit: 10)
        #expect(entries.count == 2)
        #expect(entries.first?.id == checkpoint.id)
        #expect(entries.last?.text == "Second dictation")
    }

    @Test func macLiveHistoryCheckpointsSurviveResetWithoutJoiningTheNextTake() async throws {
        let history = LiveHistory()
        let pipeline = DictationPipeline(history: history, cleaner: UnitCleaner(), sendMode: { .live },
            supportsLive: true, groupsLiveHistory: true)
        await pipeline.receive(routeLine(0, "first raw checkpoint"))
        await pipeline.reset()
        await pipeline.receive(routeLine(0, "second raw checkpoint"))
        await pipeline.settleHistory()
        let entries = await history.recent(limit: 10)
        #expect(entries.map(\.text) == ["first raw checkpoint", "second raw checkpoint"])
        #expect(Set(entries.map(\.id)).count == 2)
    }

    @Test func macLiveHistoryDoesNotCheckpointSecureSpeech() async {
        let history = LiveHistory()
        let pipeline = DictationPipeline(history: history, cleaner: UnitCleaner(), sendMode: { .live },
            supportsLive: true, groupsLiveHistory: true)
        pipeline.keepsTakes = { false }
        await pipeline.receive(routeLine(0, "private words"))
        await pipeline.finishTake()
        await pipeline.settleHistory()
        #expect(await history.recent(limit: 10).isEmpty)
    }







    @Test func warmingIsThrottledToTheCacheLifetime() async {
        let cleaner = StubCleaner()
        let pipeline = DictationPipeline(cleaner: cleaner, supportsLive: true)
        await pipeline.warm(); await pipeline.warm()
        #expect(cleaner.warms.withLock { $0 } == 1)
        await pipeline.reset()
        await pipeline.warm()
        #expect(cleaner.warms.withLock { $0 } == 2, "A new keyboard session warms again")
    }
}

extension DictationPipelineTests {

}

@MainActor @Suite(.timeLimit(.minutes(1))) struct LiveDictationPipelineTests {
    private func live(_ cleaner: StubCleaner = StubCleaner(), supportsLive: Bool = true, timeout: Duration = .milliseconds(200)) -> DictationPipeline {
        DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: supportsLive, liveTimeout: timeout)
    }

    @Test func theTargetIsRawFinalsThenTheHeadAndCleanedSentencesLandOnceTheTakeEnds() async throws {
        // Call 2 is the whole take's cleanup at the stop: it times out too, so the units' results stand.
        let cleaner = StubCleaner(slow: [0, 2])
        let pipeline = live(cleaner)
        var published: [LiveDictationSnapshot?] = []
        pipeline.onLiveChange = { published.append($0) }
        pipeline.tailChanged("hello wor")
        await pipeline.receive(routeLine(0, "hello world this is sentence one."))
        pipeline.tailChanged("and then")
        let run = try #require(pipeline.liveRun)
        #expect(run.snapshot.segments == [.init(id: 0, text: "hello world this is sentence one.", final: true), .init(id: 1, text: "and then", final: false)])
        // Sentence 1 is cleaned (sentence 0 is slow) but held back while the mic is open.
        await pipeline.receive(routeLine(1, "and this is the second one."))
        try await until { pipeline.pending < 2 }
        #expect(pipeline.liveRun?.snapshot.segments.contains { $0.cleaned } == false)
        #expect(published.allSatisfy { $0?.segments.contains { $0.cleaned } != true })
        // The stop says so at once (the keyboard holds the user's keys), waits for cleanup (sentence 0 times out: raw),
        // then publishes one target with the cleaned sentences.
        let before = published.count
        await pipeline.finishTake()
        #expect(published.count == before + 2)
        let stopped = try #require(published[before])
        #expect(stopped.stopped == true && !stopped.complete && !stopped.segments.contains { $0.cleaned })
        let last = try #require(published.last ?? nil)
        #expect(last.stopped == nil)
        #expect(last.complete && last.segments == [.init(id: 0, text: "hello world this is sentence one.", final: true),
                                                   .init(id: 1, text: "And This Is The Second One..", cleaned: true, final: true)])
        #expect(pipeline.outbox.isEmpty, "Live never uses the line outbox")
        #expect(published.compactMap { $0?.version } == published.compactMap { $0?.version }.sorted())
    }

    @Test func finalizingAPrefixKeepsTheRemainingSpokenWordsInEveryPublication() async throws {
        let pipeline = live()
        var published: [String] = []
        pipeline.onLiveChange = { snapshot in
            if let snapshot { published.append(snapshot.segments.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")) }
        }
        pipeline.tailChanged("the first sentence. the next words are already visible")
        await pipeline.receive(DictationRouteLine(sequence: 0, text: "the first sentence.", words: [], reason: "punctuation",
                                                  remainingTail: "the next words are already visible"))
        pipeline.tailChanged("the next words are already visible")
        #expect(published.allSatisfy { $0 == "the first sentence. the next words are already visible" },
                "Moving words from the head into finals cannot erase and retype their unchanged suffix")
        // A genuine provider revision still changes the head immediately; atomic rollover does not hide retractions.
        pipeline.tailChanged("the corrected next words")
        #expect(published.last == "the first sentence. the corrected next words")
        await pipeline.receive(DictationRouteLine(sequence: 1, text: "the corrected next words", words: [], reason: "finished",
                                                  remainingTail: ""))
        #expect(pipeline.liveRun?.isSpeaking == false)
        #expect(published.last == "the first sentence. the corrected next words")
        await pipeline.reset()
    }

    @Test func finishingWaitsForCleanupAndCompletesTheRun() async throws {
        let pipeline = live()
        await pipeline.receive(routeLine(0, "only sentence"))
        await pipeline.finishTake()
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.complete && snapshot.segments == [.init(id: 0, text: "Only Sentence.", cleaned: true, final: true)])
        // The next words start a new run.
        pipeline.tailChanged("again")
        #expect(pipeline.liveRun?.runID != snapshot.runID && pipeline.liveRun?.complete == false)
    }

    @Test func aFailedCleanupLeavesTheRawWordsAndResetClearsTheRun() async throws {
        let pipeline = live(StubCleaner(slow: [0]), timeout: .milliseconds(30))
        var last: LiveDictationSnapshot?? = .none
        pipeline.onLiveChange = { last = .some($0) }
        await pipeline.receive(routeLine(0, "slow words that end a sentence."))
        try await until { pipeline.fallbacks == ["timeout"] }
        #expect(pipeline.liveRun?.snapshot.segments == [.init(id: 0, text: "slow words that end a sentence.", final: true)])
        await pipeline.reset()
        #expect(pipeline.liveRun == nil)
        #expect(last == .some(nil), "The link's run is removed")
    }



    @Test func sentencesAreCleanedAgainstTheTextBeforeTheRunNotTheFieldTheRunIsTyping() async throws {
        let cleaner = StubCleaner(slow: [0])
        let pipeline = live(cleaner)
        nonisolated(unsafe) var field = "Hi Anna,"
        pipeline.contextBefore = { field }
        await pipeline.receive(routeLine(0, "hello world"))
        field = "Hi Anna, hello world and then it" // the keyboard has typed the run's words into the field
        // The take's end closes the unit; a late segment is a unit of its own.
        await pipeline.finishTake()
        await pipeline.receive(routeLine(1, "second one"))
        // The late segment also reruns the short take's whole pass (a third call, sequence 2): wait for the unit's call
        // by sequence, never for an exact count, which the third call can overtake.
        try await until { cleaner.inputs.withLock { inputs in inputs.contains { $0.sequence == 1 } } }
        let inputs = cleaner.inputs.withLock { $0 }
        #expect(inputs.first { $0.sequence == 0 }?.dictation?.textBeforeCursor == "Hi Anna,")
        #expect(inputs.first { $0.sequence == 1 }?.dictation?.textBeforeCursor == "Hi Anna, hello world.", "A closed sentence is shown as finished")
    }

    @Test func aSentenceTheSegmenterCutShortIsCleanedOnceWhole() async throws {
        let cleaner = StubCleaner()
        let pipeline = live(cleaner)
        await pipeline.receive(routeLine(0, "we need the report", reason: "words"))
        await pipeline.receive(routeLine(1, "by next tuesday or else", reason: "duration"))
        #expect(cleaner.inputs.withLock { $0.count } == 0, "Nothing is cleaned until the sentence ends")
        await pipeline.receive(routeLine(2, "the client leaves", reason: "punctuation"))
        await pipeline.finishTake()
        #expect(pipeline.liveRun?.snapshot.segments.first?.cleaned == true)
        let inputs = cleaner.inputs.withLock { $0 }
        #expect(inputs.count == 1 && inputs[0].text == "we need the report by next tuesday or else the client leaves")
        #expect(pipeline.liveRun?.snapshot.segments.count == 1)
    }

    @Test func aSegmentAndACleanupThatArriveAfterTheTakesEndStayInTheSameRun() async throws {
        let cleaner = StubCleaner(slow: [1])
        let pipeline = live(cleaner, timeout: .seconds(5))
        pipeline.tailChanged("first sentence")
        await pipeline.receive(routeLine(0, "first sentence."))
        pipeline.tailChanged("last words")
        let runID = pipeline.liveRun?.runID
        // The stop is seen before the last segment's event reaches the sink; the head still shows its words.
        await pipeline.finishTake()
        #expect(pipeline.liveRun?.complete == true)
        await pipeline.receive(routeLine(1, "last words."))
        #expect(pipeline.liveRun?.runID == runID, "No second run for the straggler")
        #expect(pipeline.liveRun?.snapshot.segments.map(\.final) == [true, true])
        #expect(pipeline.liveRun?.snapshot.segments.last?.text == "last words.")
    }

    @Test func pauseFragmentsAreCleanedAsOneUnitAndAnAllFillerUnitIsDropped() async throws {
        let cleaner = UnitCleaner()
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        var diagnostics: [[String: Any]] = []
        pipeline.diagnostics = { event, fields in if event == "live2.cleanup" { diagnostics.append(fields) } }
        await pipeline.receive(routeLine(0, "Um."))
        await pipeline.receive(routeLine(1, "so, uh, the plan"))
        #expect(cleaner.inputs.withLock { $0.count } == 0, "A pause fragment is not cleaned alone")
        await pipeline.receive(routeLine(2, "is ready for the review."))
        await pipeline.receive(routeLine(3, "Yeah."))
        await pipeline.finishTake()
        let texts = cleaner.inputs.withLock { $0.map(\.text) }
        #expect(texts == ["Um. so, uh, the plan is ready for the review.", "Yeah.", "Um. so, uh, the plan is ready for the review. Yeah."],
                "The units, then the short take whole")
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.complete && snapshot.segments.map(\.text) == ["The plan is ready for the review.", "", "", ""])
        let allCleaned = snapshot.segments.allSatisfy { $0.cleaned }
        #expect(allCleaned)
        // `changed` says whether the cleaned unit differs from its raw words, held or not.
        let changedWhileHeld = diagnostics.allSatisfy { $0["changed"] as? Bool == true && $0["held"] as? Bool == true }
        #expect(diagnostics.count == 2 && changedWhileHeld)
        #expect(diagnostics.last?["dropped"] as? Bool == true && diagnostics.first?["segments"] as? Int == 3)
    }

    @Test func aShortTakeIsCleanedWholeAtTheStopSoACorrectionInALaterUnitReplacesWhatItCorrects() async throws {
        let cleaner = FnCleaner { input in
            input.text.contains("Wednesday") && input.text.contains("Tuesday") ? "We moved the review to Wednesday." : input.text
        }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        var ends: [[String: Any]] = []
        pipeline.diagnostics = { event, fields in if event == "live2.run.end" { ends.append(fields) } }
        await pipeline.receive(routeLine(0, "we moved the review to Tuesday."))
        await pipeline.receive(routeLine(1, "Uh,"))
        await pipeline.receive(routeLine(2, "no sorry Wednesday."))
        await pipeline.finishTake()
        let snapshot = try #require(pipeline.liveRun?.snapshot)
        #expect(snapshot.segments.map(\.text) == ["We moved the review to Wednesday.", "", ""])
        #expect(ends.first?["whole"] as? String == "landed" && ends.first?["stopMs"] is Int)
    }

    @Test func aSegmentThatArrivesWhileTheStopWaitsIsCleanedToo() async throws {
        let cleaner = SlowFirstCleaner()
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        await pipeline.receive(routeLine(0, "we moved the review to next week."))
        await pipeline.receive(routeLine(1, "and the budget"))
        let stop = Task { await pipeline.finishTake() }
        try await until { cleaner.inputs.withLock { $0.count } >= 2 }
        await pipeline.receive(routeLine(2, "Yeah."))
        await stop.value
        #expect(pipeline.liveRun?.snapshot.segments.last?.cleaned == true, "The late segment's unit is cleaned before the take ends")
    }

    @Test func theStopWaitsForTheFinalOfWordsStillSpokenAndCleansTheTakeWholeWithThem() async throws {
        let diag = Diag("stopWaits")
        let cleaner = FnCleaner { input in
            diag.log("cleaner.call text=\(input.text.debugDescription)")
            return input.text.replacingOccurrences(of: "we could we could", with: "we could").capitalized
        }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        pipeline.diagnostics = { event, fields in diag.log("event \(event) \(fields)") }
        diag.log("receive0.begin")
        await pipeline.receive(routeLine(0, "the draft is done and reviewed now."))
        diag.log("receive0.end")
        pipeline.tailChanged("we could we could")
        let stop = Task { diag.log("stop.begin"); await pipeline.finishTake(); diag.log("stop.end") }
        try await Task.sleep(for: .milliseconds(100))
        diag.log("sleep.end")
        await pipeline.receive(routeLine(1, "we could we could send it today"))
        diag.log("receive1.end")
        await stop.value
        diag.log("done texts=\(cleaner.inputs.withLock { $0.map(\.text) }) segments=\(pipeline.liveRun?.snapshot.segments.map(\.text) ?? [])")
        let texts = cleaner.inputs.withLock { $0.map(\.text) }
        #expect(texts.contains("the draft is done and reviewed now. we could we could send it today"), "The whole pass has the late final")
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["The Draft Is Done And Reviewed Now. We Could Send It Today", ""])
    }

    @Test func aStragglerAfterTheEndOfAShortTakeRunsTheWholePassAgain() async throws {
        let cleaner = FnCleaner { $0.text.replacingOccurrences(of: "we could we could", with: "we could").uppercased() }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        await pipeline.receive(routeLine(0, "the draft is done and reviewed now."))
        await pipeline.finishTake()
        #expect(pipeline.liveRun?.complete == true && pipeline.liveRun?.unitCount == 1)
        await pipeline.receive(routeLine(1, "we could we could send it today"))
        try await until { pipeline.liveRun?.snapshot.segments.first?.text == "THE DRAFT IS DONE AND REVIEWED NOW. WE COULD SEND IT TODAY" }
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["THE DRAFT IS DONE AND REVIEWED NOW. WE COULD SEND IT TODAY", ""])
    }

    /// UAT F3: a list dictated in one run, the user typing "\n- " between the items. The keyboard reports where each
    /// piece starts; cleanup takes each item alone (it never joins them into one sentence), and no whole pass runs.
    @Test func piecesTheUserSplitTheRunIntoAreCleanedApart() async throws {
        let cleaner = FnCleaner { $0.text.uppercased() }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        await pipeline.receive(routeLine(0, "buy some milk"))
        await pipeline.receive(routeLine(1, "call the plumber tomorrow"))
        let runID = try #require(pipeline.liveRun?.runID)
        await pipeline.livePieces(runID: runID, startingAt: [1])
        // The third item's words are typed on their own line while still being spoken.
        await pipeline.livePieces(runID: runID, startingAt: [1, 2])
        await pipeline.receive(routeLine(2, "water the plants"))
        await pipeline.finishTake()
        let texts = cleaner.inputs.withLock { $0.map(\.text) }
        #expect(texts.sorted() == ["buy some milk", "call the plumber tomorrow", "water the plants"])
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["BUY SOME MILK", "CALL THE PLUMBER TOMORROW", "WATER THE PLANTS"])
    }

    /// UAT F3 on the real path: the stop closed the last item's unit (it spans two items) before the keyboard's report
    /// of the new piece arrived. The pieces are cleaned again apart; the joined cleanup never lands.
    @Test(arguments: [false, true])
    func aSplitThatArrivesAfterItsUnitWasSentCleansThePiecesApart(joinedLandsFirst: Bool) async throws {
        // The joined unit's cleanup (the first call) takes 200 ms when the split is to arrive while it runs.
        let cleaner = FnCleaner(slowFirst: joinedLandsFirst ? 0 : 1) { input in
            let text = input.text.replacingOccurrences(of: "tomorrow water", with: "tomorrow, water")
            return text.prefix(1).uppercased() + text.dropFirst() + "."
        }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        var published: [LiveDictationSnapshot?] = []
        pipeline.onLiveChange = { published.append($0) }
        await pipeline.receive(routeLine(0, "call the plumber tomorrow"))
        await pipeline.receive(routeLine(1, "water the plants"))
        let runID = try #require(pipeline.liveRun?.runID)
        if joinedLandsFirst {
            await pipeline.finishTake()
            #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["Call the plumber tomorrow, water the plants.", ""])
            await pipeline.livePieces(runID: runID, startingAt: [1])
        } else {
            let stop = Task { await pipeline.finishTake() }
            try await until { cleaner.inputs.withLock { $0.count } >= 1 }
            await pipeline.livePieces(runID: runID, startingAt: [1])
            await stop.value
        }
        try await until { pipeline.liveRun?.snapshot.segments.map(\.text) == ["Call the plumber tomorrow.", "Water the plants."] }
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["Call the plumber tomorrow.", "Water the plants."])
        #expect(published.last??.segments.map(\.text) == ["Call the plumber tomorrow.", "Water the plants."])
        if !joinedLandsFirst {
            #expect(!published.contains { $0?.segments.first?.text.contains(", water") == true }, "The joined cleanup never shows")
        }
    }

    /// UAT F1 on the real path: the user stops, presses Enter and starts the next take at once. The next take is a run of
    /// its own: none of its words join the previous take's run while that one still ends (it waits for its cleanup).
    @Test func aTakeStartedWhileThePreviousOneEndsIsARunOfItsOwn() async throws {
        let diag = Diag("newTake")
        let cleaner = SlowFirstCleaner()
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        pipeline.diagnostics = { event, fields in diag.log("event \(event) \(fields)") }
        var published: [LiveDictationSnapshot?] = []
        pipeline.onLiveChange = { published.append($0); diag.log("live \($0.map { "\($0.runID.prefix(8)) complete=\($0.complete) \($0.segments.map(\.text))" } ?? "nil")") }
        pipeline.beginTake()
        pipeline.tailChanged("the meeting")
        await pipeline.receive(routeLine(0, "the meeting is at three"))
        let first = try #require(pipeline.liveRun?.runID)
        let stop = Task { diag.log("stop1.begin"); await pipeline.finishTake(); diag.log("stop1.end") }
        try await until { cleaner.inputs.withLock { $0.count } >= 1 }
        diag.log("cleaner.called")
        // The mic key again, while the stop still waits for the first take's cleanup: the next words are spoken.
        pipeline.beginTake()
        pipeline.tailChanged("bring")
        pipeline.tailChanged("bring the")
        await stop.value
        diag.log("stop1.awaited")
        pipeline.tailChanged("bring the laptop")
        await pipeline.receive(routeLine(1, "bring the laptop"))
        await pipeline.finishTake()
        diag.log("done inputs=\(cleaner.inputs.withLock { $0.map(\.text) })")
        let firstRun = published.compactMap { $0 }.filter { $0.runID == first }
        #expect(firstRun.allSatisfy { $0.segments.allSatisfy { !$0.text.lowercased().contains("bring") } }, "The first take holds only its words")
        #expect(firstRun.last?.complete == true && firstRun.last?.segments.map(\.text) == ["THE MEETING IS AT THREE"])
        let second = try #require(pipeline.liveRun)
        #expect(second.runID != first && second.complete)
        #expect(second.snapshot.segments.map(\.text) == ["BRING THE LAPTOP"])
        #expect(Set(published.compactMap { $0?.runID }).count == 2, "Two takes, two runs, no third")
    }

    /// A final right after a stop belongs to the next take once the mic key started it, not to the stopped take (the
    /// straggler grace is for the stopped take's own words).
    @Test func speechOfTheNextTakeNeverJoinsTheStoppedTakesRun() async throws {
        let pipeline = live()
        pipeline.beginTake()
        await pipeline.receive(routeLine(0, "the meeting is at three"))
        await pipeline.finishTake()
        let first = try #require(pipeline.liveRun)
        #expect(first.complete)
        pipeline.beginTake()
        await pipeline.receive(routeLine(1, "bring the laptop"))
        #expect(pipeline.liveRun?.runID != first.runID)
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["bring the laptop"])
    }

    /// The next take is stopped while its speech still waits for the previous take to end: it ends right after it.
    @Test func aStopOfTheNextTakeWhileItWaitsEndsItAfterThePreviousOne() async throws {
        let cleaner = SlowFirstCleaner()
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        pipeline.beginTake()
        await pipeline.receive(routeLine(0, "first take words"))
        let first = try #require(pipeline.liveRun?.runID)
        let stop = Task { await pipeline.finishTake() }
        try await until { cleaner.inputs.withLock { $0.count } >= 1 }
        pipeline.beginTake()
        pipeline.tailChanged("second")
        await pipeline.receive(routeLine(1, "second take"))
        await pipeline.finishTake()
        await stop.value
        try await until { pipeline.liveRun?.runID != first && pipeline.liveRun?.complete == true }
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == ["SECOND TAKE"])
    }

    @Test func anInstructionEndsAndSealsTheRun() async throws {
        let pipeline = live()
        var published: [LiveDictationSnapshot?] = []
        pipeline.onLiveChange = { published.append($0) }
        await pipeline.receive(routeLine(0, "first part of it."))
        await pipeline.receive(routeLine(1, "second part here."))
        await pipeline.finishLiveRun()
        let sealed = try #require(pipeline.liveRun?.snapshot)
        #expect(sealed.complete && sealed.segments.allSatisfy(\.cleaned), "The instruction reads the cleaned take")
        // A segment right after (within the straggler grace) never joins the sealed run or its whole-take pass.
        await pipeline.receive(routeLine(2, "after the instruction."))
        #expect(pipeline.liveRun?.runID != sealed.runID)
        #expect(!published.contains { $0?.runID == sealed.runID && $0 != sealed && $0?.version ?? 0 > sealed.version })
    }

    @Test func aLongTakeKeepsItsUnits() async throws {
        let cleaner = FnCleaner { $0.text.uppercased() }
        let pipeline = DictationPipeline(cleaner: cleaner, sendMode: { .live }, supportsLive: true, liveTimeout: .milliseconds(500))
        let sentence = Array(repeating: "word", count: 45).joined(separator: " ") + "."
        await pipeline.receive(routeLine(0, sentence))
        await pipeline.receive(routeLine(1, sentence))
        await pipeline.finishTake()
        #expect(cleaner.inputs.withLock { $0.count } == 2, "No whole call over \(DictationPipeline.wholeTakeWords) words")
        #expect(pipeline.liveRun?.snapshot.segments.map(\.text) == [sentence.uppercased(), sentence.uppercased()])
    }



    @Test func withoutLiveSupportTheSettingActsAsOnStop() async {
        let pipeline = live(supportsLive: false)
        #expect(pipeline.mode == .onStop)
        await pipeline.receive(routeLine(0, "held"))
        #expect(pipeline.liveRun == nil && pipeline.takeLines == ["held"])
    }
}

@MainActor @Test func bufferedSnapshotsVersionGrowthFailureAndRetractionUnderOneRun() {
    let pipeline = DictationPipeline(cleaner: StubCleaner(), sendMode: { .onStop })
    var delivery = DictationDelivery(lineID: "take", sequence: 0, raw: "raw words", text: "Clean", cleaned: true, final: false, isTake: true)
    let initial = pipeline.snapshot(for: delivery)
    #expect(initial.text == "Clean")
    #expect(initial.stopped == true)
    #expect(!initial.complete)
    #expect(pipeline.snapshot(for: delivery) == initial)
    delivery.text = "Clean words."
    let growth = pipeline.snapshot(for: delivery)
    #expect(growth.runID == initial.runID)
    #expect(growth.version == initial.version + 1)
    delivery.failed = true
    #expect(!pipeline.snapshot(for: delivery).complete)
    delivery.retracted = true; delivery.final = true
    let retraction = pipeline.snapshot(for: delivery)
    #expect(retraction.text.isEmpty)
    #expect(retraction.rawText == "raw words")
    #expect(retraction.complete)
    #expect(retraction.version > growth.version)
    let replacement = pipeline.snapshot(for: .init(lineID: "retry", sequence: 1, raw: "raw words", text: "raw words", cleaned: false, isTake: true))
    #expect(replacement.runID != retraction.runID)
    #expect(replacement.text == "raw words")
}

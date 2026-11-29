import Foundation
import Testing
@testable import LegatoKeyboardCore

@Suite struct ManualLiveRunTests {
    private let sentence = "we should ship it on friday after the review."

    @Test func anAutoRunClosesAUnitAtASentenceEnd() {
        var run = LiveDictationRun(staged: true)
        #expect(run.addFinal(key: 0, text: sentence) != nil)
    }

    @Test func aManualRunNeverClosesAUnitAtASentenceEnd() {
        var run = LiveDictationRun(staged: true, manual: true)
        #expect(run.addFinal(key: 0, text: sentence) == nil)
        #expect(run.addFinal(key: 1, text: "and then we celebrate with the whole team.") == nil)
        #expect(run.unitCount == 1)
    }

    @Test func aManualRunDoesNotCloseAtTheWordCap() {
        var run = LiveDictationRun(staged: true, manual: true)
        let words = Array(repeating: "word", count: LiveDictationRun.maxUnitWords + 5).joined(separator: " ")
        #expect(run.addFinal(key: 0, text: words) == nil)
    }

    @Test func flushTakesEverythingTheManualRunHolds() throws {
        var run = LiveDictationRun(staged: true, manual: true)
        run.addFinal(key: 0, text: sentence)
        run.addFinal(key: 1, text: "uh and the budget")
        let flushed = run.flush()
        let open = try #require(flushed)
        #expect(open.key == 1 && open.text == "we should ship it on friday after the review. uh and the budget")
        // Words after the send start the next unit.
        run.addFinal(key: 2, text: "next thing")
        #expect(run.unitCount == 2)
    }

    /// The local pilot's sections: a sent unit of several segments becomes units of whole segments, each typed as it lands.
    @Test func aSentUnitIsCutIntoSectionsOfWholeSegments() throws {
        var run = LiveDictationRun(staged: true, manual: true)
        run.addFinal(key: 0, text: sentence)
        run.addFinal(key: 1, text: "and then we celebrate with the whole team.")
        run.addFinal(key: 2, text: "bring snacks.")
        let flushed = run.flush()
        let open = try #require(flushed)
        #expect(run.unitFinals(key: open.key)?.count == 3)
        let cut = run.sectionUnit(key: open.key, cutBefore: [1])
        let parts = try #require(cut)
        #expect(parts.map(\.key) == [0, 2])
        #expect(parts.map(\.text) == [sentence, "and then we celebrate with the whole team. bring snacks."])
        #expect(run.unitCount == 2)
        let shown = run.setCleaned(key: 0, text: "We should ship it on Friday after the review.")
        #expect(shown)
        #expect(run.snapshot.segments.map(\.ready) == [true, false])
        // A unit already cut, cleaned or open stays as it is.
        let again = run.sectionUnit(key: 0, cutBefore: [1])
        #expect(again == nil)
    }

    /// A paused run (the mic key in manual mode) is told to the keyboard, and its pending words stay in the preview.
    @Test func aPausedRunIsPublishedAndItsWordsStayInThePreview() throws {
        var run = LiveDictationRun(staged: true, manual: true)
        run.addFinal(key: 0, text: sentence)
        #expect(run.snapshot.paused == nil)
        run.setPaused(true)
        let snapshot = run.snapshot
        #expect(snapshot.paused == true && !snapshot.complete)
        #expect(try JSONDecoder().decode(LiveDictationSnapshot.self, from: JSONEncoder().encode(snapshot)).paused == true)
        var take = StagedDictation()
        take.receive(snapshot)
        #expect(take.preview == sentence && !take.isFinished)
        run.setPaused(false)
        #expect(run.snapshot.paused == nil)
        run.setPaused(true)
        run.finish()
        #expect(run.snapshot.paused == nil, "A finished run is no longer paused")
    }
}

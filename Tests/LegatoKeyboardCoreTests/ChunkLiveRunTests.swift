import Testing
@testable import LegatoKeyboardCore

/// Chunk mode in the run: the open unit grows, shows a pass's cleaned text ahead, and gives settled sentences to the field.
struct ChunkLiveRunTests {
    @Test func aSettledSentenceBecomesAReadyUnitAndASegmentHoldingWordsOnBothSidesIsCut() throws {
        var run = LiveDictationRun(staged: true, chunked: true)
        let first = run.addFinal(key: 0, text: "i think we should")
        let second = run.addFinal(key: 1, text: "go home now. then we eat")
        #expect(first == nil && second == nil, "A chunk run never closes a unit by itself")
        let open = try #require(run.openWords)
        #expect(open.start == 0 && open.text == "i think we should go home now. then we eat")
        // A pass's cleaned text shows in place of the raw words it covered; words said since follow raw.
        run.addFinal(key: 2, text: "fish")
        let shown = run.setOpenPreview(start: 0, end: 10, text: "I think we should go home now. Then we eat.")
        #expect(shown)
        #expect(run.snapshot.segments.map(\.text) == ["I think we should go home now. Then we eat. fish"])
        // The first sentence (7 words) settles: the second segment is cut after "now."; its key stays with the later part.
        let settled = run.settleOpen(throughWord: 7, text: "I think we should go home now.")
        #expect(settled)
        let segments = run.snapshot.segments
        #expect(segments.map(\.text) == ["I think we should go home now.", "then we eat fish"])
        #expect(segments.map(\.ready) == [true, false] && segments.map(\.closed) == [true, false])
        #expect(segments.map(\.id) == [0, 2], "Ids stay in speaking order")
        #expect(run.openWords?.start == 7)
        #expect(run.wordStart(key: 1) == 7 && run.peekOpen()?.key == 2)
        #expect(run.wholeRaw.text == "i think we should go home now. then we eat fish", "No word is lost or doubled")
        // Words outside the open unit cannot settle.
        let atStart = run.settleOpen(throughWord: 7, text: "x"), atEnd = run.settleOpen(throughWord: 11, text: "x")
        #expect(!atStart && !atEnd)
        // The stop's flush closes the rest and drops the preview.
        let rest = run.flush()
        #expect(rest?.text == "then we eat fish")
    }
}

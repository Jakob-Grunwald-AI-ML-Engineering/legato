import Testing
@testable import LegatoKeyboardCore

/// Chunk mode in the run: the open unit grows and shows a pass's cleaned text ahead; only a flush closes it.
struct ChunkLiveRunTests {
    @Test func theOpenUnitShowsThePassAheadAndOnlyAFlushClosesIt() throws {
        var run = LiveDictationRun(staged: true, chunked: true)
        let first = run.addFinal(key: 0, text: "i think we should")
        let second = run.addFinal(key: 1, text: "go home now. then we eat")
        #expect(first == nil && second == nil, "A chunk run never closes a unit by itself")
        let open = try #require(run.openWords)
        #expect(open.start == 0 && open.text == "i think we should go home now. then we eat")
        // A pass's cleaned text shows in place of the raw words it covered; words said since follow raw.
        run.addFinal(key: 2, text: "fish")
        #expect(run.openShownText == nil)
        let shown = run.setOpenPreview(start: 0, end: 10, text: "I think we should go home now. Then we eat.")
        #expect(shown)
        #expect(run.openShownText == "I think we should go home now. Then we eat. fish")
        #expect(run.snapshot.segments.map(\.text) == ["I think we should go home now. Then we eat. fish"])
        #expect(run.snapshot.segments.map(\.ready) == [false] && run.snapshot.segments.map(\.closed) == [false])
        // The tap's flush closes the whole unit with its raw words and drops the preview; a draft keeps what it showed.
        let flushed = run.flush()
        let unit = try #require(flushed)
        #expect(unit.text == "i think we should go home now. then we eat fish" && run.openShownText == nil)
        let marked = run.markForPreview(key: unit.key, source: "I think we should go home now. Then we eat. fish")
        #expect(marked)
        #expect(run.snapshot.segments.first?.previewSource == "I think we should go home now. Then we eat. fish")
    }

    /// The keyboard counts a pass's rewrite of the open unit (its transition plays), not words joining it.
    @Test func theKeyboardCountsRewritesOfTheOpenUnitNotGrowth() {
        var run = LiveDictationRun(staged: true, chunked: true)
        var take = StagedDictation()
        run.addFinal(key: 0, text: "we leave at five")
        take.receive(run.snapshot)
        run.addFinal(key: 1, text: "bring the charts")
        take.receive(run.snapshot)
        #expect(take.openRewrites == 0, "Growth is not a rewrite")
        run.setOpenPreview(start: 0, end: 7, text: "We leave at five. Bring the charts.")
        take.receive(run.snapshot)
        #expect(take.openRewrites == 1)
        run.addFinal(key: 2, text: "please")
        take.receive(run.snapshot)
        #expect(take.openRewrites == 1, "Raw words after the pass are growth")
        run.setOpenPreview(start: 0, end: 8, text: "We leave at five. Bring the charts, please.")
        take.receive(run.snapshot)
        #expect(take.openRewrites == 2)
    }
}

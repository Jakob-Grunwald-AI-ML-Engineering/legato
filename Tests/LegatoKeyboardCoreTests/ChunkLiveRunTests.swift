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

    /// The words a pass cleans shimmer in the keyboard's preview: the shown words after the frozen ones, through the pass's end;
    /// words said since stay still. A flush drops the mark; a closed unit's mark shows the text it had and only the rest waits.
    @Test func theWordsBeingCleanedAreMarkedAndOnlyTheyWait() throws {
        var run = LiveDictationRun(staged: true, chunked: true)
        var take = StagedDictation()
        run.addFinal(key: 0, text: "we leave at five. bring the charts")
        run.setOpenPreview(start: 0, end: 7, text: "We leave at five. Bring the charts.")
        run.addFinal(key: 1, text: "please")
        // A pass over words 4..<8 runs ("We leave at five." is frozen); "now" comes after it started.
        run.setCleaning(start: 0, .init(skip: 4, end: 8))
        run.addFinal(key: 2, text: "now")
        var segment = try #require(run.snapshot.segments.first)
        let text = Array(segment.text)
        #expect(segment.text == "We leave at five. Bring the charts. please now")
        let marked = try #require(segment.cleaning)
        #expect(String(text[marked]) == "Bring the charts. please")
        take.receive(run.snapshot)
        #expect(take.previewLayout.waiting == [marked], "Only the words in the pass wait, on the open unit")
        #expect(take.previewLayout.kept == 0, "A clear still takes the whole open unit")
        // The row marks the same characters, with its start cut off too (`…`); a text that is not the layout's has no marks.
        let layout = take.previewLayout
        let cut = 9
        let tail = "…" + String(layout.text.dropFirst(cut))
        let marks = try #require(layout.dropping(cut).marks(for: tail))
        #expect(String(Array(tail).indices.filter { marks[$0] == .waiting }.map { Array(tail)[$0] }) == "Bring the charts. please")
        #expect(marks.first == .some(nil) && !marks.contains(.leaving))
        #expect(layout.marks(for: layout.text + " more") == nil)
        // The pass landed: nothing is marked.
        run.setCleaning(start: 0, nil)
        take.receive(run.snapshot)
        #expect(run.snapshot.segments.first?.cleaning == nil && take.previewLayout.waiting.isEmpty)
        // A tap closes the unit: the mark it sets keeps the shown text and only the unfrozen rest waits.
        run.setCleaning(start: 0, .init(skip: 4, end: 9))
        let shown = try #require(run.openShownText)
        let flushed = run.flush()
        let open = try #require(flushed)
        #expect(run.snapshot.segments.first?.cleaning == nil, "The flush dropped the open unit's mark")
        run.markForPreview(key: open.key, source: shown)
        run.setCleaning(start: 0, .init(skip: 4, end: 9, shown: shown))
        segment = try #require(run.snapshot.segments.first)
        #expect(segment.text == shown && segment.closed == true)
        take.receive(run.snapshot)
        let waiting = try #require(take.previewLayout.waiting.first)
        #expect(String(Array(take.previewLayout.text)[waiting]) == "Bring the charts. please now")
        // A tap the last pass covered: nothing waits.
        run.setCleaning(start: 0, .init(skip: 9, end: 9, shown: shown))
        take.receive(run.snapshot)
        #expect(take.previewLayout.waiting.isEmpty)
        // Ready: never marked.
        run.setCleaning(start: 0, .init(skip: 0, end: 9, shown: shown))
        run.setCleaned(key: open.key, text: "We leave at five. Bring the charts please now.")
        #expect(run.snapshot.segments.first?.cleaning == nil)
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

import Testing
@testable import LegatoAppServices

/// Chunk mode's rules: the window a pass cleans, how its sentences map to raw words, and when one is frozen.
struct LiveChunkingTests {
    @Test func cleanedSentencesMapToTheRawWordsTheyCameFromAndDroppedFillersOpenTheNextSentence() {
        let pass = LiveChunking.pass(start: 10, raw: "we went home um so then we ate", cleaned: "We went home. Then we ate.")
        #expect(pass.start == 10 && pass.end == 18)
        #expect(pass.sentences.map(\.text) == ["We went home.", "Then we ate."])
        #expect(pass.sentences.map(\.raw) == [10..<13, 13..<18])
        #expect(pass.sentences.map(\.ends) == [true, true])
        // A last sentence without a sentence end is still a sentence of the pass, not one that ends.
        let open = LiveChunking.pass(start: 0, raw: "ship it friday and then", cleaned: "Ship it Friday and then")
        #expect(open.sentences.map(\.ends) == [false])
        #expect(LiveChunking.pass(start: 0, raw: "um uh", cleaned: "").sentences.isEmpty)
    }

    /// The safety valve keeps a window within the cap by freezing the last pass's oldest sentences; the held sentence always
    /// stays as the overlap, and a short held sentence keeps the one before it too.
    @Test func theWindowStaysWithinTheCapAndKeepsTheHeldSentenceAndAShortOnesPredecessor() {
        #expect(LiveChunking.valve(unsent: [12], newWords: 10) == 0, "Within the cap nothing is frozen")
        #expect(LiveChunking.valve(unsent: [20, 15, 10], newWords: 10) == 1, "The oldest goes until the window fits")
        #expect(LiveChunking.valve(unsent: [20, 15, 10], newWords: 30) == 2)
        #expect(LiveChunking.valve(unsent: [20, 15], newWords: 30) == 1, "The held sentence stays even past the cap")
        #expect(LiveChunking.valve(unsent: [30, 3], newWords: 10) == 0, "A short held sentence keeps the one before it")
        #expect(LiveChunking.valve(unsent: [10, 30, 3], newWords: 10) == 1)
        #expect(LiveChunking.valve(unsent: [], newWords: 60) == 0)
    }

    /// A thinking pause splits a sentence: the first pass reads the half as a sentence, the next joins the halves, so nothing
    /// is frozen until a later pass confirms the whole sentence and something follows it.
    @Test func aSentenceSplitByAThinkingPauseIsMergedNotFrozen() {
        let first = LiveChunking.pass(start: 0, raw: "i think we should", cleaned: "I think we should.")
        #expect(LiveChunking.settled(previous: nil, latest: first) == 0, "Nothing is frozen from a first look")
        let second = LiveChunking.pass(start: 0, raw: "i think we should go to the harbour tomorrow. then we eat",
                                       cleaned: "I think we should go to the harbour tomorrow. Then we eat.")
        #expect(LiveChunking.settled(previous: first, latest: second) == 0, "The half sentence does not match the whole one")
        let third = LiveChunking.pass(start: 0, raw: "i think we should go to the harbour tomorrow. then we eat fish. and sleep",
                                      cleaned: "I think we should go to the harbour tomorrow. Then we eat fish. And sleep.")
        #expect(LiveChunking.settled(previous: second, latest: third) == 1, "Seen twice, ends there, followed: frozen")
        #expect(third.sentences[0].raw == 0..<9)
        // The last sentence is never frozen by a pass, even when it matches.
        let same = LiveChunking.pass(start: 0, raw: "we leave at five.", cleaned: "We leave at five.")
        #expect(LiveChunking.settled(previous: same, latest: same) == 0)
    }

    @Test func trivialDifferencesStillMatch() {
        #expect(LiveChunking.matches("We leave at five, ok.", "we leave at five ok."))
        #expect(LiveChunking.matches("We meet the crew at the harbour at 5.", "We meet the crew at the harbour at five."))
        #expect(!LiveChunking.matches("I think we should.", "I think we should go."))
        #expect(!LiveChunking.matches("Leave at 5.", "Leave at five."), "A short sentence needs the same words")
    }

    /// Freezing keeps every pass's window near the cap however long the dictation runs: a pass cleans only the words after the
    /// frozen sentences, and the preview (and the tap) still has every word, frozen text first.
    @Test func freezingKeepsTheWindowBoundedOverALongDictation() throws {
        var unit = LiveChunking.Unit(start: 0)
        let sentence = "we checked the sails and the lines before we left the harbour this morning."
        let perSentence = sentence.split(separator: " ").count
        var said = 0, windows: [Int] = []
        for _ in 0..<12 {
            said += perSentence
            guard unit.prepare(end: said) != nil else { continue }
            let start = unit.frozenEnd
            windows.append(said - start)
            let raw = Array(repeating: sentence, count: (said - start) / perSentence).joined(separator: " ")
            let cleaned = Array(repeating: "We checked the sails and the lines before we left the harbour this morning.",
                                count: (said - start) / perSentence).joined(separator: " ")
            #expect(unit.land(LiveChunking.pass(start: start, raw: raw, cleaned: cleaned)) != nil)
        }
        #expect(windows.count == 12)
        #expect(try #require(windows.max()) <= LiveChunking.capWords + perSentence, "Each window: about the cap, never the whole dictation")
        #expect(unit.frozenEnd > said / 2, "Most of the dictation is frozen")
        let shown = try #require(unit.shown)
        #expect(shown.end == said && shown.text.split(separator: " ").count == said, "The preview still has every word")
        #expect(unit.text(through: said) == shown.text, "The tap's text is the preview's, without another call")
        #expect(unit.text(through: said + 3) == nil, "Words no pass saw need one more clean")
    }

    /// A pass that failed (its raw words stand) shows, but nothing is frozen against it and the tap does not reuse it.
    @Test func aFailedPassFreezesNothing() {
        var unit = LiveChunking.Unit(start: 0)
        _ = unit.prepare(end: 8)
        unit.land(LiveChunking.pass(start: 0, raw: "we leave at five. bring the charts please", cleaned: "We leave at five. Bring the charts please."))
        _ = unit.prepare(end: 11)
        var failed = LiveChunking.pass(start: 0, raw: "we leave at five. bring the charts please and the fuel",
                                       cleaned: "we leave at five. bring the charts please and the fuel")
        failed.cleaned = false
        #expect(unit.land(failed) == 0 && unit.frozen.isEmpty)
        #expect(unit.land(LiveChunking.pass(start: 4, raw: "x", cleaned: "X.")) == nil, "A pass over other words is ignored")
        #expect(unit.text(through: 11) == nil)
    }
}

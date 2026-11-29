import Testing
@testable import LegatoAppServices

/// Chunk mode's rules: the window a pass cleans, how its sentences map to raw words, and when one is settled.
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

    /// The safety valve keeps a window within the cap by sending the last pass's oldest sentences; the held sentence always
    /// stays as the overlap, and a short held sentence keeps the one before it too.
    @Test func theWindowStaysWithinTheCapAndKeepsTheHeldSentenceAndAShortOnesPredecessor() {
        #expect(LiveChunking.valve(unsent: [12], newWords: 10) == 0, "Within the cap nothing is sent")
        #expect(LiveChunking.valve(unsent: [20, 15, 10], newWords: 10) == 1, "The oldest goes until the window fits")
        #expect(LiveChunking.valve(unsent: [20, 15, 10], newWords: 30) == 2)
        #expect(LiveChunking.valve(unsent: [20, 15], newWords: 30) == 1, "The held sentence stays even past the cap")
        #expect(LiveChunking.valve(unsent: [30, 3], newWords: 10) == 0, "A short held sentence keeps the one before it")
        #expect(LiveChunking.valve(unsent: [10, 30, 3], newWords: 10) == 1)
        #expect(LiveChunking.valve(unsent: [], newWords: 60) == 0)
    }

    /// A thinking pause splits a sentence: the first pass reads the half as a sentence, the next joins the halves, so nothing
    /// is sent until a later pass confirms the whole sentence and something follows it.
    @Test func aSentenceSplitByAThinkingPauseIsMergedNotSent() {
        let first = LiveChunking.pass(start: 0, raw: "i think we should", cleaned: "I think we should.")
        #expect(LiveChunking.settled(previous: nil, latest: first) == 0, "Nothing is sent from a first look")
        let second = LiveChunking.pass(start: 0, raw: "i think we should go to the harbour tomorrow. then we eat",
                                       cleaned: "I think we should go to the harbour tomorrow. Then we eat.")
        #expect(LiveChunking.settled(previous: first, latest: second) == 0, "The half sentence does not match the whole one")
        let third = LiveChunking.pass(start: 0, raw: "i think we should go to the harbour tomorrow. then we eat fish. and sleep",
                                      cleaned: "I think we should go to the harbour tomorrow. Then we eat fish. And sleep.")
        #expect(LiveChunking.settled(previous: second, latest: third) == 1, "Seen twice, ends there, followed: sent")
        #expect(third.sentences[0].raw == 0..<9)
        // The last sentence is never sent by a pass, even when it matches.
        let same = LiveChunking.pass(start: 0, raw: "we leave at five.", cleaned: "We leave at five.")
        #expect(LiveChunking.settled(previous: same, latest: same) == 0)
    }

    @Test func trivialDifferencesStillMatch() {
        #expect(LiveChunking.matches("We leave at five, ok.", "we leave at five ok."))
        #expect(LiveChunking.matches("We meet the crew at the harbour at 5.", "We meet the crew at the harbour at five."))
        #expect(!LiveChunking.matches("I think we should.", "I think we should go."))
        #expect(!LiveChunking.matches("Leave at 5.", "Leave at five."), "A short sentence needs the same words")
    }
}

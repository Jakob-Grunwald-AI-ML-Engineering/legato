import Foundation
import Synchronization
import Testing
@testable import LegatoAgent

private func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

@Test func sectionsGroupWholeSentencesUpToTwentyFiveWords() {
    let text = "We met at the harbour today. The boat looks fine. The engine needs a new impeller before we leave next week. "
        + "Can you order one from the chandlery? Thanks a lot."
    let sections = DictationSections.split(text)
    #expect(sections.map(\.text) == [
        "We met at the harbour today. The boat looks fine. The engine needs a new impeller before we leave next week.",
        "Can you order one from the chandlery? Thanks a lot.",
    ])
    #expect(sections.allSatisfy { words($0.text) <= DictationSections.longSentenceWords })
    #expect(sections.map { $0.separator + $0.text }.joined() == text)
}

@Test func aLongUnpunctuatedTextIsCutAtClauseBoundaries() {
    let text = (0..<6).map { _ in "wir haben heute den motor geprüft und er läuft gut aber der filter ist alt" }.joined(separator: " ")
    let sections = DictationSections.split(text)
    #expect(sections.count >= 3)
    #expect(sections.allSatisfy { words($0.text) <= DictationSections.maxWords && words($0.text) >= 8 })
    #expect(sections.dropFirst().allSatisfy { ["und", "aber", "wir"].contains($0.text.split(separator: " ").first.map(String.init) ?? "") })
    #expect(sections.map { $0.separator + $0.text }.joined() == text)
}

@Test func aCorrectionStaysWithTheSentenceItCorrects() {
    let text = "Let's move the meeting with the harbour master and the two surveyors from the yard on the north pier to Monday afternoon next week. "
        + "No wait, I mean Tuesday."
    #expect(DictationSections.split(text).count == 1)
}

@Test func anOrdinalBeforeAMonthIsNoSentenceEnd() {
    let text = "Wir treffen uns am 15. November in Kiel. Bring bitte die Karten mit."
    #expect(DictationSections.endsSentence(DictationSections.words(text), at: 4) == false)
    #expect(DictationSections.split(text).count == 1)
}

@Test func aFailedSectionStandsRawAndTheOthersKeepTheirCleanup() async {
    let sections = [DictationSections.Section(text: "first part here", separator: ""),
                    DictationSections.Section(text: "second part here", separator: " "),
                    DictationSections.Section(text: "third part here", separator: " ")]
    let landed = LockedOrder()
    let pieces = await DictationSections.clean(sections, clean: { index, text, _ in
        if index == 1 { throw CancellationError() }
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }, landed: { landed.add($0.index) })
    #expect(pieces.map(\.fallback) == [nil, "failed", nil])
    #expect(DictationSections.join(pieces) == "First part here. second part here Third part here.")
    #expect(landed.values == [0, 1, 2])
}

@Test func aClauseCutBeforeAConjunctionJoinsBackIntoOneSentence() {
    func piece(_ index: Int, _ text: String, continues: Bool) -> DictationSections.Piece {
        .init(index: index, section: .init(text: "raw", separator: " ", continues: continues), text: text, fallback: nil, milliseconds: 0)
    }
    var joiner = DictationSections.Joiner()
    let deltas = [joiner.append(piece(0, "Wir haben den Motor geprüft.", continues: false)),
                  joiner.append(piece(1, "Und er läuft gut.", continues: true)),
                  joiner.append(piece(2, "Aber der Filter ist alt.", continues: true)),
                  joiner.append(piece(3, "Morgen fahren wir los.", continues: false)), joiner.finish()]
    #expect(deltas.joined() == "Wir haben den Motor geprüft und er läuft gut, aber der Filter ist alt. Morgen fahren wir los.")
    #expect(joiner.text == deltas.joined())
}

private final class LockedOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    func add(_ value: Int) { lock.withLock { items.append(value) } }
    var values: [Int] { lock.withLock { items } }
}

/// With a context each section reads the take's earlier text: the caller's previous lines, then the sections before it as
/// they stand, at most `contextSentences` sentences as previous lines and `contextCharacters` of text before it, through the
/// same compact line prompt Claude's request is built from.
@Test func sectionsChainTheirContextWithinItsCaps() async throws {
    let sections = DictationSections.split("we leave at five. bring the charts and the fuel and the water and the food for two days please. then we sail along the coast past the old lighthouse.")
    #expect(sections.count == 2)
    let long = String(repeating: "Dear Anna, here is the plan. ", count: 10)
    let seen = Mutex<[DictationSections.Context?]>([])
    let pieces = await DictationSections.clean(sections, context: .init(previous: ["Hi.", "Thanks for the call."], before: long)) { _, text, context in
        seen.withLock { $0.append(context) }
        return text.prefix(1).uppercased() + text.dropFirst()
    }
    #expect(pieces.allSatisfy { $0.fallback == nil })
    let contexts = seen.withLock { $0 }.compactMap { $0 }
    #expect(contexts.count == 2)
    #expect(contexts[0].previousLines == ["Hi.", "Thanks for the call."])
    #expect(contexts[1].previousLines == ["We leave at five.", "bring the charts and the fuel and the water and the food for two days please."])
    #expect(contexts.allSatisfy { $0.textBeforeCursor.count <= DictationSections.contextCharacters })
    #expect(contexts[1].textBeforeCursor.hasSuffix("for two days please."))
    let input = DictationSections.lineInput(sections[1].text, vocabulary: [], context: contexts[1])
    let prompt = try DictationCleanupPrompt.line(input, context: .init(vocabulary: []), variant: .compact)
    #expect(prompt.user.contains(#""previousLines":["We leave at five.","#) && prompt.user.contains(#""textBeforeCursor":"#))
    let plain = try DictationCleanupPrompt.line(DictationSections.lineInput("we leave", vocabulary: []), context: .init(vocabulary: []),
                                                variant: .compact)
    #expect(plain.user == #"{"previousLines":[],"sentenceID":"line","sequence":0,"text":"we leave","textBeforeCursor":"","vocabulary":[]}"#,
            "No context: the request as trained")
}

/// A result that writes the context back is rejected and the section stands raw.
@Test func aSectionThatEchoesItsContextStandsRaw() async {
    let sections = [DictationSections.Section(text: "and then we sail", separator: "")]
    let pieces = await DictationSections.clean(sections, context: .init(previous: ["We leave at five."])) { _, _, _ in
        "We leave at five. And then we sail."
    }
    #expect(pieces.map(\.fallback) == ["rejected"] && pieces.first?.text == "and then we sail")
    #expect(!DictationCleanupGuard.echoes(raw: "we leave at five then", cleaned: "We leave at five, then.", context: ["We leave at five."]),
            "Words the speaker said again are no echo")
    #expect(DictationCleanupGuard.echoes(raw: "and anchor", cleaned: "Here is the plan. And anchor.", context: ["Here is the plan."]))
}

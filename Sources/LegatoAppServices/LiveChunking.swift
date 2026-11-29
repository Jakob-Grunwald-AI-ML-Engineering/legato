import Foundation
import LegatoAgent
import LegatoKeyboardCore
import LegatoVocabulary

/// The rules of chunk mode ("Send to field: Automatically, a sentence behind"; `DictationSendSetting.LiveSend.sentence`).
///
/// At each admitted pause a *pass* cleans the words of the run not in the field yet, from their raw words: the sentences the
/// last pass held back plus what was said since. Its cleaned text is split into sentences, each mapped back to the raw words
/// it came from (`WordAlignment`). A sentence goes to the field only once a later pass has seen it again and it still ends
/// there as a sentence, with something after it (`settled`): the field runs one sentence behind the speaker, and a thinking
/// pause mid-sentence never sends half a sentence (the next pass joins the halves). What is in the field is frozen; every
/// position here counts the run's raw words (whitespace-separated words of its finals, in speaking order).
public enum LiveChunking {
    /// A pass cleans at most about this many raw words: about 1.5 s for the local model on the phone CPU (measured
    /// 2026-11-29 for 25-word sections; an estimate for 40).
    public static let capWords = 40
    /// A held sentence shorter than this keeps the unsent sentence before it in the window: it is likely a fragment.
    public static let shortSentenceWords = 6

    /// A sentence of a pass's cleaned text and the raw words it came from.
    public struct Sentence: Sendable, Equatable {
        public var text: String
        public var raw: Range<Int>
        /// It ends with a sentence end (`.`, `!`, `?`, `…`); a pass's last sentence may not.
        public var ends: Bool
        public var words: Int { raw.count }
        public init(text: String, raw: Range<Int>, ends: Bool) { self.text = text; self.raw = raw; self.ends = ends }
    }

    /// A pass over the raw words `start..<end`, as cleaned sentences that tile them in order.
    public struct Pass: Sendable, Equatable {
        public var start: Int
        public var end: Int
        public var sentences: [Sentence]
        /// The cleanup landed; false: it failed and the sentences are the raw words (still a valid text to send).
        public var cleaned = true
        public init(start: Int, end: Int, sentences: [Sentence]) { self.start = start; self.end = end; self.sentences = sentences }

        /// The cleaned text of its sentences, joined.
        public var text: String { LiveSegment.joined(sentences.map(\.text)) }

        /// The pass without its first `count` sentences (they went to the field).
        public func dropping(_ count: Int) -> Pass {
            guard count > 0 else { return self }
            var rest = self
            rest.sentences = Array(sentences.dropFirst(count))
            rest.start = rest.sentences.first?.raw.lowerBound ?? end
            return rest
        }
    }

    /// The pass that cleaned the raw words starting at word `start` (`raw`) to `cleaned`. Each cleaned sentence takes the raw
    /// words up to the last one it shares with them; raw words no cleaned word shares (fillers dropped between sentences) open
    /// the next sentence, and the last sentence takes the rest. A sentence that shares no word joins the next one.
    public static func pass(start: Int, raw: String, cleaned: String) -> Pass {
        let rawCount = raw.split(whereSeparator: \.isWhitespace).count
        let end = start + rawCount
        let pieces = words(cleaned)
        let ranges = DictationSections.sentenceWords(cleaned)
        guard !ranges.isEmpty else { return Pass(start: start, end: end, sentences: []) }
        var rawFor: [Int: Int] = [:]
        for pair in WordAlignment.matchedWords(from: raw, to: cleaned) { rawFor[pair.cleaned] = pair.raw }
        var sentences: [Sentence] = []
        var rawStart = 0
        var cleanedStart = ranges[0].lowerBound
        for (index, range) in ranges.enumerated() {
            let last = index == ranges.count - 1
            var rawEnd = rawCount
            if !last {
                guard let shared = range.compactMap({ rawFor[$0] }).max(), shared + 1 > rawStart, shared + 1 < rawCount else { continue }
                rawEnd = shared + 1
            }
            let text = String(cleaned[pieces[cleanedStart].lowerBound..<pieces[range.upperBound - 1].upperBound])
            sentences.append(Sentence(text: text, raw: (start + rawStart)..<(start + rawEnd),
                                      ends: DictationSections.endsWithSentenceEnd(text)))
            rawStart = rawEnd
            if !last { cleanedStart = range.upperBound }
        }
        return Pass(start: start, end: end, sentences: sentences)
    }

    /// How many leading sentences of `latest` go to the field: each was in `previous` too, starting at the same raw word, both
    /// versions end as sentences and match (`matches`), and something follows it in `latest`. The first sentence that fails
    /// stops the count, so the field never skips one.
    public static func settled(previous: Pass?, latest: Pass) -> Int {
        guard let previous else { return 0 }
        var count = 0
        for (index, sentence) in latest.sentences.enumerated() {
            guard index < latest.sentences.count - 1, sentence.ends,
                  let seen = previous.sentences.first(where: { $0.raw.lowerBound == sentence.raw.lowerBound }), seen.ends,
                  matches(seen.text, sentence.text) else { break }
            count += 1
        }
        return count
    }

    /// The same sentence give or take trivial differences: the same words, case and punctuation aside, or, for a sentence
    /// of `shortSentenceWords` words or more, one word swapped for another ("5" / "five").
    public static func matches(_ a: String, _ b: String) -> Bool {
        let x = folded(a), y = folded(b)
        if x == y { return true }
        guard x.count == y.count, x.count >= shortSentenceWords else { return false }
        return zip(x, y).filter { $0 != $1 }.count <= 1
    }

    /// The safety valve: how many of the last pass's unsent sentences (`unsent`: their raw word counts, oldest first) go to
    /// the field before the next pass, unverified, so the window (them plus `newWords`) stays within `capWords`. The oldest
    /// go first. The held sentence (the last) always stays in the window as its overlap, and so does the one before it when
    /// the held one is shorter than `shortSentenceWords`; a window holding only those may exceed the cap.
    public static func valve(unsent: [Int], newWords: Int) -> Int {
        guard let held = unsent.last else { return 0 }
        let keep = unsent.count >= 2 && held < shortSentenceWords ? 2 : 1
        var words = unsent.reduce(0, +) + newWords, send = 0
        while words > capWords, unsent.count - send > keep {
            words -= unsent[send]
            send += 1
        }
        return send
    }

    private static func folded(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { String($0.lowercased().filter { $0.isLetter || $0.isNumber }) }.filter { !$0.isEmpty }
    }

    private static func words(_ text: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else { index = text.index(after: index); continue }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            result.append(start..<index)
        }
        return result
    }
}

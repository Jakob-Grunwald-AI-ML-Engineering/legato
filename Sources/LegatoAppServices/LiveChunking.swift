import Foundation
import LegatoAgent
import LegatoKeyboardCore
import LegatoVocabulary

/// The rules of chunk mode ("Clean as I speak, send when I tap"; `DictationSendSetting.LiveSend.sentence`).
///
/// At each admitted pause a *pass* cleans the open unit's words that are not frozen yet, from their raw words: the sentences the
/// last pass held back plus what was said since. Its cleaned text is split into sentences, each mapped back to the raw words it
/// came from (`WordAlignment`), and the preview shows it. A sentence is frozen once a later pass has seen it again and it still
/// ends there as a sentence, with something after it (`settled`): no later pass cleans it again, so a pass's window stays near
/// `capWords`, and a thinking pause mid-sentence never freezes half a sentence (the next pass joins the halves). Nothing goes to
/// the field until the person taps; the tap cleans the whole unit once more from its raw words (a final whole pass) into one
/// piece, and the stop takes the frozen sentences and a final clean of the rest. Every position
/// here counts the run's raw words (whitespace-separated words of its finals, in speaking order).
public enum LiveChunking {
    /// A pass cleans at most about this many raw words: about 1.5 s for the local model on the phone CPU (measured
    /// 2026-11-29 for 25-word sections; an estimate for 40).
    public static let capWords = 40
    /// A held sentence shorter than this keeps the unsent sentence before it in the window: it is likely a fragment.
    public static let shortSentenceWords = 6

    // When a pass starts while the person speaks: two signals together, or one of two fallbacks. All three values are guesses,
    // to be tuned on the phone (`live2.chunk.trigger` logs which signals combined).
    /// The normal rule: at least this many new final words since the last pass's end, and an admitted endpoint or a sentence end.
    public static let minWords = 8
    /// Long run-on speech: this many new final words start a pass on their own.
    public static let maxWords = 20
    /// A long pause: this long after the last word heard or admitted endpoint, a pass cleans any new final words, even fewer
    /// than `minWords`.
    public static let longPause = Duration.seconds(2)

    /// A signal that took part in starting a pass.
    public enum Signal: String, Sendable { case endpoint, sentence, words, longPause }

    /// What started a pass: the signals that combined, in this order.
    public struct Trigger: Sendable, Equatable {
        public var signals: [Signal]
        public init(_ signals: [Signal]) { self.signals = signals }
        /// For the log: the signals joined by `+` (`words+endpoint`).
        public var reason: String { signals.map(\.rawValue).joined(separator: "+") }
    }

    /// Whether the new final words start a pass: `text` is the open unit's raw words (finals only, starting at run word
    /// `start`), `since` the run word where the last pass (running or landed) ended. `endpoint`: an admitted pause came now;
    /// `longPause`: `longPause` passed since the last word or endpoint. Nil when no rule holds (or nothing is new).
    public static func trigger(text: String, start: Int, since: Int, endpoint: Bool = false, longPause: Bool = false) -> Trigger? {
        let new = words(from: max(0, since - start), of: text)
        let count = new.split(whereSeparator: \.isWhitespace).count
        guard count > 0 else { return nil }
        let sentence = DictationSections.endsWithSentenceEnd(new) || DictationSections.sentenceWords(new).count > 1
        var signals: [Signal] = []
        if endpoint { signals.append(.endpoint) }
        if sentence { signals.append(.sentence) }
        if count >= minWords { signals.append(.words) }
        if longPause { return Trigger(signals + [.longPause]) }
        if count >= maxWords { return Trigger(signals) }
        return count >= minWords && (endpoint || sentence) ? Trigger(signals) : nil
    }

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

        /// The pass without its first `count` sentences (they were frozen).
        public func dropping(_ count: Int) -> Pass {
            guard count > 0 else { return self }
            var rest = self
            rest.sentences = Array(sentences.dropFirst(count))
            rest.start = rest.sentences.first?.raw.lowerBound ?? end
            return rest
        }
    }

    /// The chunk state of one open unit, whose raw words start at `start`: the frozen sentences, then the last pass over the
    /// raw words after them. The preview shows both; the stop sends both, with the words no pass saw cleaned once more.
    public struct Unit: Sendable, Equatable {
        public let start: Int
        public private(set) var frozen: [Sentence] = []
        /// The last pass that landed, without its frozen sentences: it starts at `frozenEnd`.
        public private(set) var last: Pass?
        public init(start: Int) { self.start = start }

        /// Where the words a pass cleans start: after the frozen sentences.
        public var frozenEnd: Int { frozen.last?.raw.upperBound ?? start }
        public var frozenText: String { LiveSegment.joined(frozen.map(\.text)) }

        /// Before a pass over the raw words up to `end`: the valve freezes the last pass's oldest sentences so the window
        /// (`frozenEnd..<end`) stays within `capWords`. Returns how many froze, or nil when nothing was said since the last pass.
        public mutating func prepare(end: Int) -> Int? {
            guard let last else { return end > frozenEnd ? 0 : nil }
            guard last.end < end else { return nil }
            let count = LiveChunking.valve(unsent: last.sentences.map(\.words), newWords: end - last.end)
            frozen += last.sentences.prefix(count)
            self.last = last.dropping(count)
            return count
        }

        /// A pass over `frozenEnd..<pass.end` landed: the sentences it settled against the last pass are frozen (only between
        /// two passes that both cleaned) and it becomes the last pass. Returns how many froze; a pass over other words is ignored
        /// (nil).
        @discardableResult
        public mutating func land(_ pass: Pass) -> Int? {
            guard pass.start == frozenEnd else { return nil }
            let previous = last.flatMap { $0.start == pass.start && $0.cleaned && pass.cleaned ? $0 : nil }
            let count = LiveChunking.settled(previous: previous, latest: pass)
            frozen += pass.sentences.prefix(count)
            last = pass.dropping(count)
            return count
        }

        /// What the preview shows in place of the raw words `start..<end`: the frozen sentences and the last pass. Nil before any.
        public var shown: (end: Int, text: String)? {
            let end = last?.end ?? frozenEnd
            guard end > start else { return nil }
            return (end, LiveSegment.joined([frozenText, last?.text ?? ""]))
        }

        /// The cleaned text of the raw words `start..<end` when the frozen sentences and a cleaned last pass cover them exactly.
        public func text(through end: Int) -> String? {
            if end == frozenEnd, !frozen.isEmpty { return frozenText }
            guard let last, last.cleaned, last.start == frozenEnd, last.end == end else { return nil }
            return LiveSegment.joined([frozenText, last.text])
        }
    }

    /// `text`'s whitespace-separated words from word `count` on, joined by single spaces.
    public static func words(from count: Int, of text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).dropFirst(count).joined(separator: " ")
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

    /// How many leading sentences of `latest` are frozen: each was in `previous` too, starting at the same raw word, both
    /// versions end as sentences and match (`matches`), and something follows it in `latest`. The first sentence that fails
    /// stops the count, so the frozen text never skips one.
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

    /// The safety valve: how many of the last pass's unfrozen sentences (`unsent`: their raw word counts, oldest first) are
    /// frozen before the next pass, unconfirmed, so the window (them plus `newWords`) stays within `capWords`. The oldest
    /// go first; nothing is sent. The held sentence (the last) always stays in the window as its overlap, and so does the one before it when
    /// the held one is shorter than `shortSentenceWords`; a window holding only those may exceed the cap.
    public static func valve(unsent: [Int], newWords: Int) -> Int {
        guard let held = unsent.last else { return 0 }
        let keep = unsent.count >= 2 && held < shortSentenceWords ? 2 : 1
        var words = unsent.reduce(0, +) + newWords, freeze = 0
        while words > capWords, unsent.count - freeze > keep {
            words -= unsent[freeze]
            freeze += 1
        }
        return freeze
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

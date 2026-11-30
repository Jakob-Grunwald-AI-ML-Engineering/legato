import Foundation

/// Dictated text in sections a small local model cleans one by one with the compact line prompt, exactly as it was
/// trained (`scripts/dev/cleanup-train`: lines of at most 25 words, no previous lines, no text before the cursor, no
/// recent takes), or with a short continuous context (`Context`, not trained for yet). A section is a whole sentence or a
/// few sentences up to `maxWords`; a sentence is cut only when it
/// alone is longer than `longSentenceWords`, and then at a clause boundary. Used by the iPhone's Debug-only local
/// cleanup pilot and by the cleanup eval's `--sections` arm; Claude's path never sections.
public enum DictationSections {
    /// Words a section holds at most when it is made of several sentences (the training's line limit).
    public static let maxWords = 25
    /// A single sentence up to this many words stays whole; a longer one is cut at clause boundaries into pieces of
    /// about `maxWords` words.
    public static let longSentenceWords = 40
    /// A clause piece is never shorter than this, so a cut does not leave a stub.
    static let minPieceWords = 8

    public struct Section: Sendable, Equatable {
        /// The section's raw words.
        public var text: String
        /// The whitespace that stood before it in the input ("" for the first).
        public var separator: String
        /// It starts inside a sentence (a clause cut): the joint with the piece before may need its full stop back.
        public var continues: Bool
        public init(text: String, separator: String, continues: Bool = false) {
            self.text = text; self.separator = separator; self.continues = continues
        }
    }

    // MARK: Splitting

    public static func split(_ text: String) -> [Section] {
        let words = Self.words(text)
        guard !words.isEmpty else { return [] }
        // Sentences as word ranges; an over-long one becomes clause pieces.
        var units: [Range<Int>] = []
        var continuing = Set<Int>()
        var start = 0
        for i in words.indices where endsSentence(words, at: i) || i == words.count - 1 {
            let sentence = start..<(i + 1)
            if sentence.count > longSentenceWords {
                let pieces = clauses(words, sentence)
                continuing.formUnion(pieces.dropFirst().map(\.lowerBound))
                units += pieces
            } else { units.append(sentence) }
            start = i + 1
        }
        // Greedy grouping: sentences join while the section stays within `maxWords`. A sentence that corrects the one
        // before ("No wait, Tuesday.") and a stub of a few words join their neighbour up to `longSentenceWords`.
        var groups: [Range<Int>] = []
        for unit in units {
            guard let last = groups.last else { groups.append(unit); continue }
            let combined = last.count + unit.count
            let joins = combined <= maxWords
                || (combined <= longSentenceWords && (startsCorrection(words, at: unit.lowerBound) || last.count < 4 || unit.count < 4))
            if joins { groups[groups.count - 1] = last.lowerBound..<unit.upperBound } else { groups.append(unit) }
        }
        return groups.enumerated().map { index, group in
            let first = words[group.lowerBound], last = words[group.upperBound - 1]
            let separator = index == 0 ? "" : String(text[words[group.lowerBound - 1].range.upperBound..<first.range.lowerBound])
            return Section(text: String(text[first.range.lowerBound..<last.range.upperBound]), separator: separator,
                           continues: continuing.contains(group.lowerBound))
        }
    }

    /// The text's sentences as ranges of its whitespace-separated words, in order: each ends at a sentence end
    /// (`endsSentence`) or at the text's last word. Live chunk mode splits a cleaned pass with it.
    public static func sentenceWords(_ text: String) -> [Range<Int>] {
        let words = Self.words(text)
        var ranges: [Range<Int>] = []
        var start = 0
        for i in words.indices where endsSentence(words, at: i) || i == words.count - 1 {
            ranges.append(start..<(i + 1))
            start = i + 1
        }
        return ranges
    }

    /// Whether the text's last word ends a sentence (`endsSentence`).
    public static func endsWithSentenceEnd(_ text: String) -> Bool {
        let words = Self.words(text)
        return !words.isEmpty && endsSentence(words, at: words.count - 1)
    }

    struct Word { let range: Range<String.Index>; let text: Substring }
    static func words(_ text: String) -> [Word] {
        var result: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard !text[index].isWhitespace else { index = text.index(after: index); continue }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            result.append(Word(range: start..<index, text: text[start..<index]))
        }
        return result
    }

    /// Lowercased letters and digits of a word ("Tuesday." -> "tuesday").
    static func bare(_ word: Substring) -> String { String(word.lowercased().filter { $0.isLetter || $0.isNumber }) }

    private static let closers: Set<Character> = ["\"", "'", "”", "’", "»", "«", ")", "]"]
    private static let abbreviations: Set<String> = [
        "z.b.", "d.h.", "u.a.", "bzw.", "ca.", "dr.", "mr.", "mrs.", "ms.", "prof.", "nr.", "st.", "usw.", "etc.", "e.g.", "i.e.",
        "vs.", "inkl.", "evtl.", "ggf.", "vgl.", "sog.", "z.", "b.", "u.", "a.", "d.", "h.", "jr.", "sr.", "no.",
    ]
    private static let months: Set<String> = [
        "januar", "jänner", "februar", "märz", "april", "mai", "juni", "juli", "august", "september", "oktober", "november",
        "dezember", "jan", "feb", "mär", "apr", "jun", "jul", "aug", "sep", "sept", "okt", "nov", "dez",
    ]

    /// Whether the sentence ends with word `i`: a final `.`, `!`, `?` or `…` (closing quotes and brackets after it allowed),
    /// not an abbreviation and not a German ordinal before a month ("15. November").
    static func endsSentence(_ words: [Word], at i: Int) -> Bool {
        var word = words[i].text
        while let last = word.last, closers.contains(last) { word = word.dropLast() }
        guard let mark = word.last, ".!?…".contains(mark) else { return false }
        guard mark == "." else { return true }
        if abbreviations.contains(word.lowercased()) { return false }
        let stem = word.dropLast()
        if !stem.isEmpty, stem.allSatisfy(\.isNumber), i + 1 < words.count, months.contains(bare(words[i + 1].text)) { return false }
        return true
    }

    /// Words that open a correction of what came just before: such a sentence or clause stays with it.
    private static let correctionCues: Set<String> = [
        "no", "nope", "sorry", "wait", "actually", "rather", "correction", "scratch", "nein", "nee", "moment", "korrektur",
        "quatsch", "beziehungsweise", "bzw", "pardon",
    ]
    private static let correctionPairs: Set<String> = ["i mean", "ich meine", "ich mein", "oder besser", "or rather", "das heißt"]
    private static let leadingFillers: Set<String> = ["uh", "uhm", "um", "umm", "äh", "ähm", "öh", "oh", "eh", "ah", "also", "oh"]
    static func startsCorrection(_ words: [Word], at start: Int) -> Bool {
        var i = start
        while i < words.count, leadingFillers.contains(bare(words[i].text)) { i += 1 }
        guard i < words.count else { return false }
        let first = bare(words[i].text)
        if correctionCues.contains(first) { return true }
        return i + 1 < words.count && correctionPairs.contains(first + " " + bare(words[i + 1].text))
    }

    /// Words a clause may start with: a cut goes before them when no punctuation offers one.
    private static let clauseStarts: Set<String> = [
        "und", "aber", "oder", "denn", "weil", "dass", "daß", "wenn", "als", "ob", "sondern", "damit", "obwohl", "während",
        "nachdem", "bevor", "deshalb", "deswegen", "allerdings", "außerdem", "trotzdem", "dann", "danach", "jedoch",
        "and", "but", "or", "because", "so", "then", "which", "while", "although", "though", "when", "after", "before",
        "since", "however", "also", "unless", "whereas",
    ]

    /// Subject pronouns that likely open a clause in unpunctuated speech: a cut before one beats a cut mid-phrase.
    private static let subjects: Set<String> = ["ich", "wir", "du", "man", "i", "we", "you", "they", "he", "she"]

    /// An over-long sentence in pieces of about `maxWords` words, cut after a comma, semicolon, colon or dash where one
    /// is near, else before a conjunction, else before a subject pronoun, else at the word count. Never before a correction ("…um drei, nein, um vier").
    static func clauses(_ words: [Word], _ sentence: Range<Int>) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        var start = sentence.lowerBound
        while sentence.upperBound - start > maxWords {
            let remaining = sentence.upperBound - start
            let target = remaining / Int((Double(remaining) / Double(maxWords)).rounded(.up))
            let window = (start + minPieceWords)...min(start + maxWords, sentence.upperBound - minPieceWords)
            func distance(_ cut: Int) -> Int { abs(cut - (start + target)) }
            // `cut` is the first word of the next piece.
            let allowed = window.filter { !startsCorrection(words, at: $0) }
            let strong = allowed.filter { cut in words[cut - 1].text.last.map { ",;:".contains($0) } == true || ["-", "–", "—"].contains(words[cut - 1].text) }
            let medium = allowed.filter { clauseStarts.contains(bare(words[$0].text)) }
            let weak = allowed.filter { subjects.contains(bare(words[$0].text)) }
            let cut = strong.min { distance($0) < distance($1) } ?? medium.min { distance($0) < distance($1) }
                ?? weak.min { distance($0) < distance($1) }
                ?? allowed.min { distance($0) < distance($1) } ?? min(start + target, sentence.upperBound)
            pieces.append(start..<cut)
            start = cut
        }
        pieces.append(start..<sentence.upperBound)
        return pieces
    }

    // MARK: Cleaning

    /// The line request for one section, as the compact line prompt was trained: style `line`, no previous lines and no
    /// text before the cursor. Vocabulary terms are kept. The ID and sequence are fixed, so the same section always reads
    /// the same prompt (a section cleaned ahead at a pause is the one a later send needs). With a `context` it carries the
    /// continuous conversation a line to Claude carries (`DictationCleanupContext`), kept short: the last `contextSentences`
    /// sentences before it as previous lines and the last `contextCharacters` of the text before it.
    public static func lineInput(_ section: String, vocabulary: [String], context: Context? = nil) -> SentenceCleanupInput {
        guard let context else {
            return .init(sentenceID: "line", sequence: 0, text: section, vocabulary: vocabulary, dictation: .init(style: .line))
        }
        return .init(sentenceID: "line", sequence: 0, text: section, vocabulary: vocabulary,
                     dictation: .init(previousLines: context.previousLines, textBeforeCursor: context.textBeforeCursor, style: .line))
    }

    // MARK: Context

    /// A section's context holds at most this many sentences as previous lines, and at most this many characters of the text
    /// before it: the local model's prefill grows with every token (estimates, to tune against the latency they add).
    public static let contextSentences = 2
    public static let contextCharacters = 200

    /// The continuous context of a section, as the caller's request carried it (`DictationCleanupContext`: its previous lines,
    /// such as a chunk pass's frozen sentences, and the text before the cursor, which already holds them), plus the sections of
    /// the same call that stand before it.
    public struct Context: Sendable, Equatable {
        /// The caller's previous lines, oldest first.
        public var previous: [String]
        /// The text before the cursor (what stands before the call's words).
        public var before: String
        /// The sections of this call before this one, as they stand (cleaned or raw).
        public var sections: [String] = []
        public init(previous: [String] = [], before: String = "") { self.previous = previous; self.before = before }

        /// The previous lines a section reads: the last `contextSentences` sentences of the earlier text.
        public var previousLines: [String] {
            let text = (previous + sections).filter { !$0.isEmpty }.joined(separator: " ")
            let words = DictationSections.words(text)
            return DictationSections.sentenceWords(text).suffix(DictationSections.contextSentences).map { range in
                String(text[words[range.lowerBound].range.lowerBound..<words[range.upperBound - 1].range.upperBound])
            }
        }

        /// The text before the section: the text before the cursor and the earlier text, its last `contextCharacters` from a
        /// word start.
        public var textBeforeCursor: String {
            let all = ([before] + sections).filter { !$0.isEmpty }.joined(separator: " ")
            guard all.count > DictationSections.contextCharacters else { return all }
            let tail = all.suffix(DictationSections.contextCharacters)
            guard let space = tail.firstIndex(where: \.isWhitespace) else { return String(tail) }
            return String(tail[space...]).trimmingCharacters(in: .whitespaces)
        }

        /// The context of the next section once `piece` stands (cleaned or raw): its text joins the earlier text.
        func after(_ piece: Piece) -> Context {
            var next = self
            next.sections.append(piece.text)
            return next
        }

        /// The texts an echo would repeat (`DictationCleanupGuard.echoes`): the previous lines and the last sentence of the
        /// text before the cursor.
        var echoable: [String] {
            let before = textBeforeCursor, words = DictationSections.words(before)
            let last = DictationSections.sentenceWords(before).last.map {
                String(before[words[$0.lowerBound].range.lowerBound..<words[$0.upperBound - 1].range.upperBound])
            }
            return previousLines + [last].compactMap { $0 }
        }
    }

    /// What stands for one section.
    public struct Piece: Sendable, Equatable {
        public var index: Int
        public var section: Section
        /// The cleaned text, or the section's raw words.
        public var text: String
        /// Nil when cleaned; else why the raw words stand: `failed`, `timeout`, `rejected` (the line guard: drift, an
        /// answer, a dropped sentence) or `cancelled`.
        public var fallback: String?
        public var milliseconds: Int
    }

    /// A section's own time limit, sized for a line: 2 s plus 80 ms per word (25 words: 4 s; a 40-word sentence: 5.2 s).
    /// Nothing limits the whole: any length is cleaned, section by section.
    public static func timeout(_ section: Section) -> Duration {
        .milliseconds(2000 + 80 * section.text.split(whereSeparator: \.isWhitespace).count)
    }

    /// Cleans `sections` in order, one at a time (the local engine runs one call at a time), each within its own
    /// `timeout`. A section that fails, times out or is rejected by the line guard stands as its raw words; the others
    /// keep their cleanup. `landed` gets each piece as soon as it is settled, in order. A cancelled caller gets the
    /// remaining sections raw (`cancelled`) at once. With a `context`, each section gets it (`clean`'s third argument)
    /// with the sections before it in the earlier text, and a result that repeats it (`DictationCleanupGuard.echoes`) is
    /// rejected; nil: every section is cleaned alone (nil too).
    public static func clean(_ sections: [Section], context: Context? = nil,
                             timeout: @Sendable (Section) -> Duration = DictationSections.timeout,
                             clean: @escaping @Sendable (_ index: Int, _ text: String, _ context: Context?) async throws -> String,
                             landed: @Sendable (Piece) async -> Void = { _ in }) async -> [Piece] {
        var pieces: [Piece] = []
        var context = context
        for (index, section) in sections.enumerated() {
            let sectionContext = context
            let started = ContinuousClock.now
            let budget = timeout(section)
            let outcome: (String?, String?)
            if Task.isCancelled { outcome = (nil, "cancelled") }
            else {
                outcome = await withTaskGroup(of: (String?, String?).self) { group in
                    group.addTask {
                        do { return (try await clean(index, section.text, sectionContext), nil) }
                        catch { return (nil, Task.isCancelled ? "cancelled" : "failed") }
                    }
                    group.addTask {
                        try? await Task.sleep(for: budget)
                        return (nil, Task.isCancelled ? "cancelled" : "timeout")
                    }
                    let first = await group.next() ?? (nil, "failed")
                    group.cancelAll()
                    return first
                }
            }
            var piece = Piece(index: index, section: section, text: section.text, fallback: outcome.1,
                              milliseconds: Int(started.duration(to: .now) / .milliseconds(1)))
            if let cleaned = outcome.0 {
                if DictationCleanupGuard.accepts(raw: section.text, cleaned: cleaned, style: .line),
                   !DictationCleanupGuard.echoes(raw: section.text, cleaned: cleaned, context: sectionContext?.echoable ?? []) {
                    piece.text = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !cleaned.contains(where: \.isNewline) ? "" : cleaned
                } else { piece.fallback = "rejected" }
            }
            pieces.append(piece)
            context = context?.after(piece)
            await landed(piece)
        }
        return pieces
    }

    /// Conjunctions that join a clause cut back into its sentence: with a comma before them, or (`und`, `oder`) none. A
    /// model cleaning a clause alone ends it with a full stop and capitalises the next; at such a joint the stop goes.
    private static let commaJoints: Set<String> = [
        "aber", "sondern", "denn", "weil", "dass", "daß", "wenn", "als", "ob", "damit", "obwohl", "während", "nachdem", "bevor",
        "and", "but", "because", "which", "while", "although", "though", "whereas", "since", "unless",
    ]
    private static let bareJoints: Set<String> = ["und", "oder", "or"]

    /// Joins pieces in order with the whitespace that stood between them; a dropped (empty) piece takes its separator. A
    /// piece's final full stop is held back until the next piece shows whether it ends the sentence (`finish` releases it).
    public struct Joiner: Sendable {
        /// What was handed out so far.
        public private(set) var text = ""
        private var held = ""
        public init() {}
        /// Appends a piece and returns what it adds to the text, for a stream.
        public mutating func append(_ piece: Piece) -> String {
            guard !piece.text.isEmpty else { return "" }
            var body = piece.text, added = ""
            if !text.isEmpty || !held.isEmpty {
                let first = body.split(whereSeparator: \.isWhitespace).first.map { DictationSections.bare($0) } ?? ""
                if piece.section.continues, held == ".", commaJoints.contains(first) || bareJoints.contains(first) {
                    added = commaJoints.contains(first) ? "," : ""
                    body = body.prefix(1).lowercased() + body.dropFirst()
                } else { added = held }
                added += piece.section.separator.isEmpty ? " " : piece.section.separator
            }
            held = ""
            if body.hasSuffix("."), !body.hasSuffix("..") { held = "."; body.removeLast() }
            added += body
            text += added
            return added
        }
        /// The held-back full stop, if any: the text is complete.
        public mutating func finish() -> String {
            defer { text += held; held = "" }
            return held
        }
    }
    public static func join(_ pieces: [Piece]) -> String {
        var joiner = Joiner()
        for piece in pieces { _ = joiner.append(piece) }
        _ = joiner.finish()
        return joiner.text
    }
}

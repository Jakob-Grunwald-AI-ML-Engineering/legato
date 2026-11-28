import Foundation
import LegatoVocabulary

/// A piece of speech the dictation engine recognised while the user read, timed in milliseconds from the
/// recording's first sample. A piece that starts with a space starts a new word; others continue the word before.
public struct VoiceHeardToken: Sendable, Equatable {
    public var text: String
    public var startMs: Double?
    public var endMs: Double?
    /// Final pieces never change; provisional ones are replaced by the engine's next answer.
    public var isFinal: Bool
    public init(text: String, startMs: Double? = nil, endMs: Double? = nil, isFinal: Bool) {
        self.text = text; self.startMs = startMs; self.endMs = endMs; self.isFinal = isFinal
    }
}

/// One answer of the dictation engine: pieces that became final, the current provisional pieces (replacing the
/// provisional pieces of the answer before), and whether the engine ended an utterance (its endpoint or final).
public struct VoiceHeardUpdate: Sendable, Equatable {
    public var tokens: [VoiceHeardToken]
    public var endpoint: Bool
    public init(tokens: [VoiceHeardToken], endpoint: Bool = false) { self.tokens = tokens; self.endpoint = endpoint }
}

/// What the engine has recognised so far: final pieces accumulate, provisional pieces are replaced by each answer.
public struct VoiceHeardTranscript: Sendable, Equatable {
    public struct Word: Sendable, Equatable {
        public var text: String
        public var startMs: Double?
        public var endMs: Double?
    }
    private var finals: [VoiceHeardToken] = []
    private var provisional: [VoiceHeardToken] = []
    public init() {}

    public mutating func apply(_ update: VoiceHeardUpdate) {
        finals += update.tokens.filter(\.isFinal)
        provisional = update.tokens.filter { !$0.isFinal }
    }

    /// Words that start at or after `ms` (an untimed word counts as late enough), final and provisional.
    public func words(from ms: Double) -> [Word] {
        var words: [Word] = []
        var open = false
        for token in finals + provisional {
            for (index, part) in token.text.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace).enumerated() {
                if index > 0 { open = false }
                guard !part.isEmpty else { continue }
                if open, !words.isEmpty {
                    words[words.count - 1].text += part
                    if let end = token.endMs { words[words.count - 1].endMs = end }
                } else {
                    words.append(Word(text: String(part), startMs: token.startMs, endMs: token.endMs))
                    open = true
                }
            }
        }
        return words.filter { ($0.startMs ?? .infinity) >= ms }
    }

    /// Drops final pieces that ended before `ms`: they belong to sentences already read.
    public mutating func forget(before ms: Double) {
        finals.removeAll { ($0.endMs ?? .infinity) < ms }
    }
}

/// Which words of one sentence were heard. Words are compared in any order, folded (``WordFolding``: case,
/// punctuation, umlauts and ß), allowing a small spelling distance for longer words; a word the engine split or
/// joined (a compound) also counts. Every sentence word is matched at most once, so words that do not belong to the
/// sentence (a TV, another person, another sentence) never add to it.
public struct VoiceSentenceCheck: Sendable {
    public struct Match: Sendable, Equatable {
        /// Sentence words heard.
        public var matched: Int
        /// For each heard word, whether it matched a sentence word.
        public var heard: [Bool]
    }
    /// The sentence's words, each in its folded forms.
    private let words: [[String]]
    public var wordCount: Int { words.count }

    public init(sentence: String) {
        words = WordFolding.words(in: sentence).map(WordFolding.variants(of:)).filter { !$0.isEmpty }
    }

    public func match(_ heard: [String]) -> Match {
        // Heard words split into comparable parts ("I'd" → "i", "d"), each part remembering its heard word.
        var parts: [(forms: [String], word: Int)] = []
        for (index, text) in heard.enumerated() {
            for part in WordFolding.words(in: text) {
                let forms = WordFolding.variants(of: part)
                if !forms.isEmpty { parts.append((forms, index)) }
            }
        }
        var sentenceUsed = [Bool](repeating: false, count: words.count)
        var partUsed = [Bool](repeating: false, count: parts.count)
        func take(_ part: Int, _ word: Int) { partUsed[part] = true; sentenceUsed[word] = true }
        // Exact matches first, so a near miss never takes a word another heard word matches exactly.
        for (p, part) in parts.enumerated() {
            if let w = words.indices.first(where: { !sentenceUsed[$0] && Self.same(part.forms, words[$0], fuzzy: false) }) { take(p, w) }
        }
        for (p, part) in parts.enumerated() where !partUsed[p] {
            if let w = words.indices.first(where: { !sentenceUsed[$0] && Self.same(part.forms, words[$0], fuzzy: true) }) { take(p, w) }
        }
        // Compounds: two heard parts that make one sentence word, or one heard part that makes two.
        for (p, part) in parts.enumerated() where !partUsed[p] && p + 1 < parts.count && !partUsed[p + 1] {
            let joined = Self.joined(part.forms, parts[p + 1].forms)
            if let w = words.indices.first(where: { !sentenceUsed[$0] && Self.same(joined, words[$0], fuzzy: true) }) {
                take(p, w); partUsed[p + 1] = true
            }
        }
        for (p, part) in parts.enumerated() where !partUsed[p] {
            if let w = words.indices.dropLast().first(where: { !sentenceUsed[$0] && !sentenceUsed[$0 + 1]
                && Self.same(part.forms, Self.joined(words[$0], words[$0 + 1]), fuzzy: true) }) {
                take(p, w); sentenceUsed[w + 1] = true
            }
        }
        var heardFlags = [Bool](repeating: false, count: heard.count)
        for (p, part) in parts.enumerated() where partUsed[p] { heardFlags[part.word] = true }
        return Match(matched: sentenceUsed.filter { $0 }.count, heard: heardFlags)
    }

    private static func joined(_ a: [String], _ b: [String]) -> [String] { a.flatMap { x in b.map { x + $0 } } }

    /// Whether two words are the same: an equal folded form, or with `fuzzy` a spelling distance of one for words of
    /// four to six letters, two for seven to ten, three for longer (shorter words must be equal).
    static func same(_ a: [String], _ b: [String], fuzzy: Bool) -> Bool {
        for x in a {
            for y in b {
                if x == y { return true }
                guard fuzzy else { continue }
                let long = max(x.count, y.count)
                let allowed = long < 4 ? 0 : long < 7 ? 1 : long < 11 ? 2 : 3
                if allowed > 0, abs(x.count - y.count) <= allowed, WordFolding.distance(x, y) <= allowed { return true }
            }
        }
        return false
    }
}

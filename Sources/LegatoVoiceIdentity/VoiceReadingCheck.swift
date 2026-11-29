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

    /// Heard words split into comparable parts ("I'd" → "i", "d"), each part remembering its heard word.
    private static func parts(_ heard: [String]) -> [(forms: [String], word: Int)] {
        var parts: [(forms: [String], word: Int)] = []
        for (index, text) in heard.enumerated() {
            for part in WordFolding.words(in: text) {
                let forms = WordFolding.variants(of: part)
                if !forms.isEmpty { parts.append((forms, index)) }
            }
        }
        return parts
    }

    /// The sentence read in its order: the most sentence words that `heard` (in time order) holds in the same order,
    /// compared as in ``match(_:)``. A word that does not belong to the reading (a TV's "the", a wrong sentence read
    /// before) cannot stand in for one the reader said in its place, so this says which heard words were the reading.
    public func aligned(_ heard: [String]) -> Match {
        let parts = Self.parts(heard), n = parts.count, m = words.count
        guard n > 0, m > 0 else { return Match(matched: 0, heard: [Bool](repeating: false, count: heard.count)) }
        // best[p][w]: sentence words matched in order from part p and sentence word w on.
        var best = [[Int]](repeating: [Int](repeating: 0, count: m + 2), count: n + 2)
        func single(_ p: Int, _ w: Int) -> Bool { Self.same(parts[p].forms, words[w], fuzzy: true) }
        func split(_ p: Int, _ w: Int) -> Bool { p + 1 < n && Self.same(Self.joined(parts[p].forms, parts[p + 1].forms), words[w], fuzzy: true) }
        func joined(_ p: Int, _ w: Int) -> Bool { w + 1 < m && Self.same(parts[p].forms, Self.joined(words[w], words[w + 1]), fuzzy: true) }
        for p in stride(from: n - 1, through: 0, by: -1) {
            for w in stride(from: m - 1, through: 0, by: -1) {
                var value = max(best[p + 1][w], best[p][w + 1])
                if single(p, w) { value = max(value, 1 + best[p + 1][w + 1]) }
                if split(p, w) { value = max(value, 1 + best[p + 2][w + 1]) }
                if joined(p, w) { value = max(value, 2 + best[p + 1][w + 2]) }
                best[p][w] = value
            }
        }
        // Walk the best path; on a tie a heard part is skipped first, so the later of two equal words is kept (a
        // reader who corrects themselves reads the sentence last).
        var flags = [Bool](repeating: false, count: heard.count)
        var p = 0, w = 0
        while p < n, w < m, best[p][w] > 0 {
            let value = best[p][w]
            if best[p + 1][w] == value { p += 1 }
            else if best[p][w + 1] == value { w += 1 }
            else if single(p, w), 1 + best[p + 1][w + 1] == value { flags[parts[p].word] = true; p += 1; w += 1 }
            else if split(p, w), 1 + best[p + 2][w + 1] == value { flags[parts[p].word] = true; flags[parts[p + 1].word] = true; p += 2; w += 1 }
            else { flags[parts[p].word] = true; p += 1; w += 2 }
        }
        return Match(matched: best[0][0], heard: flags)
    }

    /// The sentence as the reader reads it: ``aligned(_:)`` without short words (three letters or fewer, "the", "and")
    /// matched before the first longer word that matched, unless they lead straight into it. A TV's or a bystander's
    /// common words, heard before the reading starts, then neither fill the sentence nor join its profile audio.
    public func reading(_ heard: [String]) -> Match {
        var match = aligned(heard)
        func isShort(_ text: String) -> Bool { WordFolding.words(in: text).allSatisfy { $0.count <= 3 } }
        let firstLong = heard.indices.first { match.heard[$0] && !isShort(heard[$0]) }
        // The run of matched words leading into the first longer one is the reading's start; matches before it are stray.
        var stray = (firstLong ?? heard.count) - 1
        if firstLong != nil { while stray >= 0 && match.heard[stray] { stray -= 1 } }
        guard stray >= 0 else { return match }
        for index in 0...stray where match.heard[index] {
            match.heard[index] = false; match.matched = max(0, match.matched - 1)
        }
        return match
    }

    public func match(_ heard: [String]) -> Match {
        let parts = Self.parts(heard)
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

/// Where in a recording the reader spoke a sentence: the audio of the heard words that read it in order
/// (``VoiceSentenceCheck/reading(_:)``), each padded by ``paddingMs`` and kept inside the sentence's interval, with spans that
/// touch merged. Words that do not belong to the sentence (a TV, another person, a wrong sentence) and words without
/// times are left out, so a voice profile built from these spans holds the reader's voice only.
public enum VoiceReadingSpans {
    /// Audio kept before and after each matching word: the engine's word times are not exact.
    public static let paddingMs = 150.0

    /// The spans of `interval`'s sentence among `heard` (words starting inside the interval count; earlier ones were
    /// left out by the caller), in time order.
    public static func spans(of interval: VoiceRecordingInterval, heard: [VoiceHeardTranscript.Word]) -> [VoiceRecordingInterval] {
        guard interval.kind == .reading, let prompt = interval.prompt else { return [] }
        let timed = heard.filter { word in
            guard let start = word.startMs, let end = word.endMs else { return false }
            return start < interval.endMs && end >= start
        }.sorted { ($0.startMs ?? 0) < ($1.startMs ?? 0) }
        let match = VoiceSentenceCheck(sentence: prompt).reading(timed.map(\.text))
        let padded = zip(timed, match.heard).filter(\.1).compactMap { word, _ -> (Double, Double)? in
            guard let start = word.startMs, let end = word.endMs else { return nil }
            let from = max(interval.startMs, start - paddingMs), to = min(interval.endMs, end + paddingMs)
            return to > from ? (from, to) : nil
        }.sorted { $0.0 < $1.0 }
        var spans: [VoiceRecordingInterval] = []
        for (start, end) in padded {
            if let last = spans.last, start <= last.endMs {
                spans[spans.count - 1].endMs = max(last.endMs, end)
            } else {
                spans.append(.init(kind: .reading, startMs: start, endMs: end, prompt: prompt))
            }
        }
        return spans
    }

    /// The audio a profile is computed from, one group of spans per reading interval: a sentence the engine followed
    /// (`followed`, one flag per interval) counts only the words that read it (``spans(of:heard:)``, among the words
    /// heard from just before it was shown); one read without the engine, or without a sentence, counts its whole
    /// interval. Quiet intervals count nothing. The voice setup (``VoiceCaptureSchedule/enrollmentParts``) and the
    /// rebuild of a kept recording (``VoiceRecordingSidecar/enrollmentParts(heard:)``) both take their parts from here.
    public static func enrollmentParts(of intervals: [VoiceRecordingInterval], followed: [Bool],
                                       heard: VoiceHeardTranscript) -> [[VoiceRecordingInterval]] {
        zip(intervals, followed).compactMap { interval, followed in
            guard interval.kind == .reading else { return nil }
            guard followed, interval.prompt != nil else { return [interval] }
            return spans(of: interval, heard: heard.words(from: interval.startMs - VoiceCaptureSchedule.shownSlackMs))
        }
    }
}

extension VoiceRecordingSidecar {
    /// The reading parts setup computed this kept recording's profile from (``VoiceReadingSpans/enrollmentParts(of:followed:heard:)``),
    /// given the word check's answers saved with it (`tokens.json`), in order. A recording keeps them only when the
    /// engine followed it to its end, so with answers every sentence counts as followed; without (nil or none), every
    /// reading interval counts whole.
    public func enrollmentParts(heard updates: [VoiceHeardUpdate]?) -> [[VoiceRecordingInterval]] {
        var heard = VoiceHeardTranscript()
        for update in updates ?? [] { heard.apply(update) }
        let followed = !(updates ?? []).isEmpty
        return VoiceReadingSpans.enrollmentParts(of: intervals, followed: intervals.map { _ in followed }, heard: heard)
    }
}

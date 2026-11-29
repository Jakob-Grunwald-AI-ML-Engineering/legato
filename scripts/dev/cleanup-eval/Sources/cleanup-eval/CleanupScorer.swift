import Foundation

/// One messy dictation transcript with what a good cleanup of it must and must not contain (ported from the
/// pre-slimming eval, `backup/main-before-slimming-2026-10-30`). Samples without a reference (`send` split) only get
/// latency and guard results.
struct CleanupFixture: Codable, Sendable, Equatable {
    var name: String
    /// `de`, `en` or `mixed` (a transcript with words of the other language in it).
    var language: String
    /// `short` (one sentence) or `long` (five or more).
    var length: String
    var input: String
    /// The user's names and terms; may be empty.
    var vocabulary: [String]
    /// Terms the cleaned text must hold, matched case-sensitively.
    var mustContain: [String]
    /// Terms the cleaned text must not hold (left-over spoken forms, misrecognitions), matched case-sensitively.
    var mustNotContain: [String]
    /// A hand-written good cleanup of `input`; nil when the fixture has none.
    var reference: String?
    /// `line` or `take` when the case runs in that mode only (private sets from `cleanup-train/prepare.py`); nil runs
    /// it in every requested mode.
    var mode: String?
}

enum CleanupFixtures {
    /// The package's `Fixtures` folder (`dev`, `heldout`) and `samples.json` (the `send` split, #316's synthetic samples).
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// With `directory` (`--fixtures-dir`), a split named there as `<split>.jsonl` (one fixture per line) is read from
    /// it: private sets that never enter the repo. Other splits come from the package.
    static func load(_ split: String, directory: URL? = nil) throws -> [CleanupFixture] {
        if let file = directory?.appending(path: "\(split).jsonl"), FileManager.default.fileExists(atPath: file.path) {
            return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
                try JSONDecoder().decode(CleanupFixture.self, from: Data($0.utf8))
            }
        }
        if split == "send" {
            struct Sample: Decodable { var id: String; var kind: String; var text: String }
            let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appending(path: "samples.json")))
            return samples.map {
                CleanupFixture(name: $0.id, language: language(ofKind: $0.kind), length: "-", input: $0.text,
                               vocabulary: ["Jakob Grunwald", "Legato"], mustContain: [], mustNotContain: [], reference: nil)
            }
        }
        let dir = root.appending(path: "Fixtures/\(split)")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.map { try JSONDecoder().decode(CleanupFixture.self, from: Data(contentsOf: $0)) }
    }

    /// A send sample's language from its kind ("email (de)", "mixed de/en"); "-" when the kind names none.
    static func language(ofKind kind: String) -> String {
        if kind.hasPrefix("mixed") { return "mixed" }
        if kind.hasSuffix("(de)") { return "de" }
        if kind.hasSuffix("(en)") { return "en" }
        return "-"
    }
}

/// What one cleaned transcript earned against its fixture.
struct CleanupScore: Codable, Sendable, Equatable {
    var mustContainHits: Int
    var mustContainTotal: Int
    /// The forbidden terms found in the output.
    var violations: [String]
    /// Word edit distance to the reference, ignoring case and punctuation (nil without a reference).
    var editDistance: Int?
    /// The same, with case kept: a missing capital counts.
    var casedEditDistance: Int?
    var referenceTokens: Int
    /// Every required term present and no forbidden term.
    var passed: Bool
    /// The required terms missing from the output (absent in results written before this field).
    var missed: [String]? = nil
}

enum CleanupScorer {
    /// Runs of letters and digits; punctuation and symbols separate tokens and are dropped.
    static func tokens(_ text: String, caseSensitive: Bool) -> [String] {
        var tokens: [String] = []
        var current = ""
        for character in caseSensitive ? text : text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// Levenshtein distance over words.
    static func editDistance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0 ... b.count)
        for i in 1 ... a.count {
            var row = [i] + [Int](repeating: 0, count: b.count)
            for j in 1 ... b.count {
                row[j] = min(previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1), previous[j] + 1, row[j - 1] + 1)
            }
            previous = row
        }
        return previous[b.count]
    }

    /// Scores `output`, the text that would land in the field.
    static func score(output: String, fixture: CleanupFixture) -> CleanupScore {
        let missed = fixture.mustContain.filter { !output.contains($0) }
        let hits = fixture.mustContain.count - missed.count
        let violations = fixture.mustNotContain.filter { output.contains($0) }
        var distance: Int?, cased: Int?, referenceTokens = 0
        if let reference = fixture.reference {
            let tokens = tokens(reference, caseSensitive: false)
            referenceTokens = tokens.count
            distance = editDistance(Self.tokens(output, caseSensitive: false), tokens)
            cased = editDistance(Self.tokens(output, caseSensitive: true), Self.tokens(reference, caseSensitive: true))
        }
        return CleanupScore(mustContainHits: hits, mustContainTotal: fixture.mustContain.count, violations: violations,
                            editDistance: distance, casedEditDistance: cased, referenceTokens: referenceTokens,
                            passed: missed.isEmpty && violations.isEmpty, missed: missed)
    }
}

/// One fixture through one engine and mode.
struct CleanupCaseResult: Codable, Sendable {
    var fixture: String
    /// The fixture's language (`de`, `en`, `mixed`, `-`).
    var language: String
    var input: String
    /// The model's text (nil when the call failed).
    var output: String?
    /// What lands: the output when it passed the app's guard, else the raw input (as the app does).
    var landed: String
    var guardAccepted: Bool
    /// The model's own text (before the guard) is still in the speaker's language, as the app's guard judges it
    /// (`DictationCleanupGuard.keepsLanguage`); nil when the call failed.
    var languageKept: Bool?
    /// The model's own text opens with a lead-in the speaker did not say (`DictationCleanupGuard.addsPreface`).
    var prefaced: Bool?
    /// Why the call failed (an error case, never text); nil when it returned.
    var failure: String?
    var latencyMs: Int
    /// The very first call of this engine in the run (before any warm-up).
    var cold: Bool
    /// Longer than the app waits for this kind of cleanup before the raw text stands.
    var overTimeout: Bool
    var score: CleanupScore
    /// Tokens the server reported (chat-completions arms only).
    var usage: CallUsage?
}

/// The numbers one engine × mode × split earned.
struct CleanupSummary: Sendable {
    var fixtures = 0, passed = 0, violations = 0, guardRejections = 0, failures = 0, overTimeout = 0
    var mustContainRecall = 0.0
    /// Of the calls that returned text: the share still in the speaker's language, and how many opened with a lead-in.
    var languageKept: Double?
    var prefaced = 0
    /// Word edit distance over reference tokens (a word error rate against the reference), ignoring case; cased keeps it.
    var wer: Double?, casedWer: Double?
    var p50Ms = 0, p95Ms = 0
    var coldMs: Int?

    init(_ results: [CleanupCaseResult]) {
        let scores = results.map(\.score)
        fixtures = results.count
        passed = scores.filter(\.passed).count
        violations = scores.map(\.violations.count).reduce(0, +)
        guardRejections = results.filter { $0.output != nil && !$0.guardAccepted }.count
        failures = results.filter { $0.failure != nil }.count
        let judged = results.compactMap(\.languageKept)
        languageKept = judged.isEmpty ? nil : Double(judged.filter { $0 }.count) / Double(judged.count)
        prefaced = results.filter { $0.prefaced == true }.count
        overTimeout = results.filter(\.overTimeout).count
        let total = scores.map(\.mustContainTotal).reduce(0, +)
        mustContainRecall = total == 0 ? 1 : Double(scores.map(\.mustContainHits).reduce(0, +)) / Double(total)
        let referenceTokens = scores.map(\.referenceTokens).reduce(0, +)
        if referenceTokens > 0 {
            wer = Double(scores.compactMap(\.editDistance).reduce(0, +)) / Double(referenceTokens)
            casedWer = Double(scores.compactMap(\.casedEditDistance).reduce(0, +)) / Double(referenceTokens)
        }
        let warm = results.filter { !$0.cold }.map(\.latencyMs).sorted()
        p50Ms = Self.percentile(warm, 0.5); p95Ms = Self.percentile(warm, 0.95)
        coldMs = results.first(where: \.cold)?.latencyMs
    }

    /// Nearest-rank percentile.
    static func percentile(_ sorted: [Int], _ p: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }
}

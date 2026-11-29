import Foundation
import Testing
import LegatoAgent
@testable import cleanup_eval

/// The guards' language and lead-in checks never reject a good cleanup: every fixture's hand-written reference passes
/// them against its raw transcript (German, English and mixed).
@Test func everyReferencePassesTheDriftCheck() throws {
    for split in ["dev", "heldout"] {
        for fixture in try CleanupFixtures.load(split) {
            guard let reference = fixture.reference else { continue }
            #expect(DictationCleanupGuard.drift(raw: fixture.input, cleaned: reference) == nil, "\(fixture.name)")
        }
    }
}

/// A private split (`--fixtures-dir`) is one fixture per JSON line; `mode` is optional, and the package's splits stay.
@Test func aPrivateSplitLoadsFromJSONLines() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "cleanup-eval-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lines = [
        #"{"name":"a","language":"en","length":"short","input":"so we ship friday","vocabulary":[],"mustContain":["Friday"],"mustNotContain":[],"reference":null,"mode":"line"}"#,
        #"{"name":"b","language":"de","length":"long","input":"also wir machen das morgen","vocabulary":[],"mustContain":[],"mustNotContain":[]}"#,
    ]
    try Data(lines.joined(separator: "\n").utf8).write(to: dir.appending(path: "mine.jsonl"))
    let loaded = try CleanupFixtures.load("mine", directory: dir)
    #expect(loaded.map(\.name) == ["a", "b"] && loaded[0].mode == "line" && loaded[1].mode == nil && loaded[1].reference == nil)
    #expect(try CleanupFixtures.load("dev", directory: dir).count == 32)
}

/// `prompts` exports what the chat arm sends: the compact prompt is the same system text for a line and a take.
@Test func exportedPromptsMatchTheChatArm() throws {
    let fixture = CleanupFixture(name: "f", language: "en", length: "short", input: "so we ship friday", vocabulary: [],
                                 mustContain: [], mustNotContain: [], reference: nil)
    let line = try ChatCompletionsCleaner.prompt(line: CleanupEval.lineInput(fixture, index: 3, style: .line), variant: .compact)
    let take = try ChatCompletionsCleaner.prompt(take: CleanupEval.takeInput(fixture), variant: .compact)
    #expect(line.system == take.system && line.user.contains(#""sequence":3"#) && line.user.contains(#""sentenceID":"eval-f""#))
    let full = try ChatCompletionsCleaner.prompt(line: CleanupEval.lineInput(fixture, index: 3, style: .line), variant: .full)
    #expect(full.system.hasSuffix(DictationCleanupPrompt.textReplyRules))
}

@Test func tokensDropPunctuationAndCaseWhenAsked() {
    #expect(CleanupScorer.tokens("Hello, Wörld! It's 25€.", caseSensitive: true) == ["Hello", "Wörld", "It", "s", "25"])
    #expect(CleanupScorer.tokens("Hello, Wörld!", caseSensitive: false) == ["hello", "wörld"])
}

@Test func editDistanceCountsWordEdits() {
    #expect(CleanupScorer.editDistance(["a", "b", "c"], ["a", "x", "c"]) == 1)
    #expect(CleanupScorer.editDistance(["a", "c"], ["a", "b", "c"]) == 1)
    #expect(CleanupScorer.editDistance([], ["a", "b"]) == 2)
}

@Test func aScoreChecksTermsAndDistanceToTheReference() throws {
    let fixture = CleanupFixture(name: "f", language: "de", length: "short", input: "um neun uhr", vocabulary: [],
                                 mustContain: ["9"], mustNotContain: ["neun"], reference: "Um 9 Uhr.")
    let good = CleanupScorer.score(output: "Um 9 Uhr.", fixture: fixture)
    #expect(good.passed && good.editDistance == 0 && good.casedEditDistance == 0)
    let raw = CleanupScorer.score(output: "um neun uhr", fixture: fixture)
    #expect(!raw.passed && raw.violations == ["neun"] && raw.editDistance == 1 && raw.casedEditDistance == 3)
    #expect(CleanupSummary.percentile([10, 20, 30, 40], 0.5) == 20 && CleanupSummary.percentile([10, 20, 30, 40], 0.95) == 40)
}

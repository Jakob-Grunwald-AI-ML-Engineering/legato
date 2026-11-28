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

import Foundation
import LegatoAgent

/// `--sections`: the iPhone local pilot's flow around any arm. Lines and takes alike are cut into sections
/// (`DictationSections`), each cleaned alone through the arm's line request as the compact prompt was trained (no context),
/// within its own timeout; a section that fails, times out or is rejected by the line guard stands raw, and the pieces join
/// in order. The eval's guards and scorer then judge the joined text as usual.
struct SectionedCleaner: SentenceCleaning {
    let inner: any SentenceCleaning

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        .init(sentenceID: input.sentenceID, sequence: input.sequence,
              text: try await sectioned(input.text, id: input.sentenceID, sequence: input.sequence, vocabulary: input.vocabulary))
    }
    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        try DictationCleanupValidation.takeText(try await sectioned(input.text, id: input.takeID, sequence: 0, vocabulary: input.vocabulary))
    }
    func warmDictation(_ style: DictationCleanupStyle) async { await inner.warmDictation(.line) }
    func warmDictationTake() async {}

    private func sectioned(_ text: String, id: String, sequence: Int, vocabulary: [String]) async throws -> String {
        let inner = self.inner
        let pieces = await DictationSections.clean(DictationSections.split(text)) { _, section in
            try await inner.clean(DictationSections.lineInput(section, vocabulary: vocabulary)).text
        }
        await SectionLog.shared.add(id: id, sections: pieces.count, fallbacks: pieces.compactMap(\.fallback))
        return DictationSections.join(pieces)
    }
}

/// Sections and raw fallbacks per fixture (counts and reasons only), printed at the end of a `--sections` run.
actor SectionLog {
    static let shared = SectionLog()
    private(set) var rows: [(id: String, sections: Int, fallbacks: [String])] = []
    func add(id: String, sections: Int, fallbacks: [String]) { rows.append((id, sections, fallbacks)) }
    var summary: String {
        let sections = rows.reduce(0) { $0 + $1.sections }, fallbacks = rows.flatMap(\.fallbacks)
        let reasons = Dictionary(grouping: fallbacks, by: { $0 }).mapValues(\.count).sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "Sections: \(sections) in \(rows.count) calls; raw fallbacks: \(fallbacks.count)\(reasons.isEmpty ? "" : " (\(reasons))")."
    }
}

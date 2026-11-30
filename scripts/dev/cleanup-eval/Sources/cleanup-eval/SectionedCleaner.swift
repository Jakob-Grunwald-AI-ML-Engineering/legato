import Foundation
import LegatoAgent

/// `--sections`: the iPhone local pilot's flow around any arm. Lines and takes alike are cut into sections
/// (`DictationSections`), each cleaned through the arm's line request within its own timeout: alone, as the compact prompt
/// was trained, or with `--section-context` with the pilot's short continuous context (`DictationSections.Context`, the
/// sections before it in the same text chained in). A section that fails, times out, is rejected by the line guard or
/// repeats its context stands raw, and the pieces join in order. The eval's guards and scorer then judge the joined text.
struct SectionedCleaner: SentenceCleaning {
    let inner: any SentenceCleaning
    var context = false
    var usage: UsageLog?

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        let start = context ? input.dictation.map { DictationSections.Context(previous: $0.previousLines, before: $0.textBeforeCursor) }
            ?? DictationSections.Context() : nil
        return .init(sentenceID: input.sentenceID, sequence: input.sequence,
                     text: try await sectioned(input.text, id: input.sentenceID, vocabulary: input.vocabulary, context: start))
    }
    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        let start = context ? DictationSections.Context(before: input.textBeforeCursor) : nil
        return try DictationCleanupValidation.takeText(try await sectioned(input.text, id: input.takeID, vocabulary: input.vocabulary,
                                                                           context: start))
    }
    func warmDictation(_ style: DictationCleanupStyle) async { await inner.warmDictation(.line) }
    func warmDictationTake() async {}

    private func sectioned(_ text: String, id: String, vocabulary: [String], context: DictationSections.Context?) async throws -> String {
        let inner = self.inner, usage = self.usage
        let pieces = await DictationSections.clean(DictationSections.split(text), context: context) { _, section, context in
            let started = ContinuousClock.now
            let line = DictationSections.lineInput(section, vocabulary: vocabulary, context: context)
            let result = try await inner.clean(line).text
            // Each section's own call: its time and the prompt tokens the server counted (the chat arm keys them by the ID).
            let used = await usage?.take(line.sentenceID)
            await SectionLog.shared.call(ms: Int(started.duration(to: .now) / .milliseconds(1)), promptTokens: used?.promptTokens,
                                         cachedTokens: used?.cachedTokens)
            return result
        }
        await SectionLog.shared.add(id: id, sections: pieces.count, fallbacks: pieces.compactMap(\.fallback))
        return DictationSections.join(pieces)
    }
}

/// Sections and raw fallbacks per fixture (counts and reasons only), and each section call's time and prompt tokens, printed
/// at the end of a `--sections` run.
actor SectionLog {
    static let shared = SectionLog()
    private(set) var rows: [(id: String, sections: Int, fallbacks: [String])] = []
    private(set) var calls: [(ms: Int, promptTokens: Int?, cachedTokens: Int?)] = []
    func add(id: String, sections: Int, fallbacks: [String]) { rows.append((id, sections, fallbacks)) }
    func call(ms: Int, promptTokens: Int?, cachedTokens: Int?) { calls.append((ms, promptTokens, cachedTokens)) }
    var summary: String {
        let sections = rows.reduce(0) { $0 + $1.sections }, fallbacks = rows.flatMap(\.fallbacks)
        let reasons = Dictionary(grouping: fallbacks, by: { $0 }).mapValues(\.count).sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        var text = "Sections: \(sections) in \(rows.count) calls; raw fallbacks: \(fallbacks.count)\(reasons.isEmpty ? "" : " (\(reasons))")."
        // The first call is cold (model and prompt load): left out of the per-call figures.
        let warm = calls.dropFirst()
        if !warm.isEmpty {
            let ms = warm.map(\.ms).sorted(), tokens = warm.compactMap(\.promptTokens), cached = warm.compactMap(\.cachedTokens)
            func mean(_ values: [Int]) -> String { values.isEmpty ? "–" : String(format: "%.1f", Double(values.reduce(0, +)) / Double(values.count)) }
            text += "\nSection calls (warm, \(warm.count)): mean \(mean(ms)) ms, p50 \(ms[ms.count / 2]) ms, p95 \(ms[min(ms.count - 1, ms.count * 95 / 100)]) ms;"
                + " prompt tokens mean \(mean(tokens)), cached mean \(mean(cached))."
        }
        return text
    }
}

import LegatoAgent
import LegatoKeyboardCore

/// Maps a cumulative cleanup prefix onto the raw window it belongs to. Same-word anchors account for
/// dropped fillers and punctuation changes. The model's section-based path supplies exact coverage.
struct CleanupPreviewSource: Sendable {
    private let count: Int
    private let positions: [String: [Int]]

    init(_ raw: String) {
        let words = raw.split(whereSeparator: \.isWhitespace)
        count = words.count
        positions = Dictionary(grouping: words.indices, by: { Self.bare(words[$0]) })
    }

    func render(_ update: SentenceCleanupPreview, frozen: String = "", precedingWords: Int = 0) -> LiveDictationRun.CleanupProgress? {
        let covered: Int
        let prefix: String
        if let sourceWords = update.sourceWords {
            covered = min(count, max(0, sourceWords))
            prefix = update.text
        } else {
            var words = update.text.split(whereSeparator: \.isWhitespace)
            // A provider can stop mid-word. Keep that raw word visible until we receive its boundary,
            // or until the whole current token matches a word in the source.
            if let last = words.last, let end = update.text.last, end.isLetter || end.isNumber,
               positions[Self.bare(last)] == nil { words.removeLast() }
            guard let last = words.last else { return nil }
            prefix = String(update.text[..<last.endIndex])
            var cursor = 0
            for word in words {
                let bare = Self.bare(word)
                guard !bare.isEmpty, let next = positions[bare]?.first(where: { $0 >= cursor }) else { continue }
                cursor = next + 1
            }
            covered = min(count, max(cursor, words.count))
        }
        guard covered > 0 else { return nil }
        return .init(prefix: LiveSegment.joined([frozen, prefix]), consumed: precedingWords + covered, end: precedingWords + count)
    }

    private static func bare(_ word: Substring) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

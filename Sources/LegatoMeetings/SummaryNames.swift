import Foundation

/// A summary names its speakers in words ("Speaker 1 agreed…"), so renaming a speaker changes the words of the
/// summary written before it.
public enum SummaryNames {
    /// `text` with `old` written as `new` wherever `old` stands as a whole name: "Speaker 1" is not part of
    /// "Speaker 10", "Ann" not of "Anna". Nothing changes for an empty or equal name.
    public static func replacing(_ old: String, with new: String, in text: String) -> String {
        let name = old.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != new else { return text }
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: name) + "(?![\\p{L}\\p{N}])"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return expression.stringByReplacingMatches(in: text, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: new))
    }
}

/// The speakers a summary was written with: each person's name and how many words the transcript gave them. A rename,
/// a merge or a speaker check after the summary changes it, so the summary may name or credit people wrongly
/// (``MeetingListLogic/speakersChanged(_:now:)``).
public struct SummarySpeakers: Sendable, Equatable, Codable {
    public var names: [PersonID: String]
    public var words: [PersonID: Int]

    public init(names: [PersonID: String], words: [PersonID: Int]) {
        self.names = names
        self.words = words
    }

    /// The meeting's people as its segments have them now.
    public init(meeting: Meeting, segments: [MeetingSegment]) {
        var words: [PersonID: Int] = [:]
        for segment in segments {
            guard let speaker = segment.speaker else { continue }
            words[speaker, default: 0] += segment.text.split(whereSeparator: \.isWhitespace).count
        }
        self.init(names: meeting.speakers.mapValues(\.name), words: words)
    }
}

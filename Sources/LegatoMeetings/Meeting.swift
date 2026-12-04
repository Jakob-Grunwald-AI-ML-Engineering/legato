import Foundation
import LegatoCore

/// A stretch of a stream's audio that was replaced by silence because the user was muted.
public struct MutedRange: Sendable, Equatable, Codable {
    public var stream: TranscriptEvent.Stream
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval

    public init(stream: TranscriptEvent.Stream, start: TimeInterval, end: TimeInterval) {
        self.stream = stream
        self.start = start
        self.end = end
    }
}

/// A stretch of the whole meeting during which every source was silenced because the user paused it.
/// Separate from the per-stream ``MutedRange``s: one range covers all sources.
public struct PausedRange: Sendable, Equatable, Codable {
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

/// A person in a meeting. Ids (`P1`, `P2`, …) are stable: segments and turns refer to them, and a rename
/// or a merge never changes the id of a person who stays.
public typealias PersonID = String

public struct SpeakerInfo: Sendable, Equatable, Codable {
    /// What the app shows; "Speaker N" until the user renames the person.
    public var name: String
    /// Which colour of the app's palette marks the person.
    public var colorIndex: Int
    /// Where the user gave ``name``: the turn the rename was opened from. After the meeting the name follows the voice
    /// speaking there (``SpeakerNameAnchor``). Nil for a name given elsewhere, and in meetings saved before it existed.
    public var nameAnchor: SpeakerNameAnchor?

    public init(name: String, colorIndex: Int, nameAnchor: SpeakerNameAnchor? = nil) {
        self.name = name
        self.colorIndex = colorIndex
        self.nameAnchor = nameAnchor
    }
}

/// The stretch of the meeting a name was given at, seconds from its start: the user named whoever spoke there.
public struct SpeakerNameAnchor: Sendable, Equatable, Codable {
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

/// What the after-meeting speaker check did with a name the user gave during the meeting, when the voice speaking
/// where it was given (``SpeakerNameAnchor``) turned out to be someone else's.
public struct SpeakerNameNote: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        /// The name moved to the person who now holds that voice.
        case moved
        /// The name stayed: that person is the user, or already has a name the user gave. The user should check it.
        case check
    }

    /// Why a ``Kind/check`` name is to be checked, when it is not that the voice changed.
    public enum Reason: String, Sendable, Equatable, Codable {
        /// The name was given where the user's own voice speaks: the name stayed on the other voice it had.
        case ownVoice
        /// Too little speech where the name was given to tell whose voice it is.
        case unclear
        /// The voice speaking where the name was given is also another person's whom the user named (or "Me"): the
        /// check cannot tell the two apart.
        case sharedVoice
    }

    public var name: String
    public var kind: Kind
    /// Nil: the voice there changed after processing (and notes saved before reasons existed).
    public var reason: Reason?
    /// For ``Reason/sharedVoice``: the other named speaker on that voice ("Me" for the user); nil when unknown.
    public var other: String?
    /// True when the person kept the name but no lines are left under it, so the transcript shows nobody by it.
    public var noLines: Bool?

    public init(name: String, kind: Kind, reason: Reason? = nil, other: String? = nil, noLines: Bool? = nil) {
        self.name = name
        self.kind = kind
        self.reason = reason
        self.other = other
        self.noLines = noLines
    }

    /// What the meeting shows.
    public var text: String {
        let sentence: String = switch (kind, reason) {
        case (.moved, _): "\(name) moved to the voice speaking when it was named."
        case (.check, .ownVoice?): "Check \(name): it was named on a line in your own voice."
        case (.check, .unclear?): "Check \(name): the line it was named on is too short to tell the voice."
        case (.check, .sharedVoice?):
            switch other {
            case SpeakerReassignment.userName?: "Check \(name): the voice it was named at sounds like your own."
            case let other?: "Check \(name): the voice it was named at sounds like \(other)'s."
            case nil: "Check \(name): the voice it was named at sounds like another named speaker's."
            }
        case (.check, nil): "Check \(name): the voice changed after processing."
        }
        return noLines == true ? sentence + " No lines are left under this name." : sentence
    }
}

/// A stretch of the meeting the transcript missed: the Soniox stream was down and the audio of the gap was
/// not transcribed. The audio itself is recorded.
public struct TranscriptGap: Sendable, Equatable, Codable {
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

/// What the user files a meeting under: a title, an optional client and project (the folders: Client, then
/// Project inside it) and tags. Plain strings, stored as they are in `meeting.json` for other readers (a CLI).
public struct MeetingMetadata: Sendable, Equatable, Codable {
    public var title: String
    public var client: String?
    public var project: String?
    public var tags: [String]

    public init(title: String, client: String? = nil, project: String? = nil, tags: [String] = []) {
        self.title = title
        self.client = client
        self.project = project
        self.tags = tags
    }

    /// Trimmed; a blank client or project is none; tags without blanks and without repeats (ignoring case),
    /// in the order given. A blank title is `fallbackTitle`.
    public func normalized(fallbackTitle: String) -> MeetingMetadata {
        func clean(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        var seen = Set<String>()
        let tags = self.tags.compactMap(clean).filter { seen.insert($0.lowercased()).inserted }
        return MeetingMetadata(title: clean(title) ?? fallbackTitle, client: clean(client), project: clean(project), tags: tags)
    }
}

/// A recorded meeting: what `meeting.json` holds. Segments live next to it in `segments.jsonl`.
public struct Meeting: Sendable, Equatable, Codable, Identifiable {
    public enum State: String, Sendable, Equatable, Codable {
        /// Capturing now.
        case recording
        /// Stopped; the after-stop chain (m4a, the speakers, then the summary) has not finished.
        case processing
        case finished
        /// The app died while recording; found by ``MeetingRecovery``.
        case interrupted
    }

    /// A step of the after-stop chain, recorded once done so an interrupted chain resumes after it.
    public enum Step: String, Sendable, Equatable, Codable, CaseIterable {
        /// The CAF recordings converted to m4a.
        case audio
        /// The speakers were checked against the whole recording (split, merged, the user found). The meeting is
        /// finished without it, with the live engine's speakers.
        case speakers
        /// A summary was written, automatically after the meeting or when the user asked.
        /// The meeting is finished without it.
        case summary
    }

    public var id: UUID
    public var title: String
    /// The folder the meeting is filed under, with ``project``; nil: not filed.
    public var client: String?
    public var project: String?
    public var tags: [String]
    public var date: Date
    /// Seconds of audio.
    public var duration: TimeInterval
    public var mutedRanges: [MutedRange]
    /// When the whole meeting was paused.
    public var pausedRanges: [PausedRange]
    /// Where the live transcript is missing because the connection was down.
    public var gaps: [TranscriptGap]
    /// Everyone heard in the meeting, by stable person id.
    public var speakers: [PersonID: SpeakerInfo]
    /// Every id merged away, and the person it went into. Such an id is never given to anyone else.
    public var mergedSpeakers: [PersonID: PersonID]
    /// The language the live engine was asked for (a locale identifier); nil is Auto.
    public var locale: String?
    /// The summary sections ticked for this meeting (``SummarySection``); nil: the settings' default ticks.
    public var sections: [SectionID]?
    public var state: State
    /// The after-stop steps already done. Empty for a meeting that has not been processed.
    public var completedSteps: Set<Step>
    /// Why the last summary attempt failed (words for the user); nil when it has not, or once one succeeded.
    public var summaryFailure: String?
    /// The title is the date title the app made, not one the user chose, so the first summary may replace it
    /// (``MeetingTitle``). Any edit of the title clears it; false for meetings saved before it existed.
    public var titleIsAutomatic: Bool
    /// Display names of the calendar event's other attendees (the user excluded), offered as speaker names. Empty
    /// unless the title came from the calendar, and for meetings saved before it existed.
    public var attendees: [String]
    /// What the last speaker check did with names given during the meeting; empty when it changed nothing.
    public var nameNotes: [SpeakerNameNote]
    /// State of a read-only copy received from the iPhone. The phone owns capture and processing.
    public var phoneHandoff: PhoneHandoff?

    public enum PhoneHandoff: String, Sendable, Codable { case live, finished }

    public init(
        id: UUID = UUID(), title: String, client: String? = nil, project: String? = nil, tags: [String] = [],
        date: Date, duration: TimeInterval = 0,
        mutedRanges: [MutedRange] = [], pausedRanges: [PausedRange] = [], gaps: [TranscriptGap] = [],
        speakers: [PersonID: SpeakerInfo] = [:], mergedSpeakers: [PersonID: PersonID] = [:], locale: String? = nil,
        sections: [SectionID]? = nil, state: State = .recording, completedSteps: Set<Step> = [], summaryFailure: String? = nil,
        titleIsAutomatic: Bool = false, attendees: [String] = [], nameNotes: [SpeakerNameNote] = []
    ) {
        self.id = id
        self.title = title
        self.client = client
        self.project = project
        self.tags = tags
        self.date = date
        self.duration = duration
        self.mutedRanges = mutedRanges
        self.pausedRanges = pausedRanges
        self.gaps = gaps
        self.speakers = speakers
        self.mergedSpeakers = mergedSpeakers
        self.locale = locale
        self.sections = sections
        self.state = state
        self.completedSteps = completedSteps
        self.summaryFailure = summaryFailure
        self.titleIsAutomatic = titleIsAutomatic
        self.attendees = attendees
        self.nameNotes = nameNotes
        self.phoneHandoff = nil
    }

    /// A recording shorter than this is a slip of the finger, not a meeting.
    public static let discardableBelow: TimeInterval = 60

    /// A stopped meeting that is too short to keep or has no transcript can be discarded without asking.
    /// - Parameter transcriptIsEmpty: it has no transcript segments (``MeetingStore/hasSegments(for:)``).
    public func isDiscardable(transcriptIsEmpty: Bool) -> Bool {
        guard state == .finished || state == .interrupted else { return false }
        return duration < Self.discardableBelow || transcriptIsEmpty
    }

    public var metadata: MeetingMetadata {
        get { MeetingMetadata(title: title, client: client, project: project, tags: tags) }
        set { (title, client, project, tags) = (newValue.title, newValue.client, newValue.project, newValue.tags) }
    }

    // Fields that came later decode with their default, so a `meeting.json` written before one still opens.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        client = try c.decodeIfPresent(String.self, forKey: .client)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        date = try c.decode(Date.self, forKey: .date)
        duration = try c.decode(TimeInterval.self, forKey: .duration)
        mutedRanges = try c.decodeIfPresent([MutedRange].self, forKey: .mutedRanges) ?? []
        pausedRanges = try c.decodeIfPresent([PausedRange].self, forKey: .pausedRanges) ?? []
        gaps = try c.decodeIfPresent([TranscriptGap].self, forKey: .gaps) ?? []
        speakers = try c.decodeIfPresent([PersonID: SpeakerInfo].self, forKey: .speakers) ?? [:]
        mergedSpeakers = try c.decodeIfPresent([PersonID: PersonID].self, forKey: .mergedSpeakers) ?? [:]
        locale = try c.decodeIfPresent(String.self, forKey: .locale)
        sections = try c.decodeIfPresent([SectionID].self, forKey: .sections)
        state = try c.decode(State.self, forKey: .state)
        completedSteps = try c.decodeIfPresent(Set<Step>.self, forKey: .completedSteps) ?? []
        summaryFailure = try c.decodeIfPresent(String.self, forKey: .summaryFailure)
        titleIsAutomatic = try c.decodeIfPresent(Bool.self, forKey: .titleIsAutomatic) ?? false
        attendees = try c.decodeIfPresent([String].self, forKey: .attendees) ?? []
        nameNotes = try c.decodeIfPresent([SpeakerNameNote].self, forKey: .nameNotes) ?? []
        phoneHandoff = try c.decodeIfPresent(PhoneHandoff.self, forKey: .phoneHandoff)
    }
}

import Foundation
import LegatoCore

/// Optional local matching of a meeting engine's speaker labels. The embedder takes 16 kHz mono samples.
/// A session keeps voice evidence until the final transcript drains.
///
/// The same ring of the last minute of the mix also keeps each track's loudness (``History``), so a Mac meeting can tell
/// the user's own segments while it records (``LiveUser``), by the rules the after-meeting cleanup uses
/// (``MeetingSelf``). That needs no embedder; the profile, when there is one, is compared through it.
public struct LiveMeetingSpeakers: Sendable {
    public typealias Embedder = @Sendable ([Float]) async throws -> [Float]
    /// The user's voice profile embeddings (normalized, of the embedder's model); empty without a profile.
    public typealias UserProfile = @Sendable () async -> [[Float]]

    static let sampleRate = 16_000
    static let frameSamples = Int(Double(sampleRate) * MeetingMixer.frameSeconds)
    // Two non-overlapping two-second excerpts corroborate a match. The model's two-second window
    // has measured Mac timings, and a short interjection stays with the provider's label.
    static let excerptSamples = 2 * sampleRate
    /// One excerpt's length and a little more, seconds, so rounding to samples still leaves a whole one.
    static let excerptSeconds = Double(excerptSamples) / Double(sampleRate) + 0.02
    static let historyFrames = Int(60 / MeetingMixer.frameSeconds)
    static let queuedExcerpts = 8
    static let speakerLimit = 32

    let minimumSimilarity: Float
    let minimumLead: Float
    let embed: Embedder
    let userProfile: UserProfile

    public init(minimumSimilarity: Float, minimumLead: Float, userProfile: @escaping UserProfile = { [] }, embed: @escaping Embedder) {
        self.minimumSimilarity = minimumSimilarity
        self.minimumLead = minimumLead
        self.userProfile = userProfile
        self.embed = embed
    }

    struct Excerpt: Sendable {
        let person: PersonID
        let range: Range<Int>
        let frames: [[Float]]
        /// Set for an excerpt compared with the user's profile instead (``LiveUser``): the live label it was heard under.
        var userCheck: String?
        /// For a comparison of particular segments (``LiveUser/wantsSegmentScore(_:side:)``): those segments.
        var segments: [UUID] = []

        func samples() -> [Float] {
            let skip = range.lowerBound % frameSamples
            return Array(frames.flatMap { $0 }.dropFirst(skip).prefix(range.count))
        }
    }

    struct Evidence: Sendable {
        let range: Range<Int>
        let vector: [Float]

        func similarity(to other: Self) -> Float {
            guard !range.overlaps(other.range), vector.count == other.vector.count else { return -.infinity }
            return SpeakerClustering.dot(vector, other.vector)
        }
    }

    struct Profile: Sendable {
        var excerpts: [Evidence] = []
        var scheduledThrough = 0

        var confirmed: Bool { excerpts.count == 2 }

        mutating func record(_ evidence: Evidence, minimumSimilarity: Float) {
            guard !confirmed else { return }
            if let first = excerpts.first, first.similarity(to: evidence) >= minimumSimilarity {
                excerpts.append(evidence)
            } else {
                excerpts = [evidence]
            }
        }

        /// Both samples must match both samples of the other speaker, so one contaminated turn
        /// cannot invent a match. A partially sampled speaker can still make a match ambiguous.
        func similarity(to other: Self) -> Float {
            excerpts.flatMap { sample in other.excerpts.map { sample.similarity(to: $0) } }.min() ?? -.infinity
        }
    }

    struct History {
        private var frames = [[Float]](repeating: [], count: historyFrames)
        /// Each source's part of the frame (``MeetingMixer/Levels``), in ``TrackEnergy/frame``s.
        private var levels = [MeetingMixer.Levels](repeating: [:], count: historyFrames)
        private var end = 0
        private var delivered = 0

        mutating func append(_ samples: [Float], levels frameLevels: MeetingMixer.Levels = [:]) {
            frames[end % frames.count] = samples
            levels[end % levels.count] = frameLevels
            // The mix is uniform except that its final flush may deliver a shorter frame.
            delivered = end * frameSamples + samples.count
            end += 1
        }

        /// Which track the span of the mix is clearly louder on (``MeetingSelf/side(micPower:systemPower:)``), from the
        /// level frames it covers (at least the one of its middle, as ``TrackEnergy/meanPower(from:to:)``); nil when
        /// any of them has left the ring or not arrived yet.
        func side(from start: TimeInterval, to end: TimeInterval) -> MeetingSelf.Side? {
            let perFrame = Int((MeetingMixer.frameSeconds / TrackEnergy.frame).rounded())
            var first = Int((min(start, end) / TrackEnergy.frame).rounded(.down))
            var last = Int((max(start, end) / TrackEnergy.frame).rounded(.up)) - 1
            if last < first {
                first = Int(((start + end) / 2 / TrackEnergy.frame).rounded(.down))
                last = first
            }
            guard first >= max(0, self.end - frames.count) * perFrame, last < self.end * perFrame else { return nil }
            func mean(_ stream: TranscriptEvent.Stream) -> Float {
                var sum: Float = 0
                for index in first...last {
                    let row = levels[(index / perFrame) % levels.count][stream] ?? []
                    sum += row.indices.contains(index % perFrame) ? row[index % perFrame] : 0
                }
                return sum / Float(last - first + 1)
            }
            return MeetingSelf.side(micPower: mean(.mic), systemPower: mean(.system))
        }

        /// Only complete excerpts contained by the provider's range and still in the ring.
        func excerpts(for person: PersonID, in range: Range<TimeInterval>, after scheduledThrough: Int) -> [Excerpt] {
            let retained = max(max(0, end - frames.count) * frameSamples, scheduledThrough)
            let rate = Double(sampleRate)
            let startTime = max(range.lowerBound, Double(retained) / rate)
            let endTime = min(range.upperBound, Double(delivered) / rate)
            guard startTime.isFinite, endTime.isFinite, endTime > startTime else { return [] }
            let first = max(retained, Int((startTime * rate).rounded()))
            let last = min(delivered, Int((endTime * rate).rounded()))
            let count = min(2, (last - first) / excerptSamples)
            return (0..<count).map { offset in
                let lower = first + offset * excerptSamples
                let upper = lower + excerptSamples
                let indices = lower / frameSamples...(upper - 1) / frameSamples
                return Excerpt(person: person, range: lower..<upper, frames: indices.map { frames[$0 % frames.count] })
            }
        }
    }

    struct Tracker {
        /// Nil: only the tracks' loudness is kept (no embedder to match labels with).
        private let settings: LiveMeetingSpeakers?
        private var history = History()
        private var profiles: [PersonID: Profile] = [:]

        init(settings: LiveMeetingSpeakers?) { self.settings = settings }

        mutating func append(_ samples: [Float], levels: MeetingMixer.Levels = [:]) { history.append(samples, levels: levels) }

        /// Which track the segment is on (``MeetingSelf/side(of:minimumWords:side:)``), while its audio is in the ring.
        func side(of segment: MeetingSegment) -> MeetingSelf.Side? {
            MeetingSelf.side(of: segment) { history.side(from: $0, to: $1) }
        }

        /// One excerpt of `range` to compare with the user's profile, heard under `label`: its start, or for `segments`
        /// its end (the newest of them, which the comparison decides).
        func userExcerpt(label: String, in range: Range<TimeInterval>, segments: [UUID] = []) -> Excerpt? {
            var range = range
            if !segments.isEmpty {
                range = max(range.lowerBound, range.upperBound - excerptSeconds)..<range.upperBound
            }
            guard var excerpt = history.excerpts(for: "", in: range, after: 0).first else { return nil }
            excerpt.userCheck = label
            excerpt.segments = segments
            return excerpt
        }

        mutating func excerpts(for person: PersonID, in range: Range<TimeInterval>) -> [Excerpt] {
            guard settings != nil, profiles[person] != nil || profiles.count < speakerLimit else { return [] }
            var profile = profiles[person] ?? Profile()
            guard !profile.confirmed else { return [] }
            let excerpts = history.excerpts(for: person, in: range, after: profile.scheduledThrough)
            if let last = excerpts.last {
                profile.scheduledThrough = last.range.upperBound
                profiles[person] = profile
            }
            return excerpts
        }

        mutating func record(_ evidence: Evidence, for person: PersonID, directory: SpeakerDirectory) -> SpeakerDirectory.Merge? {
            guard let settings, var profile = profiles[person], !profile.confirmed else { return nil }
            profile.record(evidence, minimumSimilarity: settings.minimumSimilarity)
            profiles[person] = profile
            guard profile.confirmed else { return nil }
            let matches = profiles.filter { $0.key != person }.map { id, other in
                (id: id, score: profile.similarity(to: other), confirmed: other.confirmed)
            }.sorted { $0.score > $1.score }
            guard let best = matches.first, best.confirmed, best.score >= settings.minimumSimilarity,
                  best.score - (matches.dropFirst().first?.score ?? -.infinity) >= settings.minimumLead
            else { return nil }
            return directory.automaticMerge(person, best.id)
        }

        mutating func forget(_ person: PersonID) { profiles.removeValue(forKey: person) }
    }

    /// Which live segments of a Mac meeting (the microphone and the system audio both recorded) are the user's, by the
    /// after-meeting cleanup's rules (``MeetingSelf/isUser(side:similarity:alone:)``): a segment whose words are loud on
    /// the microphone (``MeetingSelf/side(of:minimumWords:side:)``), or one on neither track under a live label whose
    /// words so far are mostly the microphone's. With a voice profile, each label's speech that is not loud on the system
    /// audio is compared with it (up to ``MeetingSelf/profileStretches`` excerpts). A label that does not match is
    /// someone else on the microphone, and from then on microphone speech is the user's only under a label that
    /// matches. Speech about as loud on both tracks (a call on the speakers echoing into the microphone) is the user's
    /// when its label matches, from the first comparison on. Without a profile, the tracks alone decide.
    ///
    /// A live label can hold two voices (the engine gave the user and someone else one label), so where the tracks
    /// cannot place a segment, or its label is mixed (words loud on the system audio and others not), a segment long
    /// enough to compare (``LiveMeetingSpeakers/excerptSamples``, with the label's segments right before it, ``joinGap``)
    /// is compared with the profile on its own, and that comparison decides it (``wantsSegmentScore(_:side:)``). So is
    /// one loud on the system audio until a label is mostly the microphone's: where the user's voice leaks onto the
    /// system audio (the test VM) the tracks cannot be trusted to rule it out.
    struct LiveUser: Sendable {
        /// A label is someone else on the microphone once this many of its excerpts were compared. An estimate: one
        /// two-second excerpt can score low against a profile from another microphone.
        static let roomVoiceScores = 2
        /// Segments of one label this close, seconds, are compared together: the engine cuts one spoken sentence into
        /// several (UAT 2026-12-03: 1.5 s + 1.5 s, 0.24 s apart; 0.24 s + 1.8 s, 0.48 s apart). An estimate.
        static let joinGap: TimeInterval = 0.6
        /// The engine's segment edges are loose: a run this much short of one excerpt, seconds, is compared with the
        /// quiet before it (UAT 2026-12-03: "Saturday works well for me as well." timed 1.92 s). An estimate.
        static let edgePad: TimeInterval = 0.3

        struct Label: Sendable {
            var mic = 0
            var system = 0
            /// Words on neither track.
            var unplaced = 0
            var scores: [Float] = []

            /// Words loud on the system audio and others not: two voices, or the user's leaking onto both tracks.
            var isMixed: Bool { system > 0 && mic + unplaced > 0 }
        }

        private(set) var labels: [String: Label] = [:]
        /// Segments compared with the profile on their own, and their similarity.
        private(set) var segmentScores: [UUID: Float] = [:]

        /// Counts the segment's words for the side it is on.
        mutating func record(label: String, side: MeetingSelf.Side?, words: Int) {
            switch side {
            case .mic?: labels[label, default: Label()].mic += words
            case .system?: labels[label, default: Label()].system += words
            case nil: labels[label, default: Label()].unplaced += words
            }
        }

        /// The label's words so far are mostly the microphone's (``MeetingSelf/dominant(mic:system:minimumWords:)``).
        func isMostlyUser(_ label: String) -> Bool {
            guard let counts = labels[label] else { return false }
            return MeetingSelf.dominant(mic: counts.mic, system: counts.system) == .mic
        }

        /// The mean similarity of the label's compared excerpts to the profile; nil when none was compared.
        func similarity(_ label: String) -> Float? {
            guard let scores = labels[label]?.scores, !scores.isEmpty else { return nil }
            return scores.reduce(0, +) / Float(scores.count)
        }

        /// The label was compared often enough and does not sound like the user.
        func isRoomVoice(_ label: String) -> Bool {
            guard let count = labels[label]?.scores.count, count >= Self.roomVoiceScores, let similarity = similarity(label) else { return false }
            return similarity < MeetingSelf.profileThreshold
        }

        /// The tracks have placed the user: some label's words are mostly the microphone's. Until then speech loud on
        /// the system audio may still be the user's leaking onto it (the test VM), and the profile is asked.
        var tracksPlaceUser: Bool { labels.keys.contains(where: isMostlyUser) }

        /// Whether a segment heard under `label`, on `side`, is the user's. One on neither track counts as the
        /// microphone's under a label that is mostly the user's; otherwise the profile decides it.
        /// A `segment` compared on its own is decided by that comparison and its own track; one loud on the system
        /// audio by the comparison alone while the tracks have not placed the user (``tracksPlaceUser``).
        func isUser(label: String, side: MeetingSelf.Side?, segment: UUID? = nil) -> Bool {
            let alone = !labels.keys.contains(where: isRoomVoice)
            if let segment, let own = segmentScores[segment] {
                let placed = side == .system && !tracksPlaceUser ? nil : side
                return MeetingSelf.isUser(side: placed, similarity: own, alone: alone)
            }
            let placed = side ?? (isMostlyUser(label) ? .mic : nil)
            return MeetingSelf.isUser(side: placed, similarity: similarity(label), alone: alone)
        }

        /// The segment was compared with the profile on its own.
        func hasOwnScore(_ segment: UUID) -> Bool { segmentScores[segment] != nil }

        /// A segment on `side` under `label` is to be compared on its own whenever the tracks do not clearly place it on
        /// the microphone's side: on neither track, on the microphone under a mixed label, or loud on the system audio
        /// while the tracks have not placed the user (``tracksPlaceUser``). Once they have, system speech is someone
        /// else's and costs no comparison.
        func wantsSegmentScore(_ label: String, side: MeetingSelf.Side?) -> Bool {
            switch side {
            case nil: true
            case .mic?: labels[label]?.isMixed == true
            case .system?: !tracksPlaceUser
            }
        }

        /// A segment on `side` under `label` is worth comparing with the profile: it is not loud on the system audio,
        /// and the label has fewer than ``MeetingSelf/profileStretches`` comparisons.
        func wantsScore(_ label: String, side: MeetingSelf.Side?) -> Bool {
            side != .system && (labels[label]?.scores.count ?? 0) < MeetingSelf.profileStretches
        }

        /// Records a comparison of the label's speech with the profile: of `segments` on their own, and of the label
        /// while it has fewer than ``MeetingSelf/profileStretches``. Returns whether the label's similarity changed.
        @discardableResult
        mutating func score(_ value: Float, label: String, segments: [UUID] = []) -> Bool {
            for segment in segments { segmentScores[segment] = value }
            guard segments.isEmpty || (labels[label]?.scores.count ?? 0) < MeetingSelf.profileStretches else { return false }
            labels[label, default: Label()].scores.append(value)
            return true
        }
    }
}

import Foundation

/// The loudness of one recorded track over time: mean power per 20 ms frame (the same frames as ``SpeakerTimeline``).
/// The Mac records the microphone and the system audio apart, so comparing the two says which side a word came from.
public struct TrackEnergy: Sendable, Equatable, Codable {
    public static let frame: TimeInterval = SpeakerTimeline.frame

    /// Mean squared sample per frame.
    public private(set) var power: [Float]
    private var pendingSum: Float = 0
    private var pendingCount = 0
    private let samplesPerFrame: Int

    public init(sampleRate: Double = 16_000, power: [Float] = []) {
        samplesPerFrame = max(1, Int((sampleRate * Self.frame).rounded()))
        self.power = power
    }

    /// Adds the next samples of the track (in order, from the meeting's start).
    public mutating func append(_ samples: [Float]) {
        for sample in samples {
            pendingSum += sample * sample
            pendingCount += 1
            if pendingCount == samplesPerFrame {
                power.append(pendingSum / Float(samplesPerFrame))
                pendingSum = 0
                pendingCount = 0
            }
        }
    }

    /// Mean power from `start` to `end` (at least the frame of its middle); 0 outside the track.
    public func meanPower(from start: TimeInterval, to end: TimeInterval) -> Float {
        guard !power.isEmpty else { return 0 }
        var first = Int((min(start, end) / Self.frame).rounded(.down)), last = Int((max(start, end) / Self.frame).rounded(.up)) - 1
        if last < first {
            first = Int(((start + end) / 2 / Self.frame).rounded(.down))
            last = first
        }
        first = max(0, first)
        last = min(power.count - 1, last)
        guard first <= last else { return 0 }
        return power[first...last].reduce(0, +) / Float(last - first + 1)
    }
}

/// Finds the user among a meeting's voices: on the Mac from which track a voice is loud on and the voice profile, on the
/// iPhone (one microphone) from the profile alone. Only the user who records is ever recognised.
public enum MeetingSelf {
    /// Which recorded track a word is clearly louder on.
    public enum Side: String, Sendable, Equatable, Codable { case mic, system }

    /// One track must be this many dB louder than the other for a word to count as its side. An estimate: echo that
    /// leaks from the speakers into the microphone is quieter than this, the user's own voice far louder.
    public static let dominanceDB: Float = 10
    /// The louder track must reach this level (dBFS) for the word to count at all. An estimate.
    public static let floorDB: Float = -55
    /// A voice is the microphone's when at least this share of its decided words are. An estimate.
    public static let micShare: Double = 0.8
    /// …and when it has at least this many of them. An estimate.
    public static let minimumWords = 5
    /// A voice matches the user's profile at this cosine similarity (best of the user's profiles). Measured under
    /// ReDimNet2-B3 (#365) on four Mac meetings against the owner's iPhone profiles: the owner's meeting voice scored
    /// 0.66–0.79, other people on the same microphone 0.11–0.29.
    public static let profileThreshold: Float = 0.45
    /// A voice is compared with the profile over up to this many stretches of its speech, and the scores averaged.
    public static let profileStretches = 3

    /// Which track the word is clearly louder on, from the mean power of each over the word; nil when neither is.
    public static func side(micPower: Float, systemPower: Float) -> Side? {
        let mic = decibels(micPower), system = decibels(systemPower)
        guard max(mic, system) >= floorDB else { return nil }
        if mic - system >= dominanceDB { return .mic }
        if system - mic >= dominanceDB { return .system }
        return nil
    }

    /// A live segment is judged on its own words, so one decided word can be enough (``dominant(mic:system:minimumWords:)``
    /// still asks ``micShare`` of the decided ones). An estimate: a two-word "Ja, genau" from the user is loud on the
    /// microphone throughout, and a segment none of whose words is decided keeps the live engine's speaker.
    public static let minimumSegmentWords = 1

    /// The spans a transcript's speech is judged by: each timed word, else the whole segment. The after-meeting cleanup
    /// judges voices by them, the live session each segment.
    public static func units(of segments: [MeetingSegment]) -> [(start: TimeInterval, end: TimeInterval, segment: Int)] {
        segments.enumerated().flatMap { index, segment -> [(start: TimeInterval, end: TimeInterval, segment: Int)] in
            if let words = segment.words, !words.isEmpty { return words.map { ($0.start, $0.end, index) } }
            return [(segment.start, segment.end, index)]
        }
    }

    /// The side most of some speech's decided words are on: at least ``micShare`` of them and at least `minimumWords`.
    /// Nil when neither side holds that much. The one rule for a voice after the meeting and a segment while recording.
    public static func dominant(mic: Int, system: Int, minimumWords: Int = minimumWords) -> Side? {
        let decided = Double(mic + system)
        if mic >= minimumWords, Double(mic) >= micShare * decided { return .mic }
        if system >= minimumWords, Double(system) >= micShare * decided { return .system }
        return nil
    }

    /// ``dominant(mic:system:minimumWords:)`` over the decided words' sides.
    public static func dominant(_ sides: [Side], minimumWords: Int = minimumWords) -> Side? {
        let mic = sides.filter { $0 == .mic }.count
        return dominant(mic: mic, system: sides.count - mic, minimumWords: minimumWords)
    }

    /// Which side a stretch of the transcript (its timed words, else the segment) is on, by ``side(micPower:systemPower:)``
    /// over each of its units; `side` reads the tracks over a span of the mix.
    public static func side(
        of segment: MeetingSegment, minimumWords: Int = minimumSegmentWords, side: (TimeInterval, TimeInterval) -> Side?
    ) -> Side? {
        dominant(units(of: [segment]).compactMap { side($0.start, $0.end) }, minimumWords: minimumWords)
    }

    /// The voice's decided words are mostly the microphone's.
    public static func isMicDominant(_ sides: [Side]) -> Bool { dominant(sides) == .mic }

    /// Whether speech is the user's. Speech loud on the system audio never is. Speech loud on the microphone is when it
    /// is the only speech there (`alone`): the tracks decide, as a profile recorded on another microphone can score low
    /// against the user's own meeting voice; with company on the microphone (people in the room) its `similarity` to the
    /// profile must reach ``profileThreshold``. Speech the tracks cannot place (`side` nil: about as loud on both, as
    /// when the far end plays through the speakers into the microphone, or the meeting has one track only, the iPhone)
    /// is the user's when its similarity reaches ``profileThreshold``: the profile alone decides. The after-meeting
    /// cleanup asks it per voice (``user(sides:similarity:)``), the live session per segment.
    public static func isUser(side: Side?, similarity: Float?, alone: Bool) -> Bool {
        let matches = (similarity ?? -.infinity) >= profileThreshold
        switch side {
        case .system?: return false
        case .mic?: return alone || matches
        case nil: return matches
        }
    }

    /// Which voice is the user, if any.
    /// - Parameters:
    ///   - sides: per voice, the track most of its decided words are on (``dominant(_:minimumWords:)``); a voice the
    ///     tracks cannot place is missing. Nil when the meeting has one track only (the iPhone).
    ///   - similarity: per voice, its similarity to the user's voice profile; nil without a profile.
    /// - Returns: with two tracks the only microphone voice; otherwise, of the voices
    ///   ``isUser(side:similarity:alone:)`` accepts, the one that best matches the profile (people in the room, the
    ///   user's voice about as loud on both tracks, or one track). Nil when nothing qualifies.
    public static func user(sides: [Int: Side]?, similarity: [Int: Float]?) -> Int? {
        let mic = (sides ?? [:]).filter { $0.value == .mic }.map(\.key)
        if mic.count == 1 { return mic[0] }
        let voices = Set(mic).union((similarity ?? [:]).keys)
        let users = voices.filter { isUser(side: sides?[$0], similarity: similarity?[$0], alone: false) }
        return users.max { (similarity?[$0] ?? -.infinity, -$0) < (similarity?[$1] ?? -.infinity, -$1) }
    }

    public static func decibels(_ power: Float) -> Float { 10 * log10(max(power, 1e-12)) }
}

import Foundation
import LegatoAudio
import LegatoCore
import LegatoMeetings
import LegatoVoiceIdentity

/// The after-meeting speaker cleanup, as the after-stop chain and the replay command call it.
public protocol MeetingSpeakerCleaning: Sendable {
    func beginRecording(id: UUID, folder: URL) async
    func discardRecording(id: UUID) async
    /// Finds the meeting's voices and the user among them from its recordings in `folder`. Saves nothing.
    func analyze(meeting: Meeting, segments: [MeetingSegment], folder: URL) async throws -> SpeakerAnalysis
}

public extension MeetingSpeakerCleaning {
    func beginRecording(id: UUID, folder: URL) async {}
    func discardRecording(id: UUID) async {}
}

public enum MeetingSpeakerCleanupError: LocalizedError, Sendable, Equatable {
    case noRecording
    public var errorDescription: String? {
        switch self {
        case .noRecording: "The meeting has no recording to check its speakers against."
        }
    }
}

/// What the cleanup found in a meeting's recordings. Only in memory: no embedding is kept in it, only who speaks when,
/// the tracks' loudness and how much each voice resembles the user's profile.
public struct SpeakerAnalysis: Sendable, Codable {
    public struct EmbeddingCounts: Sendable, Codable {
        public let reliable: Int
        public let weak: Int
        public let guessed: Int
        public let unplaced: Int
    }

    public var timeline: SpeakerTimeline
    /// The voice that is the user, if one was found.
    public var user: Int?
    /// Per voice, the track most of its decided words are on (``MeetingSelf/dominant(_:minimumWords:)``); a voice the
    /// tracks cannot place is missing. Nil without both usable tracks (the iPhone).
    public var sides: [Int: MeetingSelf.Side]?
    /// Per checked voice, its similarity to the user's profile; nil without a usable profile.
    public var similarity: [Int: Float]?
    /// How alike the voices sound: the cosine similarity of their centroids, `[voice][voice]`.
    public var voiceSimilarity: [[Float]]
    public var audioSeconds: TimeInterval
    /// How long the analysis took, seconds, and the parts of it in the segmentation model and the voice embeddings.
    public var runSeconds: TimeInterval
    public var segmentationSeconds: TimeInterval
    public var embeddingSeconds: TimeInterval
    public var windows: Int
    /// Local speakers embedded reliably, from little speech, placed by their surroundings, left out.
    public var embedded: EmbeddingCounts
    /// Loudness of the microphone and the system audio and where each sits against the mix, when the meeting recorded
    /// both (``MeetingTracks``); not used for deciding when they could not be lined up with the mix.
    public var tracks: MeetingTracks?

    public init(
        timeline: SpeakerTimeline, user: Int? = nil, sides: [Int: MeetingSelf.Side]? = nil, similarity: [Int: Float]? = nil,
        voiceSimilarity: [[Float]] = [], audioSeconds: TimeInterval = 0, runSeconds: TimeInterval = 0, segmentationSeconds: TimeInterval = 0,
        embeddingSeconds: TimeInterval = 0, windows: Int = 0,
        embedded: (reliable: Int, weak: Int, guessed: Int, unplaced: Int) = (0, 0, 0, 0),
        tracks: MeetingTracks? = nil
    ) {
        self.timeline = timeline
        self.user = user
        self.sides = sides
        self.similarity = similarity
        self.voiceSimilarity = voiceSimilarity
        self.audioSeconds = audioSeconds
        self.runSeconds = runSeconds
        self.segmentationSeconds = segmentationSeconds
        self.embeddingSeconds = embeddingSeconds
        self.windows = windows
        self.embedded = EmbeddingCounts(
            reliable: embedded.reliable, weak: embedded.weak, guessed: embedded.guessed, unplaced: embedded.unplaced)
        self.tracks = tracks
    }

    /// Per voice, whether it is the microphone's (``sides``); nil without both usable tracks.
    public var micDominant: [Int: Bool]? {
        sides.map { sides in Dictionary(uniqueKeysWithValues: (0..<timeline.clusterCount).map { ($0, sides[$0] == .mic) }) }
    }

    /// What the user was looked for by, numbers only: each voice's track and profile similarity, e.g.
    /// `v0 system 0.31, v1 neither 0.52`; "no profile" when none was compared.
    public var userEvidence: String {
        let voices = (0..<timeline.clusterCount).map { voice in
            let side = sides.map { $0[voice].map(\.rawValue) ?? "neither" } ?? "one track"
            let score = similarity?[voice].map { String(format: " %.2f", $0) } ?? ""
            return "v\(voice) \(side)\(score)"
        }
        return voices.joined(separator: ", ") + (similarity == nil ? "; no profile" : "")
    }

    /// The segments and people after the cleanup (``SpeakerReassignment``).
    public func apply(to segments: [MeetingSegment], directory: SpeakerDirectory) -> SpeakerReassignment.Result {
        SpeakerReassignment.apply(timeline, user: user, to: segments, directory: directory, evidence: evidence)
    }

    /// The tracks and how alike the voices sound, for ``SpeakerReassignment``.
    public var evidence: SpeakerReassignment.Evidence {
        var side: (@Sendable (TimeInterval, TimeInterval) -> MeetingSelf.Side?)?
        if let tracks, tracks.isUsable { side = { tracks.side(from: $0, to: $1) } }
        return SpeakerReassignment.Evidence(side: side, micDominant: micDominant, voiceSimilarity: voiceSimilarity)
    }

    /// Which track a span of the mix is clearly louder on; nil without both usable tracks, where they cannot be lined up
    /// with the mix, or when neither is.
    public func side(from start: TimeInterval, to end: TimeInterval) -> MeetingSelf.Side? {
        tracks?.side(from: start, to: end)
    }
}

/// Diarizes the meeting's mix on the device (``MeetingDiarizer``) and finds the user: on the Mac a voice that is loud on
/// the microphone and not on the system audio (the profile decides between several such voices); on the iPhone the voice
/// that matches the profile. Downloads the segmentation and voice models when they are missing.
public struct MeetingSpeakerCleanup: MeetingSpeakerCleaning {
    /// Solo speech compared with the profile per voice: up to ``MeetingSelf/profileStretches`` stretches of at least
    /// this long, seconds, each cut to ``profileStretchCap``.
    static let profileStretchMinimum: TimeInterval = 1
    static let profileStretchCap: TimeInterval = 10
    /// On the iPhone every voice with this much solo speech is compared, seconds.
    static let profileVoiceMinimum: TimeInterval = 3

    let voice: VoiceIdentityService
    let segmentation: SpeakerSegmentationModel
    let threshold: Float
    let usesProfile: Bool

    /// - Parameters:
    ///   - threshold: the cosine similarity at which two stretches are one voice (``SpeakerClustering``).
    ///   - usesProfile: false ignores the voice profile, as if there were none (the replay command, to measure).
    public init(
        voice: VoiceIdentityService = .shared, segmentation: SpeakerSegmentationModel = SpeakerSegmentationModel(),
        threshold: Float = SpeakerClustering.defaultThreshold, usesProfile: Bool = true
    ) {
        self.voice = voice
        self.segmentation = segmentation
        self.threshold = threshold
        self.usesProfile = usesProfile
    }

    public func analyze(meeting: Meeting, segments: [MeetingSegment], folder: URL) async throws -> SpeakerAnalysis {
        let tracks = MeetingAudioWriter(folder: folder)
        guard let mixURL = tracks.recordingURL(of: .mixed) else { throw MeetingSpeakerCleanupError.noRecording }
        try await prepare()
        let began = ContinuousClock.now
        let diarization = try await diarizer.run(mix: mixURL)
        return try await analyze(diarization, segments: segments, tracks: tracks, mixURL: mixURL, began: began)
    }

    var diarizer: MeetingDiarizer {
        var options = MeetingDiarizer.Options()
        options.threshold = threshold
        return MeetingDiarizer(segmentation: segmentation, voice: voice, options: options)
    }

    func prepare() async throws {
        try await segmentation.prepare()
        try await voice.prepareModels()
    }

    func analyze(
        _ diarization: MeetingDiarizer.Output, segments: [MeetingSegment], tracks: MeetingAudioWriter,
        mixURL: URL, began: ContinuousClock.Instant
    ) async throws -> SpeakerAnalysis {
        let timeline = diarization.timeline

        // Mac: which track each word is loud on, read where each track has it.
        let recorded = try Self.tracks(tracks, mixURL: mixURL)
        var voiceSides: [Int: MeetingSelf.Side]?
        if let recorded, recorded.isUsable {
            var sides: [Int: [MeetingSelf.Side]] = [:]
            for unit in MeetingSelf.units(of: segments) {
                let scores = timeline.scores(from: unit.start, to: unit.end)
                guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0,
                    let side = recorded.side(from: unit.start, to: unit.end)
                else { continue }
                sides[best, default: []].append(side)
            }
            voiceSides = sides.compactMapValues { MeetingSelf.dominant($0) }
        }

        // The profile, for the voices that could be the user: on the Mac every voice not loud on the system audio (one
        // the tracks cannot place may be the user's voice about as loud on both, as with a call on the speakers).
        var similarity: [Int: Float]?
        if usesProfile, await voice.hasProfile, (try? await voice.requireReady()) != nil {
            let candidates: [Int]
            if let voiceSides {
                candidates = (0..<timeline.clusterCount).filter { voiceSides[$0] != .system }
            } else {
                let seconds = diarization.soloSpeech.map { $0.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
                candidates = seconds.indices.filter { seconds[$0] >= Self.profileVoiceMinimum }
            }
            var found: [Int: Float] = [:]
            let reader = try MeetingTrackReader(url: mixURL)
            for voiceIndex in candidates {
                var scores: [Float] = []
                for stretch in diarization.soloSpeech[voiceIndex].prefix(MeetingSelf.profileStretches)
                where stretch.upperBound - stretch.lowerBound >= Self.profileStretchMinimum {
                    let end = min(stretch.upperBound, stretch.lowerBound + Self.profileStretchCap)
                    let samples = try reader.samples(in: stretch.lowerBound..<end)
                    if let score = try? await voice.similarity(samples: samples) { scores.append(score) }
                }
                if !scores.isEmpty { found[voiceIndex] = scores.reduce(0, +) / Float(scores.count) }
            }
            similarity = found
        }

        let user = MeetingSelf.user(sides: voiceSides, similarity: similarity)
        return SpeakerAnalysis(
            timeline: timeline, user: user, sides: voiceSides, similarity: similarity,
            voiceSimilarity: diarization.voiceSimilarity, audioSeconds: diarization.audioSeconds,
            runSeconds: Self.seconds(ContinuousClock.now - began), segmentationSeconds: Self.seconds(diarization.segmentationTime),
            embeddingSeconds: Self.seconds(diarization.embeddingTime), windows: diarization.windows,
            embedded: (diarization.reliable, diarization.weak, diarization.guessed, diarization.unplaced),
            tracks: recorded)
    }

    /// The microphone and system-audio tracks, lined up with the mix; nil unless the meeting recorded both.
    static func tracks(_ tracks: MeetingAudioWriter, mixURL: URL) throws -> MeetingTracks? {
        guard let systemURL = tracks.recordingURL(of: .system), let micURL = tracks.recordingURL(of: .mic) else { return nil }
        return MeetingTracks(mic: try energy(of: micURL), system: try energy(of: systemURL), mix: try energy(of: mixURL))
    }

    private static func energy(of url: URL) throws -> TrackEnergy {
        let reader = try MeetingTrackReader(url: url)
        var energy = TrackEnergy(sampleRate: MeetingTrackReader.sampleRate)
        while true {
            let block = try reader.next()
            if block.isEmpty { break }
            energy.append(block)
        }
        return energy
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

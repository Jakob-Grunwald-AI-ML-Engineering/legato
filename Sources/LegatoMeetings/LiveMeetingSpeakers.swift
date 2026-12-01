import Foundation
import LegatoCore

/// Optional local matching of a meeting engine's speaker labels. The embedder takes 16 kHz mono samples.
/// A session keeps voice evidence until the final transcript drains.
public struct LiveMeetingSpeakers: Sendable {
    public typealias Embedder = @Sendable ([Float]) async throws -> [Float]

    static let sampleRate = 16_000
    static let frameSamples = Int(Double(sampleRate) * MeetingMixer.frameSeconds)
    // Two non-overlapping two-second excerpts corroborate a match. The model's two-second window
    // has measured Mac timings, and a short interjection stays with the provider's label.
    static let excerptSamples = 2 * sampleRate
    static let historyFrames = Int(60 / MeetingMixer.frameSeconds)
    static let queuedExcerpts = 8
    static let speakerLimit = 32

    let minimumSimilarity: Float
    let minimumLead: Float
    let embed: Embedder

    public init(minimumSimilarity: Float, minimumLead: Float, embed: @escaping Embedder) {
        self.minimumSimilarity = minimumSimilarity
        self.minimumLead = minimumLead
        self.embed = embed
    }

    struct Excerpt: Sendable {
        let person: PersonID
        let range: Range<Int>
        let frames: [[Float]]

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
        private var end = 0
        private var delivered = 0

        mutating func append(_ samples: [Float]) {
            frames[end % frames.count] = samples
            // The mix is uniform except that its final flush may deliver a shorter frame.
            delivered = end * frameSamples + samples.count
            end += 1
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
        private let settings: LiveMeetingSpeakers
        private var history = History()
        private var profiles: [PersonID: Profile] = [:]

        init(settings: LiveMeetingSpeakers) { self.settings = settings }

        mutating func append(_ samples: [Float]) { history.append(samples) }

        mutating func excerpts(for person: PersonID, in range: Range<TimeInterval>) -> [Excerpt] {
            guard profiles[person] != nil || profiles.count < speakerLimit else { return [] }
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
            guard var profile = profiles[person], !profile.confirmed else { return nil }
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
}

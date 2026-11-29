import Foundation

/// The background-voice filter's thresholds on the best cosine of a stretch of speech against the user's profiles.
/// A score at `admitScore` or above is the user; `rejectAfter` scores in a row below `rejectScore`, away from any
/// admitted speech, withhold the words. Anything between is admitted (the filter is recall-first).
public struct VoiceFilterPolicy: Sendable, Equatable, Codable {
    public var admitScore: Float
    public var rejectScore: Float
    public var rejectAfter: Int
    public init(admitScore: Float, rejectScore: Float, rejectAfter: Int) {
        self.admitScore = admitScore; self.rejectScore = rejectScore; self.rejectAfter = rejectAfter
    }
    /// The thresholds every user starts with (estimates from the first spike).
    public static let standard = VoiceFilterPolicy(admitScore: 0.45, rejectScore: 0.20, rejectAfter: 3)

    /// Rejection rises with the user's own voice: to the lowest cross floor of their settings less ``floorMargin``,
    /// never below the standard and never above ``highestRejectScore``. With no cross floor, the standard policy.
    /// Measured on one user's iPhone recordings: their voice in a setting with no profile of its own scored a
    /// 5th percentile of 0.28–0.39; a Japanese-language TV scored a median of 0.17–0.21 (p75 0.24–0.26).
    public static func personal(crossFloors: [Float]) -> VoiceFilterPolicy {
        guard let lowest = crossFloors.filter(\.isFinite).min() else { return .standard }
        let reject = min(highestRejectScore, max(standard.rejectScore, lowest - floorMargin))
        return VoiceFilterPolicy(admitScore: standard.admitScore, rejectScore: reject, rejectAfter: standard.rejectAfter)
    }
    /// An estimate: room below the user's weakest setting.
    public static let floorMargin: Float = 0.03
    /// An estimate: own-voice windows start to be withheld above it (0.35 cost 1–2 points of own words on the recordings above).
    public static let highestRejectScore: Float = 0.30
}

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
    /// The thresholds every user starts with. Measured under ReDimNet2-B3 (#365) by replaying one user's six iPhone
    /// settings (two with English YouTube, one with a Japanese TV) through this filter, own words being the sentence's
    /// words where the user read them: one score below 0.30 withholds, which kept 99.3% of own words and let 37% of
    /// background words through (three in a row: 99.5% and 69%).
    public static let standard = VoiceFilterPolicy(admitScore: 0.45, rejectScore: 0.30, rejectAfter: 1)

    /// Rejection rises with the user's own voice: to the lowest cross floor of their settings less ``floorMargin``,
    /// never below the standard and never above ``highestRejectScore``. With no cross floor, the standard policy.
    public static func personal(crossFloors: [Float]) -> VoiceFilterPolicy {
        guard let lowest = crossFloors.filter(\.isFinite).min() else { return .standard }
        let reject = min(highestRejectScore, max(standard.rejectScore, lowest - floorMargin))
        return VoiceFilterPolicy(admitScore: standard.admitScore, rejectScore: reject, rejectAfter: standard.rejectAfter)
    }
    /// An estimate: room below the user's weakest setting.
    public static let floorMargin: Float = 0.03
    /// Measured as ``standard``: 0.35 kept 99.3% of own words and let 30% of background through; at 0.40 own words
    /// started to go (98.6%).
    public static let highestRejectScore: Float = 0.35
}

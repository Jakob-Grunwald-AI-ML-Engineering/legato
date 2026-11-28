import Foundation

/// Whether Apple's on-device language model can clean dictation now, and why not in plain words. The on-device
/// engine reads it from the system (`SystemLanguageModel.availability`); Settings and the dictation notice show it.
public enum OnDeviceCleanupAvailability: Sendable, Equatable {
    case available
    case unavailable(Reason)

    public enum Reason: String, Sendable, Equatable {
        /// The device cannot run Apple Intelligence.
        case deviceNotEligible
        /// Apple Intelligence is turned off in System Settings / Settings.
        case appleIntelligenceOff
        /// The model is still downloading or preparing.
        case modelNotReady
        /// The system reported a reason this build does not know.
        case unknown

        /// One short sentence for Settings and notices.
        public var text: String {
            switch self {
            case .deviceNotEligible: "This device doesn't support Apple Intelligence."
            case .appleIntelligenceOff: "Apple Intelligence is turned off."
            case .modelNotReady: "Apple's on-device model is still downloading."
            case .unknown: "Apple's on-device model is unavailable."
            }
        }
    }

    public var isAvailable: Bool { self == .available }
    /// Why the model cannot be used; nil when it can.
    public var reason: String? {
        if case .unavailable(let reason) = self { return reason.text }
        return nil
    }
}

/// Why on-device cleanup did not produce a text. Every case lands the raw transcript with `notice`; none is retried
/// and none falls back to a cloud call (the user chose on-device).
public enum OnDeviceCleanupError: Error, Sendable, Equatable {
    case unavailable(OnDeviceCleanupAvailability.Reason)
    /// The model's safety guardrail (or a refusal) stopped the text.
    case guardrail
    /// Prompt and reply do not fit the model's context window, even without the rolling context.
    case contextTooLarge
    case unsupportedLanguage
    /// The system throttled the app (too many requests, or the app is in the background).
    case rateLimited
    /// The model's assets went away during the request.
    case assetsUnavailable
    /// The take (or whole draft) was not cleaned within the time the app waits for it.
    case timedOut
    /// The model's text changed the speaker's language or added a lead-in (`DictationCleanupGuard.drift`).
    case drifted(DictationCleanupGuard.Drift)
    /// Any other generation failure (decoding, concurrent requests, an unknown error).
    case failed

    /// A stable diagnostics code (no text).
    public var code: String {
        switch self {
        case .unavailable(let reason): "unavailable_\(reason.rawValue)"
        case .guardrail: "guardrail"
        case .contextTooLarge: "context_too_large"
        case .unsupportedLanguage: "unsupported_language"
        case .rateLimited: "rate_limited"
        case .assetsUnavailable: "assets_unavailable"
        case .timedOut: "timed_out"
        case .drifted(.language): "changed_language"
        case .drifted(.leadIn): "lead_in"
        case .failed: "failed"
        }
    }

    /// What the user sees: the words went in as heard, and why.
    public var notice: String {
        switch self {
        case .unavailable(let reason): "\(reason.text) Dictation is typed as heard. Choose a Claude model in Legato Settings to clean it."
        case .guardrail: "Apple's on-device model declined this text; it was typed as heard."
        case .contextTooLarge: "Too long for on-device cleanup; it was typed as heard."
        case .unsupportedLanguage: "On-device cleanup doesn't support this language; it was typed as heard."
        case .rateLimited: "On-device cleanup is busy; this text was typed as heard."
        case .assetsUnavailable: "Apple's on-device model isn't ready; this text was typed as heard."
        case .timedOut: "On-device cleanup took too long; this text was typed as heard."
        case .drifted(.language): "Apple's on-device model changed the language; this text was typed as heard."
        case .drifted(.leadIn): "Apple's on-device model added its own words; this text was typed as heard."
        case .failed: "On-device cleanup failed; this text was typed as heard."
        }
    }
}

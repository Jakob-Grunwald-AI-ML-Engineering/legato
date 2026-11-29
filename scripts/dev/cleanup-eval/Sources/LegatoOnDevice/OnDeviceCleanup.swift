import Foundation

/// Whether Apple's on-device language model can run now, and why not (`SystemLanguageModel.availability`).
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

        /// One short sentence for the eval's error.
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

/// Why on-device cleanup did not produce a text (the eval records `code`; the raw transcript is scored).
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
        case .failed: "failed"
        }
    }
}

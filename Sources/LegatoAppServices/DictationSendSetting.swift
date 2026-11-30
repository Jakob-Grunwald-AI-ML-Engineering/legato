import Foundation
import LegatoAgent

/// When dictated text is written to the field: as it is spoken (`live`), once per take (on
/// stop, or after a quiet pause).
/// Stored in `UserDefaults` (the Mac app's standard defaults; the iOS App Group, so keyboard and app agree) and
/// read live by the host.
public enum DictationSendSetting {
    public enum Mode: String, CaseIterable, Sendable { case onStop, afterPause, live }
    public static let modeKey = "dictation.send"
    /// What sends the words of an "As you speak" take on the iPhone (#313): the user's tap on the preview (`manual`, one cleaned
    /// piece per tap) or chunk mode (`sentence`, the stored value of the old "at each sentence end"): each pause cleans the
    /// words in the preview and shows them cleaned; the tap still sends them, as one piece (`LiveChunking`). Read once when a run
    /// starts.
    public enum LiveSend: String, CaseIterable, Sendable { case manual, sentence }
    public static let liveSendKey = "dictation.liveSend"
    public static let defaultLiveSend = LiveSend.manual
    /// The Mac draft's "Clean as I speak" is the same setting (`sentence`: on, `manual`: off, Magic cleans), on by default there.
    public static let macDefaultLiveSend = LiveSend.sentence
    /// Whether the mic key's Stop ends an "As you speak" take on the iPhone and sends what is left to the field (`true`), or
    /// pauses it (`false`, the default): the words stay in the preview, only its gestures (tap, swipe right, hold) send them, and
    /// the next start continues the take. Either `LiveSend`. Read when the take pauses.
    public static let pauseSendsKey = "dictation.pauseSends"
    public static let defaultPauseSends = false
    /// The one cleanup model (`CleanupSettings`): automatic passes, a tap or Magic, a hold or a spoken instruction, on both
    /// platforms (`haiku`, `sonnet`, `opus`; a Debug build may store its local pilot here, which Claude reads as the default).
    public static let cleanupModelKey = "dictation.cleanupModel"
    public static let pauseKey = "dictation.pause"
    public static let pauseRange: ClosedRange<Double> = 1.0...10.0
    public static let pauseStep = 1.0
    public static let defaultPause = 5.0
    public static let defaultMode = Mode.live
    public static let defaultCleanupModel = ModelChoice.haiku

    /// Clamped to the supported range and snapped to the step; unreadable values fall back to 5 s.
    public static func clampedPause(_ value: Double) -> Double {
        guard value.isFinite else { return defaultPause }
        let snapped = (value / pauseStep).rounded() * pauseStep
        return min(pauseRange.upperBound, max(pauseRange.lowerBound, snapped))
    }
    public static func mode(in defaults: UserDefaults = .standard) -> Mode {
        Mode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? defaultMode
    }
    public static func liveSend(in defaults: UserDefaults = .standard, default fallback: LiveSend = defaultLiveSend) -> LiveSend {
        LiveSend(rawValue: defaults.string(forKey: liveSendKey) ?? "") ?? fallback
    }
    /// The Mac draft cleans as the person speaks (chunk mode, `LiveChunkDriver`).
    public static func macCleansAsYouSpeak(in defaults: UserDefaults = .standard) -> Bool {
        liveSend(in: defaults, default: macDefaultLiveSend) == .sentence
    }
    public static func pauseSends(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: pauseSendsKey) as? Bool ?? defaultPauseSends
    }
    /// Haiku, Sonnet or Opus; anything else (a stale or unknown value, the local pilot) is the default.
    public static func cleanupModel(in defaults: UserDefaults = .standard) -> ModelChoice {
        let stored = defaults.string(forKey: cleanupModelKey).flatMap(ModelChoice.init(settingValue:))
        return stored ?? defaultCleanupModel
    }
    /// Once: the old Writing / Instruction model (`ComposerWritingSettings.legacyModelKey` in `legacy`) becomes the cleanup model
    /// in `defaults` when none is stored there; the old key is removed either way.
    public static func adoptLegacyModel(from legacy: UserDefaults, into defaults: UserDefaults) {
        guard let old = legacy.string(forKey: ComposerWritingSettings.legacyModelKey) else { return }
        if defaults.object(forKey: cleanupModelKey) == nil, let model = ModelChoice(rawValue: old) {
            defaults.set(model.settingValue, forKey: cleanupModelKey)
        }
        legacy.removeObject(forKey: ComposerWritingSettings.legacyModelKey)
    }
    public static func pause(in defaults: UserDefaults = .standard) -> Double {
        clampedPause(defaults.object(forKey: pauseKey) as? Double ?? defaultPause)
    }
}

public extension ModelChoice {
    /// The models the cleanup setting offers.
    static let cleanupChoices: [ModelChoice] = [.haiku, .sonnet, .opus]
    /// The stored setting value (`haiku`, `sonnet`, `opus`); nil for anything else.
    init?(settingValue: String) {
        switch settingValue {
        case "haiku": self = .haiku
        case "sonnet": self = .sonnet
        case "opus": self = .opus
        default: return nil
        }
    }
    var settingValue: String {
        switch self {
        case .haiku: "haiku"
        case .sonnet: "sonnet"
        case .opus: "opus"
        }
    }
    /// The name a settings picker shows.
    var displayName: String {
        switch self {
        case .haiku: "Haiku"
        case .sonnet: "Sonnet"
        case .opus: "Opus"
        }
    }
}

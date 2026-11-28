import Foundation
import LegatoAgent

/// When dictated text is written to the field: as it is spoken (`live`), once per take (on
/// stop, or after a quiet pause).
/// Stored in `UserDefaults` (the Mac app's standard defaults; the iOS App Group, so keyboard and app agree) and
/// read live by the host.
public enum DictationSendSetting {
    public enum Mode: String, CaseIterable, Sendable { case onStop, afterPause, live }
    public static let modeKey = "dictation.send"
    /// What sends the words of an "As you speak" take on the iPhone (#313): the user's tap on the preview (`manual`) or each
    /// finished sentence (`sentence`). Read once when a run starts.
    public enum LiveSend: String, CaseIterable, Sendable { case manual, sentence }
    public static let liveSendKey = "dictation.liveSend"
    public static let defaultLiveSend = LiveSend.manual
    /// Which engine cleans dictation (`DictationCleanupEngine`: `haiku`, `sonnet`, `on-device`). The key keeps its old
    /// name and values, so a stored `haiku` / `sonnet` means what it always did.
    public static let cleanupModelKey = "dictation.cleanupModel"
    public static let pauseKey = "dictation.pause"
    public static let pauseRange: ClosedRange<Double> = 1.0...10.0
    public static let pauseStep = 1.0
    public static let defaultPause = 5.0
    public static let defaultMode = Mode.live
    public static let defaultCleanupEngine = DictationCleanupEngine.claude(.haiku)
    public static var defaultCleanupModel: ModelChoice { defaultCleanupEngine.claudeModel ?? .haiku }

    /// Clamped to the supported range and snapped to the step; unreadable values fall back to 5 s.
    public static func clampedPause(_ value: Double) -> Double {
        guard value.isFinite else { return defaultPause }
        let snapped = (value / pauseStep).rounded() * pauseStep
        return min(pauseRange.upperBound, max(pauseRange.lowerBound, snapped))
    }
    public static func mode(in defaults: UserDefaults = .standard) -> Mode {
        Mode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? defaultMode
    }
    public static func liveSend(in defaults: UserDefaults = .standard) -> LiveSend {
        LiveSend(rawValue: defaults.string(forKey: liveSendKey) ?? "") ?? defaultLiveSend
    }
    /// Haiku, Sonnet or on-device; anything else (a stale or unknown value) is the default.
    public static func cleanupEngine(in defaults: UserDefaults = .standard) -> DictationCleanupEngine {
        defaults.string(forKey: cleanupModelKey).flatMap(DictationCleanupEngine.init(settingValue:)) ?? defaultCleanupEngine
    }
    /// The Claude model dictation cleanup uses when it goes to Claude (the default model when on-device is chosen).
    public static func cleanupModel(in defaults: UserDefaults = .standard) -> ModelChoice {
        cleanupEngine(in: defaults).claudeModel ?? defaultCleanupModel
    }
    public static func pause(in defaults: UserDefaults = .standard) -> Double {
        clampedPause(defaults.object(forKey: pauseKey) as? Double ?? defaultPause)
    }
}

/// What cleans dictation: a Claude model, or Apple's on-device model (#228). Mac Settings, iPhone Settings and the
/// pipeline read only this (`DictationSendSetting.cleanupEngine`); the pipeline reads it per request, so a change applies
/// to the next sentence. On-device is never a silent replacement: when it cannot run, the raw transcript lands with a notice.
public enum DictationCleanupEngine: Hashable, Sendable {
    case claude(ModelChoice)
    case onDevice

    /// What Settings offers, in order.
    public static let choices: [DictationCleanupEngine] = [.claude(.haiku), .claude(.sonnet), .onDevice]

    /// The stored value (`haiku`, `sonnet`, `on-device`); nil for anything else.
    public init?(settingValue: String) {
        switch settingValue {
        case "haiku": self = .claude(.haiku)
        case "sonnet": self = .claude(.sonnet)
        case "on-device": self = .onDevice
        default: return nil
        }
    }
    public var settingValue: String {
        switch self {
        case .claude(.sonnet): "sonnet"
        case .claude: "haiku"
        case .onDevice: "on-device"
        }
    }
    public var claudeModel: ModelChoice? {
        if case .claude(let model) = self { return model }
        return nil
    }
    public var displayName: String {
        switch self {
        case .claude(let model): model.displayName
        case .onDevice: "On-device (Apple)"
        }
    }
}

public extension ModelChoice {
    /// The Claude models the cleanup setting offers.
    static var cleanupChoices: [ModelChoice] { DictationCleanupEngine.choices.compactMap(\.claudeModel) }
    /// A stored setting value that names a Claude model (`haiku`, `sonnet`); nil for anything else.
    init?(settingValue: String) {
        guard let model = DictationCleanupEngine(settingValue: settingValue)?.claudeModel else { return nil }
        self = model
    }
    var settingValue: String { DictationCleanupEngine.claude(self).settingValue }
}

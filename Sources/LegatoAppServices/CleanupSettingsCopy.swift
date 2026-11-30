import Foundation
import LegatoAgent

/// The labels and one-line captions both apps' Settings show for the cleanup settings (`CleanupSettings`, "Clean as I speak").
public enum CleanupSettingsCopy {
    public static let cleanAsISpeak = "Clean as I speak"
    /// The Mac draft (`DictationSendSetting.macCleansAsYouSpeak`).
    public static let cleanAsISpeakCaption = "Your words are tidied in the draft as you pause. Nothing is inserted until you choose."
    public static let cleanupModel = "Cleanup model"
    public static let cleanupModelCaption = "Cleans as you speak, on Magic or a tap, and follows your spoken instructions."
    public static let localPilot = "Local (pilot)"
    public static let localModel = "Local model"
    public static let personalInstructions = "Personal instructions"
    public static let personalInstructionsCaption = "Tone, spelling or formatting every Claude cleanup follows."
    public static let personalInstructionsPlaceholder = "For example: Use British spelling and keep sentences concise."
}

public extension ModelChoice {
    /// The name a cleanup model picker shows.
    var displayName: String {
        switch self {
        case .haiku: "Haiku 5.5"
        case .sonnet: "Sonnet 5.5"
        case .opus: "Opus 5.5"
        }
    }
}

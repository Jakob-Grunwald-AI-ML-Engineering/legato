import Foundation
import LegatoAgent

/// The words both apps' Settings show: page titles and subtitles, setting labels and their one-line captions. A setting the
/// Mac and the iPhone share says the same thing on both; a caption is one short line.
public enum SettingsCopy {
    /// A Settings page both apps have.
    public enum Page {
        public static let dictation = "Dictation"
        public static let dictationSubtitle = "How your words are cleaned and sent."
        public static let voice = "Voice"
        public static let keys = "API Keys"
        public static let keysSubtitle = "Claude cleans your words. Soniox transcribes your voice."
    }

    // MARK: Dictation

    /// "Clean as I speak" (`DictationSendSetting.LiveSend.sentence`): the Mac draft's toggle, the iPhone's Send to field choice.
    public static let cleanAsISpeak = "Clean as I speak"
    public static let cleanAsISpeakCaption = "Tidies your words as you pause. Nothing is sent until you choose."
    public static let cleanupModel = "Cleanup model"
    public static let cleanupModelCaption = "Cleans as you speak, on Magic or a tap, and follows your spoken instructions."
    public static let localPilot = "Local (pilot)"
    public static let localModel = "Local model"
    public static let personalInstructions = "Personal instructions"
    public static let personalInstructionsCaption = "Tone, spelling or formatting every Claude cleanup follows."
    public static let personalInstructionsPlaceholder = "For example: Use British spelling and keep sentences concise."

    // MARK: Voice

    public static let backgroundVoices = "Background voices"
    public static let backgroundVoicesCaption = "Quietly reduces other people’s voices and the TV. Experimental."

    // MARK: API keys

    public static let claude = "Claude"
    public static let claudeCaption = "Cleans your words and runs Magic."
    public static let soniox = "Soniox"
    public static let sonioxCaption = "Transcribes your voice."
    public static let keysStored = "Keys are stored securely on this device and never shown."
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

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
        public static let keysSubtitle = "Claude cleans, Soniox transcribes."
    }

    /// The Mac's setup row for both keys.
    public static let keysSetup = "Cleanup & transcription"

    // MARK: Dictation

    /// The iPhone's choice of how the preview is cleaned and sent (`DictationSendSetting.LiveSend`); its two options read as a pair.
    public static let sendToField = "Send to field"
    public static let whenITap = "When I tap"
    /// "Clean as I speak" (`DictationSendSetting.LiveSend.sentence`): the Mac draft's toggle, the iPhone's Send to field choice.
    public static let cleanAsISpeak = "Clean as I speak"
    /// The caption of the selected "Send to field" option (iPhone).
    public static func sendToFieldCaption(_ send: DictationSendSetting.LiveSend) -> String {
        switch send {
        case .manual: "Words stay raw until a tap cleans and sends them."
        case .sentence: "Cleans as you speak; sends when you choose."
        }
    }
    /// The caption of the Mac's "Clean as I speak", on or off.
    public static func macCleanAsISpeakCaption(on: Bool) -> String {
        on ? "Cleans the draft as you speak; Insert sends it." : "The draft stays raw until Magic cleans it."
    }
    /// The Mac overview's line, as the setting stands.
    public static func macOverview(cleansAsYouSpeak: Bool) -> String {
        "Dictate into a draft beside the cursor" + (cleansAsYouSpeak ? "; it is cleaned as you speak." : ".")
            + " Magic revises the whole draft, Insert puts it in."
    }
    /// `DictationSendSetting.pauseSendsKey`: what the mic key's Stop does with the words in the preview (iPhone).
    public static let stopSends = "Stop sends to field"
    public static let stopSendsCaption = "Stop puts your words in the field instead of keeping them in the preview."
    public static let cleanupModel = "Cleanup model"
    /// The cleanup model's caption, as "Clean as I speak" stands.
    public static func cleanupModelCaption(cleansAsYouSpeak: Bool) -> String {
        cleansAsYouSpeak ? "Cleans as you speak, on Magic or a tap, and follows your spoken instructions."
            : "Cleans on Magic or a tap and follows your spoken instructions."
    }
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

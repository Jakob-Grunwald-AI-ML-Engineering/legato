import Foundation
import LegatoAgent
import LegatoClaude

/// One cleanup model and one personal prompt for every Claude cleanup, on both platforms: the iPhone's lines, chunk passes, taps
/// and holds, the Mac draft's passes, Magic and spoken instructions, and the instruction runner. The model is
/// `DictationSendSetting.cleanupModel` (the App Group on iOS, the standard defaults on the Mac); the personal instructions are
/// `ComposerWritingSettings.promptKey` in the app's standard defaults, which the process that cleans (the iPhone app, the Mac
/// app) reads. Both are read per request. The local model (Debug pilot) keeps its fixed trained prompt without them.
public struct CleanupSettings: @unchecked Sendable {
    /// Where `DictationSendSetting.cleanupModelKey` lives.
    public let models: UserDefaults
    /// Where `ComposerWritingSettings.promptKey` lives.
    public let prompts: UserDefaults

    public init(models: UserDefaults = .standard, prompts: UserDefaults = .standard) {
        self.models = models; self.prompts = prompts
    }

    public var model: ModelChoice { DictationSendSetting.cleanupModel(in: models) }
    public var personalPrompt: String { ComposerWritingSettings(in: prompts).personalPrompt }

    /// The Claude cleanup client every dictation route uses: this model and these personal instructions, read per request.
    public func client(_ messages: any MessagesStreaming,
                       personalization: (@Sendable (String) async -> CleanupPersonalization)? = nil) -> SentenceCleanupClient {
        SentenceCleanupClient(client: messages, model: { self.model }, personalPrompt: { self.personalPrompt }, personalization: personalization)
    }

    /// Once at launch: old keys move to the owners (`ComposerWritingSettings.migrateLegacyKeys`), an old Writing/Instruction
    /// model becomes the cleanup model when none is set (`DictationSendSetting.adoptLegacyModel`), and the retired send modes
    /// go (`DictationSendSetting.removeRetiredKeys`: every take is live).
    public func migrate() {
        ComposerWritingSettings.migrateLegacyKeys(in: prompts)
        DictationSendSetting.adoptLegacyModel(from: prompts, into: models)
        DictationSendSetting.removeRetiredKeys(in: models)
    }
}

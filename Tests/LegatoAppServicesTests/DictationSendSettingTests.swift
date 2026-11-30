import Foundation
import Testing
@testable import LegatoAppServices
import LegatoAgent

@Suite struct DictationSendSettingTests {
    private func defaults() -> UserDefaults {
        let name = "dictation-send-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theCleanupModelDefaultsToHaiku() {
        #expect(DictationSendSetting.cleanupModel(in: defaults()) == .haiku)
    }

    @Test func theLiveSendDefaultsToManualAndUnknownValuesFallBack() {
        let store = defaults()
        #expect(DictationSendSetting.liveSend(in: store) == .manual)
        store.set("sentence", forKey: DictationSendSetting.liveSendKey)
        #expect(DictationSendSetting.liveSend(in: store) == .sentence)
        store.set("nonsense", forKey: DictationSendSetting.liveSendKey)
        #expect(DictationSendSetting.liveSend(in: store) == .manual)
    }

    @Test func pauseSendsToFieldDefaultsOffAndReadsTheStoredValue() {
        let store = defaults()
        #expect(DictationSendSetting.pauseSends(in: store) == false)
        store.set(true, forKey: DictationSendSetting.pauseSendsKey)
        #expect(DictationSendSetting.pauseSends(in: store) == true)
        store.set(false, forKey: DictationSendSetting.pauseSendsKey)
        #expect(DictationSendSetting.pauseSends(in: store) == false)
    }

    @Test func theCleanupModelIsHaikuSonnetOrOpus() {
        let store = defaults()
        store.set("sonnet", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupModel(in: store) == .sonnet)
        store.set("opus", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupModel(in: store) == .opus)
        store.set("local", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupModel(in: store) == .haiku)
        #expect(ModelChoice.cleanupChoices.map(\.settingValue) == ["haiku", "sonnet", "opus"])
    }

    @Test func theIPhonesOldMagicKeysMoveToTheKeysTheReaderUses() {
        let store = defaults()
        store.set(ModelChoice.sonnet.rawValue, forKey: "microphone.liveModel")
        store.set("British spelling", forKey: "microphone.personalPrompt")
        ComposerWritingSettings.migrateLegacyKeys(in: store)
        #expect(store.string(forKey: ComposerWritingSettings.legacyModelKey) == ModelChoice.sonnet.rawValue)
        #expect(ComposerWritingSettings(in: store).personalPrompt == "British spelling")
        #expect(store.object(forKey: "microphone.liveModel") == nil)
        store.set(ModelChoice.opus.rawValue, forKey: "microphone.liveModel")
        ComposerWritingSettings.migrateLegacyKeys(in: store)
        #expect(store.string(forKey: ComposerWritingSettings.legacyModelKey) == ModelChoice.sonnet.rawValue, "A value already at the owner's key wins")
    }

    /// "On stop" and "After a pause" are gone: a stored choice and its pause are removed at launch, so every take is live.
    @Test func theRetiredSendModesAreRemovedAtLaunch() {
        for stored in ["onStop", "afterPause", "live"] {
            let group = defaults()
            group.set(stored, forKey: "dictation.send")
            group.set(3.0, forKey: "dictation.pause")
            group.set(true, forKey: DictationSendSetting.pauseSendsKey)
            CleanupSettings(models: group, prompts: defaults()).migrate()
            #expect(group.object(forKey: "dictation.send") == nil && group.object(forKey: "dictation.pause") == nil)
            #expect(DictationSendSetting.pauseSends(in: group), "The settings that stay are untouched")
        }
    }

    /// The old Writing / Instruction model becomes the one cleanup model once, unless one is set; the old key goes either way.
    @Test func theOldWritingModelIsAdoptedOnceAsTheCleanupModel() {
        let standard = defaults(), group = defaults()
        standard.set(ModelChoice.opus.rawValue, forKey: ComposerWritingSettings.legacyModelKey)
        CleanupSettings(models: group, prompts: standard).migrate()
        #expect(DictationSendSetting.cleanupModel(in: group) == .opus && standard.object(forKey: ComposerWritingSettings.legacyModelKey) == nil)
        standard.set(ModelChoice.sonnet.rawValue, forKey: ComposerWritingSettings.legacyModelKey)
        CleanupSettings(models: group, prompts: standard).migrate()
        #expect(DictationSendSetting.cleanupModel(in: group) == .opus && standard.object(forKey: ComposerWritingSettings.legacyModelKey) == nil)
    }

    /// The personal instructions reach every Claude dictation prompt the client builds (an automatic pass's too), never the
    /// composer's sentence copyedit.
    @Test func thePersonalInstructionsReachEveryDictationPrompt() throws {
        let input = SentenceCleanupInput(sentenceID: "s", sequence: 0, text: "we leave at five", vocabulary: [],
                                         dictation: .init(style: .send))
        let line = try DictationCleanupPrompt.line(input, context: .init(vocabulary: []), personal: "Use British spelling.")
        #expect(line.system.hasSuffix("Personal preferences:\nUse British spelling."))
        let take = try DictationCleanupPrompt.take(.init(takeID: "t", text: "we leave at five"), context: .init(vocabulary: []),
                                                   personal: "Use British spelling.")
        #expect(take.system.hasSuffix("Personal preferences:\nUse British spelling."))
        #expect(try DictationCleanupPrompt.line(input, context: .init(vocabulary: [])).system.contains("Personal preferences") == false)
    }
}

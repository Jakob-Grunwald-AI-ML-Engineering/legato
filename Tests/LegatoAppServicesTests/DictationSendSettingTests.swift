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

    @Test func defaultsToLiveWithAFiveSecondPauseAndHaikuCleanup() {
        let store = defaults()
        #expect(DictationSendSetting.mode(in: store) == .live)
        #expect(DictationSendSetting.pause(in: store) == 5)
        #expect(DictationSendSetting.cleanupModel(in: store) == .haiku)
    }

    @Test func theLiveSendDefaultsToManualAndUnknownValuesFallBack() {
        let store = defaults()
        #expect(DictationSendSetting.liveSend(in: store) == .manual)
        store.set("sentence", forKey: DictationSendSetting.liveSendKey)
        #expect(DictationSendSetting.liveSend(in: store) == .sentence)
        store.set("nonsense", forKey: DictationSendSetting.liveSendKey)
        #expect(DictationSendSetting.liveSend(in: store) == .manual)
    }

    @Test func theCleanupModelIsHaikuOrSonnet() {
        let store = defaults()
        store.set("sonnet", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupModel(in: store) == .sonnet)
        store.set("opus", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupModel(in: store) == .haiku)
        #expect(ModelChoice.cleanupChoices.map(\.settingValue) == ["haiku", "sonnet"])
    }

    @Test func theCleanupEngineKeepsStoredClaudeValuesAndAddsOnDevice() {
        let store = defaults()
        #expect(DictationSendSetting.cleanupEngine(in: store) == .claude(.haiku), "No value: Haiku, as before")
        for (stored, engine) in [("haiku", DictationCleanupEngine.claude(.haiku)), ("sonnet", .claude(.sonnet)), ("on-device", .onDevice)] {
            store.set(stored, forKey: DictationSendSetting.cleanupModelKey)
            #expect(DictationSendSetting.cleanupEngine(in: store) == engine)
            #expect(engine.settingValue == stored)
        }
        #expect(DictationSendSetting.cleanupModel(in: store) == .haiku, "On-device chosen: Claude requests keep the default model")
        store.set("opus", forKey: DictationSendSetting.cleanupModelKey)
        #expect(DictationSendSetting.cleanupEngine(in: store) == .claude(.haiku))
        #expect(DictationCleanupEngine.choices.map(\.settingValue) == ["haiku", "sonnet", "on-device"])
        #expect(ModelChoice(settingValue: "on-device") == nil, "Not a Claude model")
    }

    @Test func theIPhonesOldMagicKeysMoveToTheKeysTheReaderUses() {
        let store = defaults()
        store.set(ModelChoice.sonnet.rawValue, forKey: "microphone.liveModel")
        store.set("British spelling", forKey: "microphone.personalPrompt")
        ComposerWritingSettings.migrateLegacyKeys(in: store)
        let settings = ComposerWritingSettings(in: store)
        #expect(settings.model == .sonnet && settings.personalPrompt == "British spelling")
        #expect(store.object(forKey: "microphone.liveModel") == nil)
        store.set(ModelChoice.opus.rawValue, forKey: "microphone.liveModel")
        ComposerWritingSettings.migrateLegacyKeys(in: store)
        #expect(ComposerWritingSettings(in: store).model == .sonnet, "A value already at the owner's key wins")
    }

    @Test func storedModesRoundTripAndUnknownValuesFallBack() {
        let store = defaults()
        for mode in DictationSendSetting.Mode.allCases {
            store.set(mode.rawValue, forKey: DictationSendSetting.modeKey)
            #expect(DictationSendSetting.mode(in: store) == mode)
        }
        store.set("nonsense", forKey: DictationSendSetting.modeKey)
        #expect(DictationSendSetting.mode(in: store) == .live)
    }

    @Test func thePauseIsClampedToOneToTenSeconds() {
        #expect(DictationSendSetting.clampedPause(0) == 1)
        #expect(DictationSendSetting.clampedPause(-3) == 1)
        #expect(DictationSendSetting.clampedPause(3) == 3)
        #expect(DictationSendSetting.clampedPause(10) == 10)
        #expect(DictationSendSetting.clampedPause(99) == 10)
        #expect(DictationSendSetting.clampedPause(.nan) == 5)
        let store = defaults()
        store.set(42.0, forKey: DictationSendSetting.pauseKey)
        #expect(DictationSendSetting.pause(in: store) == 10)
        store.set(0.2, forKey: DictationSendSetting.pauseKey)
        #expect(DictationSendSetting.pause(in: store) == 1)
    }
}

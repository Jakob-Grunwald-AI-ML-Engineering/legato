import Foundation
import LegatoRoom

/// The personal instructions every Claude cleanup pass carries (`CleanupSettings` reads them for the cleanup client); the
/// trained local model keeps its fixed prompt without them.
public struct ComposerWritingSettings: Sendable {
    public static let promptKey = "composer.personalPrompt"
    /// The old composer "Writing model" / iPhone "Instruction model": nothing reads it now. `DictationSendSetting` adopts a value
    /// stored here once as the cleanup model (`adoptLegacyModel`) and removes it.
    public static let legacyModelKey = "composer.liveModel"
    public let personalPrompt: String

    public init(in defaults: UserDefaults = .standard) {
        personalPrompt = defaults.string(forKey: Self.promptKey) ?? ""
    }
    public init(personalPrompt: String) { self.personalPrompt = personalPrompt }

    /// The iPhone's Settings once wrote these keys, which nothing read: a value set there moves to the owner's key
    /// (unless that already holds one) so the user's choice takes effect. The old keys are removed.
    public static let legacyKeys = [legacyModelKey: "microphone.liveModel", promptKey: "microphone.personalPrompt"]
    public static func migrateLegacyKeys(in defaults: UserDefaults = .standard) {
        for (key, legacy) in legacyKeys {
            guard let value = defaults.string(forKey: legacy) else { continue }
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
            defaults.removeObject(forKey: legacy)
        }
    }
}

public enum ModelChoice: String, Codable, CaseIterable, Sendable {
    case haiku = "claude-haiku-5-5", sonnet = "claude-sonnet-5-5", opus = "claude-opus-5-5"
    public var thinking: JSONValue { .object(["type": .string(self == .haiku ? "disabled" : (self == .sonnet ? "between_tools" : "adaptive"))]) }
}

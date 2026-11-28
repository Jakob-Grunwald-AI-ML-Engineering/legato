import Foundation
import LegatoRoom

/// The writing preferences shared by the composer's Magic button and spoken instructions.
public struct ComposerWritingSettings: Sendable {
    public static let modelKey = "composer.liveModel"
    public static let promptKey = "composer.personalPrompt"
    public let model: ModelChoice
    public let personalPrompt: String

    public init(in defaults: UserDefaults = .standard) {
        model = ModelChoice(rawValue: defaults.string(forKey: Self.modelKey) ?? "") ?? .haiku
        personalPrompt = defaults.string(forKey: Self.promptKey) ?? ""
    }

    /// The iPhone's Settings once wrote these keys, which nothing read: a value set there moves to the owner's key
    /// (unless that already holds one) so the user's choice takes effect. The old keys are removed.
    public static let legacyKeys = [modelKey: "microphone.liveModel", promptKey: "microphone.personalPrompt"]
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
    /// The name Settings shows on the Mac and the iPhone.
    public var displayName: String {
        switch self { case .haiku: "Claude Haiku 5.5"; case .sonnet: "Claude Sonnet 5.5"; case .opus: "Claude Opus 5.5" }
    }
}

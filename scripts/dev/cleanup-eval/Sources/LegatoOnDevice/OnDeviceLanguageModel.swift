import Foundation
import LegatoAgent

/// How many tokens a prompt takes, and whether the model counted them (`measured`) or this is an estimate (an OS
/// before 26.4 cannot count).
public struct OnDeviceTokenCount: Sendable, Equatable {
    public var tokens: Int
    public var measured: Bool
    public init(tokens: Int, measured: Bool) { self.tokens = tokens; self.measured = measured }

    /// About three bytes per token, plus the guided-generation schema's share: an over-estimate for German and English
    /// text and JSON (the line prompt counts 1561 tokens, this gives 1,9xx), so a prompt it says fits does fit.
    public static func estimate(_ text: String, schema: Bool = false) -> OnDeviceTokenCount {
        .init(tokens: (text.utf8.count + 2) / 3 + (schema ? 60 : 0), measured: false)
    }
}

/// The seam between `OnDeviceSentenceCleaner` and Apple's model: the eval uses `SystemOnDeviceModel`; tests script it,
/// so no model is needed in CI. Implementations throw only `OnDeviceCleanupError` (mapped from the framework's errors).
public protocol OnDeviceLanguageModel: Sendable {
    var availability: OnDeviceCleanupAvailability { get }
    /// Tokens the model's context window holds for instructions, prompt and reply together.
    var contextSize: Int { get }
    /// The tokens of a line request: instructions, prompt and the guided-generation schema.
    func lineTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount
    /// The tokens of a take request: instructions, prompt and the guided-generation schema.
    func takeTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount
    /// One line's cleaned text, by guided generation (the model writes only the text; identity stays with the caller).
    func cleanLine(instructions: String, prompt: String, maximumResponseTokens: Int) async throws -> String
    /// A take's cleaned text as it grows (guided generation, like a line): each element is the whole text so far.
    func streamTake(instructions: String, prompt: String, maximumResponseTokens: Int) -> AsyncThrowingStream<String, any Error>
    /// Loads the model and the instructions' prefix ahead of the next request with these instructions; best effort.
    func prewarm(instructions: String)
}

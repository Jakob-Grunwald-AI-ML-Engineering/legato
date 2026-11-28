import Foundation
import FoundationModels
import LegatoAgent
import Synchronization

/// The guided-generation shape of a cleaned line or take: the model writes only the text, so it cannot wrap it in a
/// lead-in ("Sure, here is…") the way a free reply does.
@Generable
struct CleanedText {
    @Guide(description: "The cleaned text in the input's own language: every meaningful word of the input text in order, never translated. Empty only when the input is nothing but filler.")
    var text: String
}

/// Apple's on-device model (`SystemLanguageModel.default`, Foundation Models). Each request gets a fresh session (no
/// transcript carries over); `prewarm` prepares one session per instructions ahead of time, which the next request with
/// those instructions takes. Errors leave as `OnDeviceCleanupError`, cancellation as `CancellationError`.
public final class SystemOnDeviceModel: OnDeviceLanguageModel {
    public static let shared = SystemOnDeviceModel()
    /// Prewarmed, unused sessions by their instructions.
    private let spare = Mutex<[String: LanguageModelSession]>([:])

    public init() {}

    public var availability: OnDeviceCleanupAvailability { Self.availability(SystemLanguageModel.default.availability) }
    public var contextSize: Int { SystemLanguageModel.default.contextSize }

    public func lineTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount {
        await count(instructions: instructions, prompt: prompt, schema: CleanedText.generationSchema)
    }
    public func takeTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount {
        await count(instructions: instructions, prompt: prompt, schema: CleanedText.generationSchema)
    }

    public func cleanLine(instructions: String, prompt: String, maximumResponseTokens: Int) async throws -> String {
        let session = session(for: instructions)
        defer { prewarm(instructions: instructions) }
        do {
            let response = try await session.respond(to: prompt, generating: CleanedText.self, includeSchemaInPrompt: true,
                                                     options: Self.options(maximumResponseTokens))
            return response.content.text
        } catch { throw Self.map(error) }
    }

    public func streamTake(instructions: String, prompt: String, maximumResponseTokens: Int) -> AsyncThrowingStream<String, any Error> {
        let session = session(for: instructions)
        return AsyncThrowingStream { continuation in
            let task = Task {
                defer { self.prewarm(instructions: instructions) }
                do {
                    // Guided like a line (no lead-in can precede the text); the partial text grows with each snapshot.
                    for try await snapshot in session.streamResponse(to: prompt, generating: CleanedText.self, includeSchemaInPrompt: true,
                                                                     options: Self.options(maximumResponseTokens)) {
                        if let text = snapshot.content.text { continuation.yield(text) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: Self.map(error)) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func prewarm(instructions: String) {
        let session = LanguageModelSession(model: .default, instructions: instructions)
        session.prewarm()
        spare.withLock { $0[instructions] = session }
    }

    /// A prewarmed session for these instructions when one waits, else a fresh one. The next is prepared only after this
    /// request ends: prewarming it alongside doubled the request's time (M1 Pro, 1420-token instructions: 7.4 s
    /// prewarmed vs 15.0 s with a concurrent prewarm; the model runs one prefill at a time).
    private func session(for instructions: String) -> LanguageModelSession {
        spare.withLock { $0.removeValue(forKey: instructions) } ?? LanguageModelSession(model: .default, instructions: instructions)
    }

    // MARK: Mapping

    static func availability(_ value: SystemLanguageModel.Availability) -> OnDeviceCleanupAvailability {
        switch value {
        case .available: return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled: return .unavailable(.appleIntelligenceOff)
            case .modelNotReady: return .unavailable(.modelNotReady)
            @unknown default: return .unavailable(.unknown)
            }
        }
    }

    /// The framework's errors as the typed cleanup errors the pipeline turns into the raw transcript and a notice.
    static func map(_ error: any Error) -> any Error {
        if error is CancellationError || error is OnDeviceCleanupError { return error }
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .guardrailViolation, .refusal: return OnDeviceCleanupError.guardrail
            case .exceededContextWindowSize: return OnDeviceCleanupError.contextTooLarge
            case .unsupportedLanguageOrLocale: return OnDeviceCleanupError.unsupportedLanguage
            case .rateLimited: return OnDeviceCleanupError.rateLimited
            case .assetsUnavailable: return OnDeviceCleanupError.assetsUnavailable
            default: return OnDeviceCleanupError.failed
            }
        }
        #if compiler(>=6.4)
        // OS 27 throws its own error types (the SDK that has them is Swift 6.4).
        if #available(iOS 27.0, macOS 27.0, *) {
            if let error = error as? LanguageModelError {
                switch error {
                case .guardrailViolation, .refusal: return OnDeviceCleanupError.guardrail
                case .contextSizeExceeded: return OnDeviceCleanupError.contextTooLarge
                case .unsupportedLanguageOrLocale: return OnDeviceCleanupError.unsupportedLanguage
                case .rateLimited: return OnDeviceCleanupError.rateLimited
                default: return OnDeviceCleanupError.failed
                }
            }
            if error is SystemLanguageModel.Error { return OnDeviceCleanupError.assetsUnavailable }
        }
        #endif
        return OnDeviceCleanupError.failed
    }

    private static func options(_ maximumResponseTokens: Int) -> GenerationOptions {
        #if compiler(>=6.4)
        GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maximumResponseTokens)
        #else
        GenerationOptions(sampling: .greedy, maximumResponseTokens: maximumResponseTokens)
        #endif
    }

    /// Instructions and schema are fixed per style: counted once.
    private let counted = Mutex<[String: Int]>([:])

    /// The model's own count where the OS has it (26.4), else the estimate.
    private func count(instructions: String, prompt: String, schema: GenerationSchema?) async -> OnDeviceTokenCount {
        if #available(iOS 26.4, macOS 26.4, *) {
            let model = SystemLanguageModel.default
            func cached(_ key: String, _ measure: () async throws -> Int) async -> Int? {
                if let known = counted.withLock({ $0[key] }) { return known }
                guard let value = try? await measure() else { return nil }
                counted.withLock { $0[key] = value }
                return value
            }
            let a = await cached("i:" + instructions) { try await model.tokenCount(for: Instructions(instructions)) }
            let b = try? await model.tokenCount(for: prompt)
            let c = schema == nil ? 0 : await cached("schema:line") { try await model.tokenCount(for: CleanedText.generationSchema) }
            if let a, let b, let c { return .init(tokens: a + b + c, measured: true) }
        }
        return OnDeviceTokenCount.estimate(instructions + prompt, schema: schema != nil)
    }
}

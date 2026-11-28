import Foundation
import LegatoAgent
import LegatoClaude
import LegatoOnDevice

/// Sends each dictation cleanup to the engine the setting names now (`DictationCleanupEngine`, read per request, so a
/// change applies to the next sentence): Claude, or Apple's on-device model. The composer's sentence copyedit and
/// drafting from spoken instructions always go to Claude. An on-device failure is passed on (the callers land the raw
/// transcript, or keep the Mac draft as dictated) and its notice is posted; nothing falls back to Claude.
public struct DictationCleanupRouter: SentenceCleaning {
    private let engine: @Sendable () -> DictationCleanupEngine
    private let claude: any SentenceCleaning
    private let onDevice: any SentenceCleaning
    private let onDeviceAvailability: @Sendable () -> OnDeviceCleanupAvailability
    private let notice: @Sendable (String) async -> Void

    public init(engine: @escaping @Sendable () -> DictationCleanupEngine, claude: any SentenceCleaning, onDevice: any SentenceCleaning,
                onDeviceAvailability: @escaping @Sendable () -> OnDeviceCleanupAvailability,
                notice: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.engine = engine; self.claude = claude; self.onDevice = onDevice
        self.onDeviceAvailability = onDeviceAvailability; self.notice = notice
    }

    /// The apps' cleaner: Claude through the Keychain key, Apple's model through Foundation Models, both with the user's
    /// personalization; the engine read from `defaults` per request.
    public static func live(defaults: UserDefaults, personalization: @escaping @Sendable (String) async -> CleanupPersonalization,
                            notice: @escaping @Sendable (String) async -> Void) -> DictationCleanupRouter {
        // `UserDefaults` is thread-safe by contract; the setting is read on the cleanup call's thread.
        nonisolated(unsafe) let store = defaults
        let model = SystemOnDeviceModel.shared
        return .init(engine: { DictationSendSetting.cleanupEngine(in: store) },
                     claude: SentenceCleanupClient(client: MessagesStream(keyStore: KeychainKeyStore()),
                                                   model: { DictationSendSetting.cleanupModel(in: store) }, personalization: personalization),
                     onDevice: OnDeviceSentenceCleaner(model: model, personalization: personalization),
                     onDeviceAvailability: { model.availability }, notice: notice)
    }

    /// Whether dictation is cleaned on-device now.
    public var cleansOnDevice: Bool { engine() == .onDevice }
    /// When on-device is chosen and cannot run: what the user is told at the start of a take. Nil otherwise.
    public var startNotice: String? {
        guard cleansOnDevice, case .unavailable(let reason) = onDeviceAvailability() else { return nil }
        return OnDeviceCleanupError.unavailable(reason).notice
    }

    private func dictationCleaner() -> any SentenceCleaning { engine() == .onDevice ? onDevice : claude }
    private func cleaner(for input: SentenceCleanupInput) -> any SentenceCleaning {
        guard let dictation = input.dictation else { return claude }
        if input.writingSettings != nil {
            // The Mac's Magic (`DictationPipeline.cleanDraft`): its plain draft cleanup follows on-device when chosen; with
            // Claude it keeps the writing model, and drafting from spoken instructions always stays with Claude.
            return engine() == .onDevice && dictation.instructions == nil ? onDevice : claude
        }
        return dictationCleaner()
    }

    public func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        try await reporting { try await cleaner(for: input).clean(input) }
    }
    public func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        try await reporting { try await cleaner(for: input).clean(input, preview: preview) }
    }
    public func cleanTake(_ input: DictationTakeInput) async throws -> String {
        try await reporting { try await dictationCleaner().cleanTake(input) }
    }
    public func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error> {
        let source = dictationCleaner().cleanTakeStream(input), notice = self.notice
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await delta in source { continuation.yield(delta) }
                    continuation.finish()
                } catch {
                    if let failure = error as? OnDeviceCleanupError { await notice(failure.notice) }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    /// Warming happens at the start of a take: with on-device chosen but unavailable, the user is told then.
    public func warmDictation(_ style: DictationCleanupStyle) async {
        if let startNotice { await notice(startNotice); return }
        await dictationCleaner().warmDictation(style)
    }
    public func warmDictationTake() async {
        if let startNotice { await notice(startNotice); return }
        await dictationCleaner().warmDictationTake()
    }

    private func reporting<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch let failure as OnDeviceCleanupError {
            await notice(failure.notice)
            throw failure
        }
    }
}

/// The on-device model's availability for Settings (the apps do not link Foundation Models themselves).
public enum OnDeviceCleanupStatus {
    public static var current: OnDeviceCleanupAvailability { SystemOnDeviceModel.shared.availability }
}

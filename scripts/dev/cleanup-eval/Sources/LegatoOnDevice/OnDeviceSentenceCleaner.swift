import Foundation
import LegatoAgent

/// Dictation cleanup with Apple's on-device model (#228), an eval arm only (it does not ship: too slow and too weak on
/// the M1 Pro, docs/research/local-cleanup.md). The same prompts (`DictationCleanupPrompt`, full or compact) and output
/// checks (`DictationCleanupValidation`; the eval runs the app's guards) as the Claude path. A line is written by guided
/// generation (the model fills only the text; sentence ID and sequence are copied by code); a take streams as plain text.
///
/// Every failure is an `OnDeviceCleanupError`; the eval scores the raw transcript for it.
public struct OnDeviceSentenceCleaner: SentenceCleaning {
    /// The name diagnostics and the eval report for this engine.
    public static let modelName = "apple-on-device"
    private let model: any OnDeviceLanguageModel
    private let personalization: (@Sendable (String) async -> CleanupPersonalization)?
    /// Reported once per finished request: how many prompt tokens it used and whether they were counted or estimated.
    private let onPromptSize: @Sendable (OnDevicePromptSize) async -> Void
    private let variant: DictationCleanupPrompt.Variant

    public init(model: any OnDeviceLanguageModel = SystemOnDeviceModel.shared,
                personalization: (@Sendable (String) async -> CleanupPersonalization)? = nil,
                variant: DictationCleanupPrompt.Variant = .full,
                onPromptSize: @escaping @Sendable (OnDevicePromptSize) async -> Void = { _ in }) {
        self.model = model; self.personalization = personalization; self.variant = variant; self.onPromptSize = onPromptSize
    }

    public func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        try await cleanLine(input, wholeDraft: false)
    }
    /// A staged send's (or the Mac's Magic) whole draft may be as long as a take (as on the Claude path), and is held to
    /// the take's time. No provisional preview: guided generation
    /// hands over the text once.
    public func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        guard input.dictation?.style == .send else { return try await cleanLine(input, wholeDraft: false) }
        return try await Self.within(Self.deadline(characters: input.text.count)) { try await cleanLine(input, wholeDraft: true) }
    }

    private func cleanLine(_ input: SentenceCleanupInput, wholeDraft: Bool) async throws -> ValidatedSentence {
        try Task.checkCancellation()
        try DictationCleanupValidation.checkLine(input, wholeDraft: wholeDraft)
        try requireAvailable()
        let started = ContinuousClock.now
        let context = await DictationCleanupPrompt.personalization(text: input.text, vocabulary: input.vocabulary,
                                                                   warming: input.sentenceID == "warm", using: personalization)
        let reply = Self.lineReply(OnDeviceTokenCount.estimate(input.text + (input.dictation?.instructions ?? "")).tokens)
        let fitted = try await fit(reply: reply, kind: "line", schema: true) { dropContext in
            adapted(try DictationCleanupPrompt.line(dropContext ? Self.withoutRollingContext(input) : input, context: context, variant: variant))
        } count: { await model.lineTokens(instructions: $0.system, prompt: $0.user) }
        let output = try await model.cleanLine(instructions: fitted.prompt.system, prompt: fitted.prompt.user, maximumResponseTokens: reply)
        try Task.checkCancellation()
        let text = try DictationCleanupValidation.lineText(output, for: input, wholeDraft: wholeDraft)
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: text,
                     metrics: .init(model: Self.modelName, totalMs: Self.milliseconds(since: started), inputTokens: fitted.tokens))
    }

    public func cleanTake(_ input: DictationTakeInput) async throws -> String {
        try await Self.within(Self.deadline(characters: input.text.count)) { try await takeText(input, onDelta: nil) }
    }

    /// Streams the take's text as deltas of the model's growing reply (ends trimmed, as on the Claude path); a failure
    /// finishes the stream with its error after whatever was already yielded.
    public func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await Self.within(Self.deadline(characters: input.text.count)) {
                        try await self.takeText(input) { continuation.yield($0) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func takeText(_ input: DictationTakeInput, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        try Task.checkCancellation()
        try DictationCleanupValidation.checkTake(input)
        try requireAvailable()
        let context = await DictationCleanupPrompt.personalization(text: input.text, vocabulary: input.vocabulary,
                                                                   warming: input.takeID == "warm", using: personalization)
        let reply = Self.takeReply(OnDeviceTokenCount.estimate(input.text).tokens)
        let fitted = try await fit(reply: reply, kind: "take", schema: true) { dropContext in
            adapted(try DictationCleanupPrompt.take(dropContext ? Self.withoutRollingContext(input) : input, context: context, variant: variant))
        } count: { await model.takeTokens(instructions: $0.system, prompt: $0.user) }
        var trimmer = StreamTrimmer()
        var whole = ""
        for try await snapshot in model.streamTake(instructions: fitted.prompt.system, prompt: fitted.prompt.user, maximumResponseTokens: reply) {
            try Task.checkCancellation()
            // Each snapshot is the whole reply so far; one that does not continue the last cannot be streamed.
            guard snapshot.hasPrefix(whole) else { throw OnDeviceCleanupError.failed }
            let fragment = String(snapshot.dropFirst(whole.count))
            whole = snapshot
            let delta = trimmer.push(fragment)
            if !delta.isEmpty { onDelta?(delta) }
        }
        try Task.checkCancellation()
        let text = try DictationCleanupValidation.takeText(whole)
        return text
    }

    /// Loads the model and the style's instructions before the first spoken line needs them (the Claude path writes its
    /// prompt cache at the same points). Never throws.
    public func warmDictation(_ style: DictationCleanupStyle) async {
        guard model.availability.isAvailable,
              let prompt = try? DictationCleanupPrompt.line(.init(sentenceID: "warm", sequence: 0, text: "Okay.", vocabulary: [],
                                                                  dictation: .init(style: style)), context: .init(), variant: variant) else { return }
        model.prewarm(instructions: adapted(prompt).system)
    }
    public func warmDictationTake() async {
        guard model.availability.isAvailable,
              let prompt = try? DictationCleanupPrompt.take(.init(takeID: "warm", text: "Okay."), context: .init(), variant: variant) else { return }
        model.prewarm(instructions: adapted(prompt).system)
    }

    /// The shared prompt as the on-device model reads it (the eval counts this one): a plain-text reply, no tool
    /// (`DictationCleanupPrompt.textReply`). Apple's small model translated German into English and opened with "Sure,
    /// here is the cleaned text:" on the shared prompt alone (#228 spike); the final rules there stop that.
    public func adapted(_ prompt: DictationCleanupPrompt) -> DictationCleanupPrompt { prompt.textReply(variant) }

    // MARK: Fitting the context window

    /// Prompt and reply must fit the model's window. The rolling context (earlier lines or takes, the field's text) goes
    /// first; a prompt that still does not fit fails, and the raw transcript lands. The over-estimate decides when it
    /// fits (counting with the model costs time on every request); only a prompt near the limit is counted.
    private func fit(reply: Int, kind: String, schema: Bool, build: (Bool) throws -> DictationCleanupPrompt,
                     count: (DictationCleanupPrompt) async -> OnDeviceTokenCount) async throws -> (prompt: DictationCleanupPrompt, tokens: Int) {
        func fits(_ used: OnDeviceTokenCount) -> Bool { used.tokens + reply + Self.templateTokens <= model.contextSize }
        for dropContext in [false, true] {
            let prompt = try build(dropContext)
            var used = OnDeviceTokenCount.estimate(prompt.system + prompt.user, schema: schema)
            if !fits(used) { used = await count(prompt) }
            let fits = fits(used)
            if fits || dropContext {
                await onPromptSize(.init(kind: kind, promptTokens: used.tokens, replyTokens: reply, contextSize: model.contextSize,
                                         measured: used.measured, droppedContext: dropContext, fits: fits))
            }
            if fits { return (prompt, used.tokens) }
        }
        throw OnDeviceCleanupError.contextTooLarge
    }
    /// Room for the chat template the model wraps around instructions and prompt (not part of either count). An estimate.
    static let templateTokens = 32
    /// A line's reply: the text again with room for punctuation, casing and a spoken line break or list; at least 128.
    static func lineReply(_ textTokens: Int) -> Int { max(128, textTokens * 2 + 64) }
    /// A take's reply: about the take's length, with room for paragraphs; at least 256.
    static func takeReply(_ textTokens: Int) -> Int { max(256, textTokens * 3 / 2 + 128) }

    static func withoutRollingContext(_ input: SentenceCleanupInput) -> SentenceCleanupInput {
        guard let dictation = input.dictation else { return input }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text, vocabulary: input.vocabulary,
                     dictation: .init(previousLines: [], textBeforeCursor: "", style: dictation.style, instructions: dictation.instructions),
                     writingSettings: input.writingSettings)
    }
    static func withoutRollingContext(_ input: DictationTakeInput) -> DictationTakeInput {
        var input = input
        input.recentTakes = []; input.textBeforeCursor = ""
        return input
    }

    /// A take waits `DictationTakeLimits.timeout` before the app gives up on it; on-device stops just before (as the
    /// shipped engine did), so the eval scores such a take as raw.
    static func deadline(characters: Int) -> Duration { DictationTakeLimits.timeout(characters: characters) - .milliseconds(300) }
    static func within<T: Sendable>(_ limit: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw OnDeviceCleanupError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    private func requireAvailable() throws {
        if case .unavailable(let reason) = model.availability { throw OnDeviceCleanupError.unavailable(reason) }
    }
    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let parts = start.duration(to: .now).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

/// One on-device request's size against the model's context window (diagnostics and the eval; no text).
public struct OnDevicePromptSize: Sendable, Equatable {
    public var kind: String
    public var promptTokens: Int
    public var replyTokens: Int
    public var contextSize: Int
    /// Counted by the model (OS 26.4 and later); false: estimated at three bytes per token.
    public var measured: Bool
    /// The rolling context was dropped to make the prompt fit.
    public var droppedContext: Bool
    public var fits: Bool
}

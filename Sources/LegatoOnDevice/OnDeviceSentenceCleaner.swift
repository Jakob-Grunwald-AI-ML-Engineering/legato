import Foundation
import LegatoAgent

/// Dictation cleanup with Apple's on-device model (#228): the same prompts (`DictationCleanupPrompt`) and output checks
/// (`DictationCleanupValidation`, then the callers' guards) as the Claude path. A line is written by guided generation
/// (the model fills only the text; sentence ID and sequence are copied by code); a take streams as plain text.
///
/// Every failure is an `OnDeviceCleanupError`: the callers land the raw transcript with its notice and never retry or
/// fall back to a cloud call.
public struct OnDeviceSentenceCleaner: SentenceCleaning {
    /// The name diagnostics and the eval report for this engine.
    public static let modelName = "apple-on-device"
    private let model: any OnDeviceLanguageModel
    private let personalization: (@Sendable (String) async -> CleanupPersonalization)?
    /// Reported once per finished request: how many prompt tokens it used and whether they were counted or estimated.
    private let onPromptSize: @Sendable (OnDevicePromptSize) async -> Void
    /// A text in another language or with a lead-in (`DictationCleanupGuard.drift`) fails as `.drifted`, so the raw
    /// transcript lands with a notice at once instead of a silent rejection or a retry of the same greedy reply. The
    /// eval turns this off to score the model's own text.
    private let rejectsDrift: Bool

    public init(model: any OnDeviceLanguageModel = SystemOnDeviceModel.shared,
                personalization: (@Sendable (String) async -> CleanupPersonalization)? = nil,
                rejectsDrift: Bool = true,
                onPromptSize: @escaping @Sendable (OnDevicePromptSize) async -> Void = { _ in }) {
        self.model = model; self.personalization = personalization; self.rejectsDrift = rejectsDrift; self.onPromptSize = onPromptSize
    }

    public func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        try await cleanLine(input, wholeDraft: false)
    }
    /// A staged send's (or the Mac's Magic) whole draft may be as long as a take (as on the Claude path), and is held to
    /// the take's time: past it the draft stays as dictated, with a notice. No provisional preview: guided generation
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
            Self.adapted(try DictationCleanupPrompt.line(dropContext ? Self.withoutRollingContext(input) : input, context: context))
        } count: { await model.lineTokens(instructions: $0.system, prompt: $0.user) }
        let output = try await model.cleanLine(instructions: fitted.prompt.system, prompt: fitted.prompt.user, maximumResponseTokens: reply)
        try Task.checkCancellation()
        let text = try DictationCleanupValidation.lineText(output, for: input, wholeDraft: wholeDraft)
        if rejectsDrift, let dictation = input.dictation,
           let drift = DictationCleanupGuard.drift(raw: input.text, cleaned: text, style: dictation.style, instructions: dictation.instructions) {
            throw OnDeviceCleanupError.drifted(drift)
        }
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
            Self.adapted(try DictationCleanupPrompt.take(dropContext ? Self.withoutRollingContext(input) : input, context: context))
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
        if rejectsDrift, let drift = DictationCleanupGuard.drift(raw: input.text, cleaned: text) { throw OnDeviceCleanupError.drifted(drift) }
        return text
    }

    /// Loads the model and the style's instructions before the first spoken line needs them (the Claude path writes its
    /// prompt cache at the same points). Never throws.
    public func warmDictation(_ style: DictationCleanupStyle) async {
        guard model.availability.isAvailable,
              let prompt = try? DictationCleanupPrompt.line(.init(sentenceID: "warm", sequence: 0, text: "Okay.", vocabulary: [],
                                                                  dictation: .init(style: style)), context: .init()) else { return }
        model.prewarm(instructions: Self.adapted(prompt).system)
    }
    public func warmDictationTake() async {
        guard model.availability.isAvailable,
              let prompt = try? DictationCleanupPrompt.take(.init(takeID: "warm", text: "Okay."), context: .init()) else { return }
        model.prewarm(instructions: Self.adapted(prompt).system)
    }

    /// Apple's small model translated German into English and opened with "Sure, here is the cleaned text:" on the
    /// shared prompt alone (#228 spike, iPhone 17). It gets the language and bare-text rules once more at the end of its
    /// instructions, where it heeds them; Claude's prompt stays byte-identical (its prompt cache reads that prefix).
    static let outputRules = """
        Final rules: write in the language of "text" exactly as the speaker used it. German stays German, English stays \
        English, mixed stays mixed. Never translate. The text field holds only the cleaned text: no greeting, lead-in, \
        label, quotation marks, note or explanation.
        """
    /// The shared prompt as the on-device model reads it (the eval counts this one).
    public static func adapted(_ prompt: DictationCleanupPrompt) -> DictationCleanupPrompt {
        .init(system: prompt.system + "\n\n" + outputRules, user: prompt.user)
    }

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

    /// A take waits `DictationTakeLimits.timeout` before the app gives up on it; on-device stops just before, so the take
    /// lands raw with a notice (never retried: a slow local model stays slow) instead of failing as a dropped call would.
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

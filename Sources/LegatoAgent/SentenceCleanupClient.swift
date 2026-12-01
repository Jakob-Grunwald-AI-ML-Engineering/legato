import Foundation
import LegatoClaude
import LegatoRoom

/// Which dictation prompt cleans a unit. `line`: the conservative cleanup (the Mac's live sentences; words kept as said).
/// `send`: the iPhone's staged send turns speech and spoken writing directions into the intended draft.
/// Each style has its own cached prompt prefix.
public enum DictationCleanupStyle: String, Sendable, Equatable {
    case line, send
}

/// What the cleanup-only dictation prompt sees besides the line: the previous cleaned lines and the field's text.
public struct DictationCleanupContext: Sendable, Equatable {
    public var previousLines: [String]
    public var textBeforeCursor: String
    public var style: DictationCleanupStyle
    public var instructions: String?
    public init(previousLines: [String] = [], textBeforeCursor: String = "", style: DictationCleanupStyle = .line,
                instructions: String? = nil) {
        self.previousLines = previousLines; self.textBeforeCursor = textBeforeCursor; self.style = style
        self.instructions = instructions
    }
}

public struct SentenceCleanupInput: Sendable {
    public let sentenceID: String
    public let sequence: Int
    public let text: String
    public let vocabulary: [String]
    /// Set for line-by-line dictation into a field: selects the cleanup-only prompt (cacheable, spoken
    /// formatting commands, line breaks kept) instead of the composer's copyedit.
    public let dictation: DictationCleanupContext?
    public init(sentenceID: String, sequence: Int, text: String, vocabulary: [String], dictation: DictationCleanupContext? = nil) {
        self.sentenceID = sentenceID; self.sequence = sequence; self.text = text; self.vocabulary = vocabulary; self.dictation = dictation
    }
}

/// How one cleanup request went, for diagnostics (no text). Times are milliseconds from sending the request.
public struct CleanupMetrics: Sendable, Equatable {
    public var model: String
    /// The first stream event of any kind (connection, TLS, request upload, time to first byte of the reply and the
    /// model's prefill); nil when none arrived.
    public var firstEventMs: Int?
    /// The first character of the tool input's `text` value: the model has begun the cleaned text.
    public var firstTextMs: Int?
    public var totalMs: Int
    public var inputTokens: Int?, outputTokens: Int?, cacheReadTokens: Int?, cacheCreationTokens: Int?
    public init(model: String, firstEventMs: Int? = nil, firstTextMs: Int? = nil, totalMs: Int = 0, inputTokens: Int? = nil,
                outputTokens: Int? = nil, cacheReadTokens: Int? = nil, cacheCreationTokens: Int? = nil) {
        self.model = model; self.firstEventMs = firstEventMs; self.firstTextMs = firstTextMs; self.totalMs = totalMs
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens; self.cacheCreationTokens = cacheCreationTokens
    }
}

public struct ValidatedSentence: Sendable {
    public let sentenceID: String
    public let sequence: Int
    public let text: String
    public let metrics: CleanupMetrics?
    public init(sentenceID: String, sequence: Int, text: String, metrics: CleanupMetrics? = nil) {
        self.sentenceID = sentenceID; self.sequence = sequence; self.text = text; self.metrics = metrics
    }
}

/// A cumulative preview. A section-based cleaner can name the exact number of source words it has covered.
public struct SentenceCleanupPreview: Sendable {
    public let text: String
    public let sourceWords: Int?

    public init(_ text: String, sourceWords: Int? = nil) {
        self.text = text
        self.sourceWords = sourceWords
    }
}

/// Nil resets the provisional display when a replacement request starts.
public typealias SentenceCleanupProgress = @Sendable (SentenceCleanupPreview?) async -> Void

public protocol SentenceCleaning: Sendable {
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence
    /// Provisional full text while the tool reply streams. Only the returned sentence is validated.
    func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence
    /// The line request's normal prompt and validation, with its intermediate text available for display.
    func cleanLine(_ input: SentenceCleanupInput, progress: @escaping SentenceCleanupProgress) async throws -> ValidatedSentence
    /// Writes the dictation prompt of `style` into the provider's prompt cache; failures are ignored.
    func warmDictation(_ style: DictationCleanupStyle) async
    /// Cleans a whole dictation take with one call (a plain text reply); the text, not yet guarded.
    func cleanTake(_ input: DictationTakeInput) async throws -> String
    /// Writes the take prompt into the provider's prompt cache; failures are ignored.
    func warmDictationTake() async
    /// Streams the take's cleaned text as deltas (their concatenation is the `cleanTake` result); throws when the
    /// call or its validation fails, after any deltas already yielded.
    func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error>
    /// True when this cleaner bounds the call itself, piece by piece, so the caller must not cut it off as a whole for its
    /// length (the Debug-only local pilot cleans any length section by section, each with its own timeout). Default false:
    /// the caller's timeout applies.
    func boundsItself(_ input: SentenceCleanupInput) -> Bool
    func boundsItself(_ input: DictationTakeInput) -> Bool
}
public extension SentenceCleaning {
    func boundsItself(_ input: SentenceCleanupInput) -> Bool { false }
    func boundsItself(_ input: DictationTakeInput) -> Bool { false }
    func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        try await clean(input)
    }

    func cleanLine(_ input: SentenceCleanupInput, progress: @escaping SentenceCleanupProgress) async throws -> ValidatedSentence {
        try await clean(input, preview: { await progress(SentenceCleanupPreview($0)) })
    }

    /// Conformers without streaming yield the whole result once.
    func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do { continuation.yield(try await self.cleanTake(input)); continuation.finish() }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func warmDictation(_ style: DictationCleanupStyle) async {}
    func cleanTake(_ input: DictationTakeInput) async throws -> String { throw SentenceCleanupError.invalidInput }
    func warmDictationTake() async {}
}

public enum SentenceCleanupError: Error, Sendable, Equatable {
    case invalidInput, unexpectedResponse, invalidIdentity, invalidText, incomplete, providerError, outputLimit, refused
}

/// Trims a streamed text like `trimmingCharacters(in: .whitespacesAndNewlines)` will at the end: leading whitespace
/// is dropped and trailing whitespace is held until a later character shows it is not the end.
public struct StreamTrimmer: Sendable {
    private var started = false
    private var held = ""
    public init() {}
    public mutating func push(_ chunk: String) -> String {
        var out = ""
        for scalar in chunk.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if started { held.unicodeScalars.append(scalar) }
            } else {
                started = true
                out += held; held = ""
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// Independent, local copyediting only. This client has no document or application capability.
public struct SentenceCleanupClient: SentenceCleaning {
    private let personalization: (@Sendable (String) async -> CleanupPersonalization)?
    private let client: any MessagesStreaming
    private let onUsage: @Sendable (String, Int, JSONValue) async -> Void
    /// The model for dictation cleanup, read per request so a settings change applies to the next sentence.
    private let model: @Sendable () -> ModelChoice
    /// The person's own instructions, appended to every dictation prompt (lines, sends, takes), read per request
    /// (`CleanupSettings`, their one owner).
    private let personalPrompt: @Sendable () -> String
    private static let maximumToolBytes = 65_536
    /// Reports cumulative numeric token metadata once for each attempted provider request,
    /// including partial counters on failure. Empty counters mean unavailable, not zero cost.
    /// `model` only applies to dictation (lines and takes); the composer's sentence copyedit stays on Haiku.
    public init(client: any MessagesStreaming, model: @escaping @Sendable () -> ModelChoice = { .haiku },
                personalPrompt: @escaping @Sendable () -> String = { "" },
                personalization: (@Sendable (String) async -> CleanupPersonalization)? = nil,
                onUsage: @escaping @Sendable (String, Int, JSONValue) async -> Void = { _, _, _ in }) {
        self.client = client; self.model = model; self.personalPrompt = personalPrompt; self.onUsage = onUsage
        self.personalization = personalization
    }

    public func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        try await clean(input, wholeDraft: false, onPreview: nil)
    }
    public func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        try await clean(input, wholeDraft: input.dictation?.style == .send, onPreview: preview)
    }
    public func cleanLine(_ input: SentenceCleanupInput, progress: @escaping SentenceCleanupProgress) async throws -> ValidatedSentence {
        try await clean(input, wholeDraft: false, onPreview: { await progress(SentenceCleanupPreview($0)) })
    }

    private func clean(_ input: SentenceCleanupInput, wholeDraft: Bool, onPreview: (@Sendable (String) async -> Void)?) async throws -> ValidatedSentence {
        try Task.checkCancellation()
        try DictationCleanupValidation.checkLine(input, wholeDraft: wholeDraft)
        let chosen = input.dictation == nil ? .haiku : model()
        let context = await requestContext(text: input.text, vocabulary: input.vocabulary, warming: input.sentenceID == "warm")
        let personal = personalPrompt()
        let request = try Self.request(input, model: chosen, wholeDraft: wholeDraft, context: context, personal: personal)
        let (submitted, metrics) = try await submission(of: request, tool: "submit_sentence", maxToolBytes: Self.maximumToolBytes,
                                                        usageID: input.sentenceID, usageSequence: input.sequence, model: chosen.rawValue, onPreview: onPreview)
        guard case .object(let fields) = submitted,
              Set(fields.keys) == ["sentenceID", "sequence", "text"],
              case .string(let sentenceID) = fields["sentenceID"],
              let sequence = try? fields["sequence"]?.decode(Int.self),
              sentenceID == input.sentenceID, sequence == input.sequence else { throw SentenceCleanupError.invalidIdentity }
        guard case .string(let output) = fields["text"] else { throw SentenceCleanupError.invalidText }
        let text = try DictationCleanupValidation.lineText(output, for: input, wholeDraft: wholeDraft)
        return .init(sentenceID: sentenceID, sequence: sequence, text: text, metrics: metrics)
    }
    /// Streams one forced tool call and returns its validated-shape input object (event discipline shared by every tool).
    private func submission(of request: Data, tool: String, maxToolBytes: Int, usageID: String, usageSequence: Int, model: String,
                            onPreview: (@Sendable (String) async -> Void)? = nil) async throws -> (JSONValue, CleanupMetrics) {
        let clock = ContinuousClock(), began = clock.now
        func elapsed() -> Int { let c = began.duration(to: clock.now).components; return Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000) }
        var firstEventMs: Int?, firstTextMs: Int?
        var index: Int?, initial: JSONValue?, fragments = "", closed = false, stopped = false
        // Blocks that are not the tool call (a model that cannot be forced to call the tool may write a short
        // text or thinking block first): their events are skipped.
        var skipped: Set<Int> = []
        var usageFields: [String: JSONValue] = [:]
        do {
            for try await event in client.stream(request: request) {
                try Task.checkCancellation()
                if firstEventMs == nil { firstEventMs = elapsed() }
                if stopped { throw SentenceCleanupError.unexpectedResponse }
                if event.event == "error" { throw SentenceCleanupError.providerError }
                guard event.data.utf8.count <= maxToolBytes,
                      let value = try? JSONDecoder().decode(JSONValue.self, from: Data(event.data.utf8)) else {
                    throw SentenceCleanupError.unexpectedResponse
                }
                Self.collectUsage(value, into: &usageFields)
                if ["content_block_start", "content_block_delta", "content_block_stop"].contains(event.event),
                   let i = Self.blockIndex(value) {
                    if event.event == "content_block_start", value["content_block"]?["type"] != .string("tool_use"), index == nil || i != index {
                        skipped.insert(i); continue
                    }
                    if skipped.contains(i) { continue }
                }
                switch event.event {
                case "content_block_start":
                    guard index == nil, let i = Self.blockIndex(value),
                          value["content_block"]?["type"] == .string("tool_use"),
                          value["content_block"]?["name"] == .string(tool),
                          case .string(let id) = value["content_block"]?["id"], !id.isEmpty,
                          case .object = value["content_block"]?["input"] else { throw SentenceCleanupError.unexpectedResponse }
                    index = i; initial = value["content_block"]?["input"]
                case "content_block_delta":
                    guard !closed, let index, Self.blockIndex(value) == index,
                          value["delta"]?["type"] == .string("input_json_delta"),
                          case .string(let fragment) = value["delta"]?["partial_json"],
                          fragments.utf8.count + fragment.utf8.count <= maxToolBytes else { throw SentenceCleanupError.unexpectedResponse }
                    fragments += fragment
                    if firstTextMs == nil, Self.hasBegunText(fragments) { firstTextMs = elapsed() }
                    if let onPreview, let text = Self.provisionalText(fragments) { await onPreview(text) }
                case "content_block_stop":
                    guard !closed, let index, Self.blockIndex(value) == index else { throw SentenceCleanupError.unexpectedResponse }
                    closed = true
                case "message_delta":
                    if let reason = value["delta"]?["stop_reason"], reason != .null, reason != .string("tool_use") {
                        if reason == .string("max_tokens") { throw SentenceCleanupError.outputLimit }
                        if reason == .string("refusal") { throw SentenceCleanupError.refused }
                        throw SentenceCleanupError.incomplete
                    }
                case "message_stop":
                    guard index != nil, closed else { throw SentenceCleanupError.incomplete }
                    stopped = true
                case "message_start", "ping": break
                default: throw SentenceCleanupError.unexpectedResponse
                }
            }
        } catch {
            await onUsage(usageID, usageSequence, .object(usageFields))
            throw error
        }
        await onUsage(usageID, usageSequence, .object(usageFields))
        try Task.checkCancellation()
        guard stopped, closed else { throw SentenceCleanupError.incomplete }
        let submitted: JSONValue
        if fragments.isEmpty {
            guard let initial else { throw SentenceCleanupError.incomplete }
            submitted = initial
        } else {
            guard initial == .object([:]), let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(fragments.utf8)) else {
                throw SentenceCleanupError.unexpectedResponse
            }
            submitted = parsed
        }
        return (submitted, Self.metrics(model: model, usage: usageFields, firstEventMs: firstEventMs, firstTextMs: firstTextMs, totalMs: elapsed()))
    }
    /// Whether the streamed tool input has reached the first character of its `text` value.
    static func hasBegunText(_ fragments: String) -> Bool {
        guard let key = fragments.range(of: "\"text\"") else { return false }
        let rest = fragments[key.upperBound...].drop { $0 == ":" || $0 == " " || $0 == "\n" }
        return rest.first == "\"" && rest.dropFirst().first != nil
    }
    /// Decode the JSON string only as far as complete escapes allow. A split escape waits for the next fragment.
    static func provisionalText(_ fragments: String) -> String? {
        guard let key = fragments.range(of: #""text"\s*:\s*""#, options: .regularExpression) else { return nil }
        let body = fragments[key.upperBound...]
        var escaped = false
        var end = body.endIndex
        for index in body.indices {
            let character = body[index]
            if escaped { escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "\"" { end = index; break }
        }
        let literal = "\"" + body[..<end] + "\""
        return try? JSONDecoder().decode(String.self, from: Data(literal.utf8))
    }
    static func metrics(model: String, usage: [String: JSONValue], firstEventMs: Int?, firstTextMs: Int?, totalMs: Int) -> CleanupMetrics {
        func count(_ key: String) -> Int? { if case .number(let n) = usage[key] { return Int(n) }; return nil }
        return .init(model: model, firstEventMs: firstEventMs, firstTextMs: firstTextMs, totalMs: totalMs, inputTokens: count("input_tokens"),
                     outputTokens: count("output_tokens"), cacheReadTokens: count("cache_read_input_tokens"), cacheCreationTokens: count("cache_creation_input_tokens"))
    }
    private static func collectUsage(_ value: JSONValue, into fields: inout [String: JSONValue]) {
        guard case .object(let usage) = value["usage"] ?? value["message"]?["usage"] else { return }
        let keys: Set<String> = ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
        for (key, counter) in usage where keys.contains(key) {
            if case .number(let count) = counter, count.isFinite, count >= 0 { fields[key] = counter }
        }
    }
    /// Streams one plain text reply and returns it (a take needs no tool: one call, one answer, and the first word
    /// is the first thing the model writes).
    private func reply(to request: Data, usageID: String, onFragment: ((String) async -> Void)?) async throws -> String {
        var index: Int?, text = "", closed = false, stopped = false
        var usageFields: [String: JSONValue] = [:]
        do {
            for try await event in client.stream(request: request) {
                try Task.checkCancellation()
                if stopped { throw SentenceCleanupError.unexpectedResponse }
                if event.event == "error" { throw SentenceCleanupError.providerError }
                guard event.data.utf8.count <= Self.maximumTakeBytes * 4,
                      let value = try? JSONDecoder().decode(JSONValue.self, from: Data(event.data.utf8)) else {
                    throw SentenceCleanupError.unexpectedResponse
                }
                Self.collectUsage(value, into: &usageFields)
                switch event.event {
                case "content_block_start":
                    guard index == nil, let i = Self.blockIndex(value), value["content_block"]?["type"] == .string("text") else {
                        throw SentenceCleanupError.unexpectedResponse
                    }
                    index = i
                case "content_block_delta":
                    guard !closed, let index, Self.blockIndex(value) == index, value["delta"]?["type"] == .string("text_delta"),
                          case .string(let fragment) = value["delta"]?["text"],
                          text.utf8.count + fragment.utf8.count <= Self.maximumTakeBytes * 2 else { throw SentenceCleanupError.unexpectedResponse }
                    text += fragment
                    if let onFragment { await onFragment(fragment) }
                case "content_block_stop":
                    guard !closed, let index, Self.blockIndex(value) == index else { throw SentenceCleanupError.unexpectedResponse }
                    closed = true
                case "message_delta":
                    if let reason = value["delta"]?["stop_reason"], reason != .null, reason != .string("end_turn") {
                        if reason == .string("max_tokens") { throw SentenceCleanupError.outputLimit }
                        if reason == .string("refusal") { throw SentenceCleanupError.refused }
                        throw SentenceCleanupError.incomplete
                    }
                case "message_stop":
                    guard index != nil, closed else { throw SentenceCleanupError.incomplete }
                    stopped = true
                case "message_start", "ping": break
                default: throw SentenceCleanupError.unexpectedResponse
                }
            }
        } catch {
            await onUsage(usageID, 0, .object(usageFields))
            throw error
        }
        await onUsage(usageID, 0, .object(usageFields))
        try Task.checkCancellation()
        guard stopped, closed else { throw SentenceCleanupError.incomplete }
        return text
    }
    private static func blockIndex(_ value: JSONValue) -> Int? {
        guard let index = try? value["index"]?.decode(Int.self), index >= 0 else { return nil }
        return index
    }
    /// Sorted keys (the prompt's encoder): the cached prompt prefix (tools before system) stays identical.
    private static var encoder: JSONEncoder { DictationCleanupPrompt.encoder }
    private static var maximumTakeBytes: Int { DictationCleanupValidation.maximumTakeBytes }

    public func cleanTake(_ input: DictationTakeInput) async throws -> String {
        try await takeText(input, onDelta: nil)
    }

    /// Streams the take's text: each yield continues the last, and together they are exactly the validated result
    /// (ends trimmed, so held-back whitespace comes with the next word). A failure (including a result that fails
    /// validation) finishes the stream with the error after whatever was already yielded.
    public func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await self.takeText(input) { continuation.yield($0) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func takeText(_ input: DictationTakeInput, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        try Task.checkCancellation()
        try DictationCleanupValidation.checkTake(input)
        var trimmer = StreamTrimmer()
        let context = await requestContext(text: input.text, vocabulary: input.vocabulary, warming: input.takeID == "warm")
        let output = try await reply(to: try Self.takeRequest(input, model: model(), context: context, personal: personalPrompt()), usageID: input.takeID, onFragment: onDelta == nil ? nil : { fragment in
            let delta = trimmer.push(fragment)
            if !delta.isEmpty { onDelta?(delta) }
        })
        return try DictationCleanupValidation.takeText(output)
    }
    public func warmDictationTake() async {
        _ = try? await cleanTake(.init(takeID: "warm", text: "Okay."))
    }
    /// A line's call is forced, so the model cannot decline in words: this field must say what it always has to hold.
    private static let cleanedTextDescription = "The complete cleaned text, every meaningful word of the input in order, however long or unusual. Never a placeholder, stub, summary or note."
    private func requestContext(text: String, vocabulary: [String], warming: Bool) async -> CleanupPersonalization {
        await DictationCleanupPrompt.personalization(text: text, vocabulary: vocabulary, warming: warming, using: personalization)
    }

    private static func takeRequest(_ input: DictationTakeInput, model: ModelChoice, context: CleanupPersonalization, personal: String) throws -> Data {
        let prompt = try DictationCleanupPrompt.take(input, context: context, personal: personal)
        let request: JSONValue = .object([
            "model": .string(model.rawValue), "max_tokens": .number(Double(DictationTakeLimits.maxTokens(characters: input.text.count))),
            "stream": .bool(true), "thinking": Self.thinking(model),
            "system": .array([.object(["type": .string("text"), "text": .string(prompt.system), "cache_control": dictationCache])]),
            "messages": .array([.object(["role": .string("user"), "content": .string(prompt.user)])])])
        return try encoder.encode(request)
    }

    /// A cheap real request with the dictation prompt: the cache entry (tools + system) is written before the
    /// first spoken line needs it. `max_tokens: 0` is not available on a streaming request.
    public func warmDictation(_ style: DictationCleanupStyle) async {
        _ = try? await clean(.init(sentenceID: "warm", sequence: 0, text: "Okay.", vocabulary: [], dictation: .init(style: style)))
    }
    /// Cleanup needs no thinking. Haiku takes `disabled`; Sonnet 5.5 rejects it and wants `between_tools` (the model
    /// config's own value), and it does not support a forced tool call either (`toolChoice`).
    private static func thinking(_ model: ModelChoice) -> JSONValue { model.thinking }
    /// Haiku is forced to call the tool; models that cannot be forced are asked to (a text block before the call is skipped).
    private static func toolChoice(_ model: ModelChoice) -> JSONValue {
        model == .haiku ? .object(["type": .string("tool"), "name": .string("submit_sentence")]) : .object(["type": .string("auto")])
    }
    /// Dictation comes in bursts often more than 5 minutes apart: the 1-hour TTL lets a burst read the previous one's entry.
    static let dictationCache: JSONValue = .object(["type": .string("ephemeral"), "ttl": .string("1h")])
    private static let sentTextDescription = "The finished text the speaker intends, including the result of any spoken writing directions. Return only the text to insert."
    /// The tool's text description of a dictation style: in the cached prefix with the system prompt, fixed per style.
    /// The prompt cache needs 512 tokens on Haiku 5.5 (prompt-caching docs); the prompt and tool are above it.
    static func textDescription(_ style: DictationCleanupStyle) -> String {
        style == .line ? cleanedTextDescription : sentTextDescription
    }
    /// A dictated unit's cleaned text is about its own length (one token per 2 characters is generous for German), plus the
    /// tool call's identity fields; a limit sized to the unit, not a flat 1024. Never below 384, never above 4096.
    /// A send may add line breaks, list markers and a little rephrasing: 128 tokens more.
    static func lineMaxTokens(characters: Int, style: DictationCleanupStyle = .line) -> Int {
        min(4096, max(384, max(0, characters) / 2 + (style == .send ? 384 : 256)))
    }
    private static func request(_ input: SentenceCleanupInput, model: ModelChoice, wholeDraft: Bool, context: CleanupPersonalization,
                                personal: String) throws -> Data {
        typealias Schema = ToolSchema.Schema
        let style = input.dictation?.style ?? .line
        // Dictation keeps the tool byte-identical between requests (the identity enum would change the cached prefix).
        let tool = ToolSchema(name: "submit_sentence", description: "Submit this sentence's local copyedit once. Copy sentenceID and sequence exactly.",
            properties: ["sentenceID": Schema(type: "string", enumValues: input.dictation == nil ? [input.sentenceID] : nil),
                         "sequence": Schema(type: "integer"), "text": Schema(type: "string", description: input.dictation == nil ? nil : textDescription(style))],
            required: ["sentenceID", "sequence", "text"])
        let prompt = try DictationCleanupPrompt.line(input, context: context, personal: personal)
        let characters = input.text.count + (input.dictation?.instructions?.count ?? 0)
        let budget = wholeDraft ? DictationTakeLimits.maxTokens(characters: characters) : Self.lineMaxTokens(characters: characters, style: style)
        let request: JSONValue = .object([
            "model": .string(model.rawValue), "max_tokens": .number(Double(input.dictation == nil ? 1024 : budget)),
            "stream": .bool(true), "thinking": Self.thinking(model),
            "system": input.dictation == nil ? .string(prompt.system)
                : .array([.object(["type": .string("text"), "text": .string(prompt.system), "cache_control": dictationCache])]),
            "messages": .array([.object(["role": .string("user"), "content": .string(prompt.user)])]),
            "tools": try .encoding([tool]), "tool_choice": Self.toolChoice(model)])
        return try encoder.encode(request)
    }
}

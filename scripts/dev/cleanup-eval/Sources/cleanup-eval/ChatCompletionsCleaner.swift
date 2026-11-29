import Foundation
import LegatoAgent
import LegatoRoom

/// The eval's generic arm: any OpenAI-compatible chat-completions endpoint (a local `mlx_lm.server` from
/// `serve-local.sh`, or Bedrock through `bedrock-bridge.py`) reads the app's assembled prompt (`DictationCleanupPrompt`,
/// full or compact) as one system and one user message and replies in plain text. Its text goes through the same
/// validation (`DictationCleanupValidation`) as every engine; the eval then runs the app's guards and scorer.
struct ChatCompletionsCleaner: SentenceCleaning {
    struct Endpoint: Sendable {
        /// The full URL of the chat-completions route (`http://127.0.0.1:8080/v1/chat/completions`).
        var url: URL
        /// The `model` field of the request.
        var model: String
        /// Nil leaves the server's default (a model may reject the field).
        var temperature: Double?
        /// Merged into the request body (`chat_template_kwargs`, `reasoning_effort`, …).
        var extra: [String: JSONValue]
        var timeout: TimeInterval = 180
    }

    let endpoint: Endpoint
    let variant: DictationCleanupPrompt.Variant
    let usage: UsageLog

    /// The messages this arm sends for a line or a take. `cleanup-eval prompts` exports the same text as fine-tuning
    /// prompts, so a tuned model trains on exactly what it reads here.
    static func prompt(line input: SentenceCleanupInput, variant: DictationCleanupPrompt.Variant) throws -> DictationCleanupPrompt {
        try DictationCleanupPrompt.line(input, context: .init(vocabulary: input.vocabulary), variant: variant).textReply(variant)
    }
    static func prompt(take input: DictationTakeInput, variant: DictationCleanupPrompt.Variant) throws -> DictationCleanupPrompt {
        try DictationCleanupPrompt.take(input, context: .init(vocabulary: input.vocabulary), variant: variant).textReply(variant)
    }

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        try DictationCleanupValidation.checkLine(input, wholeDraft: false)
        let prompt = try Self.prompt(line: input, variant: variant)
        let characters = input.text.count + (input.dictation?.instructions?.count ?? 0)
        let output = try await complete(prompt, maxTokens: DictationTakeLimits.maxTokens(characters: characters), id: input.sentenceID)
        let text = try DictationCleanupValidation.lineText(output, for: input, wholeDraft: false)
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: text)
    }

    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        try DictationCleanupValidation.checkTake(input)
        let prompt = try Self.prompt(take: input, variant: variant)
        return try DictationCleanupValidation.takeText(try await complete(prompt, maxTokens: DictationTakeLimits.maxTokens(characters: input.text.count), id: input.takeID))
    }

    /// No prompt cache to write ahead: a local server caches the system prefix on the first real request.
    func warmDictation(_ style: DictationCleanupStyle) async {}
    func warmDictationTake() async {}

    private func complete(_ prompt: DictationCleanupPrompt, maxTokens: Int, id: String) async throws -> String {
        var body: [String: JSONValue] = [
            "model": .string(endpoint.model), "max_tokens": .number(Double(maxTokens)), "stream": .bool(false),
            "messages": .array([.object(["role": .string("system"), "content": .string(prompt.system)]),
                                .object(["role": .string("user"), "content": .string(prompt.user)])]),
        ]
        if let temperature = endpoint.temperature { body["temperature"] = .number(temperature) }
        body.merge(endpoint.extra) { _, extra in extra }
        var request = URLRequest(url: endpoint.url, timeoutInterval: endpoint.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw ChatCompletionsError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard var text = reply.choices.first?.message.content else { throw ChatCompletionsError.noText }
        // A model that thinks despite being told not to: its reasoning is not the text (counted, then dropped).
        var thought = false
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]); thought = true }
        await usage.add(id: id, .init(promptTokens: reply.usage?.prompt_tokens, completionTokens: reply.usage?.completion_tokens,
                                      cachedTokens: reply.usage?.prompt_tokens_details?.cached_tokens, thought: thought,
                                      finishReason: reply.choices.first?.finish_reason))
        return text
    }

    private struct Reply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { var content: String? }
            var message: Message
            var finish_reason: String?
        }
        struct Usage: Decodable {
            struct Details: Decodable { var cached_tokens: Int? }
            var prompt_tokens: Int?, completion_tokens: Int?
            var prompt_tokens_details: Details?
        }
        var choices: [Choice]
        var usage: Usage?
    }
}

enum ChatCompletionsError: Error, CustomStringConvertible {
    case http(Int), noText
    var description: String {
        switch self {
        case .http(let status): "http\(status)"
        case .noText: "no_text"
        }
    }
}

/// Tokens one chat-completions call reported (the server's own counts), keyed by sentence or take ID.
struct CallUsage: Codable, Sendable, Equatable {
    var promptTokens: Int?, completionTokens: Int?
    /// Prompt tokens served from the server's prompt cache (`mlx_lm.server`: the system prefix); nil when not reported.
    var cachedTokens: Int?
    /// The reply held a `</think>` block that was dropped.
    var thought: Bool
    var finishReason: String?
}

actor UsageLog {
    private var calls: [String: CallUsage] = [:]
    func add(id: String, _ usage: CallUsage) { calls[id] = usage }
    func take(_ id: String) -> CallUsage? { calls.removeValue(forKey: id) }
}

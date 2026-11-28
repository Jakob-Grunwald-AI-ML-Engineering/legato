import Foundation
import FoundationModels
import Synchronization
import Testing
import LegatoAgent
@testable import LegatoOnDevice

/// A scripted model: counts a token per four bytes, returns fixed text, records what it was asked.
private final class FakeModel: OnDeviceLanguageModel {
    struct Call: Sendable { var instructions: String; var prompt: String; var maximumResponseTokens: Int }
    let availability: OnDeviceCleanupAvailability
    let contextSize: Int
    let reply: String
    let failure: OnDeviceCleanupError?
    let calls = Mutex<[Call]>([])
    let warmed = Mutex<[String]>([])
    init(availability: OnDeviceCleanupAvailability = .available, contextSize: Int = 4096, reply: String = "Hello, Anna.",
         failure: OnDeviceCleanupError? = nil) {
        self.availability = availability; self.contextSize = contextSize; self.reply = reply; self.failure = failure
    }
    private func count(_ text: String) -> OnDeviceTokenCount { .init(tokens: text.utf8.count / 4, measured: true) }
    func lineTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount { count(instructions + prompt) }
    func takeTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount { count(instructions + prompt) }
    func cleanLine(instructions: String, prompt: String, maximumResponseTokens: Int) async throws -> String {
        calls.withLock { $0.append(.init(instructions: instructions, prompt: prompt, maximumResponseTokens: maximumResponseTokens)) }
        if let failure { throw failure }
        return reply
    }
    func streamTake(instructions: String, prompt: String, maximumResponseTokens: Int) -> AsyncThrowingStream<String, any Error> {
        calls.withLock { $0.append(.init(instructions: instructions, prompt: prompt, maximumResponseTokens: maximumResponseTokens)) }
        let words = reply.split(separator: " ", omittingEmptySubsequences: false)
        let failure = failure
        return AsyncThrowingStream { continuation in
            if let failure { continuation.finish(throwing: failure); return }
            for end in words.indices { continuation.yield(words[...end].joined(separator: " ")) }
            continuation.finish()
        }
    }
    func prewarm(instructions: String) { warmed.withLock { $0.append(instructions) } }
}

private func line(_ text: String = "hello anna", previous: [String] = [], before: String = "") -> SentenceCleanupInput {
    .init(sentenceID: "line-7", sequence: 7, text: text, vocabulary: ["Anna"], dictation: .init(previousLines: previous, textBeforeCursor: before))
}

@Test func aLineKeepsItsIdentityAndReadsTheSharedPrompt() async throws {
    let model = FakeModel(reply: "  Hello, Anna. ")
    let result = try await OnDeviceSentenceCleaner(model: model).clean(line(previous: ["Hi."]))
    #expect(result.sentenceID == "line-7" && result.sequence == 7, "Identity is copied by code, not by the model")
    #expect(result.text == "Hello, Anna.")
    #expect(result.metrics?.model == OnDeviceSentenceCleaner.modelName)
    let call = try #require(model.calls.withLock { $0.first })
    let shared = try DictationCleanupPrompt.line(line(previous: ["Hi."]), context: .init(vocabulary: ["Anna"]))
    #expect(call.instructions.hasPrefix(shared.system) && call.instructions.hasSuffix(OnDeviceSentenceCleaner.outputRules), "Claude's prompt, then the language rules")
    #expect(call.prompt == shared.user)
}

@Test func theRollingContextGoesFirstWhenThePromptDoesNotFit() async throws {
    let history = String(repeating: "earlier words ", count: 400)
    let base = try DictationCleanupPrompt.line(line(), context: .init(vocabulary: ["Anna"]))
    // Room for the prompt without context, not with it.
    let window = (base.system + base.user).utf8.count / 4 + 600
    let sizes = Mutex<[OnDevicePromptSize]>([])
    let model = FakeModel(contextSize: window)
    _ = try await OnDeviceSentenceCleaner(model: model, onPromptSize: { size in sizes.withLock { $0.append(size) } })
        .clean(line(previous: [history], before: history))
    let prompt = try #require(model.calls.withLock { $0.first }).prompt
    #expect(!prompt.contains("earlier words"))
    #expect(sizes.withLock { $0 }.first?.droppedContext == true)

    let tight = FakeModel(contextSize: 100)
    await #expect(throws: OnDeviceCleanupError.contextTooLarge) { _ = try await OnDeviceSentenceCleaner(model: tight).clean(line()) }
    #expect(tight.calls.withLock { $0 }.isEmpty, "A prompt that cannot fit is never sent")
}

@Test func anUnavailableModelFailsTypedBeforeAnyRequest() async throws {
    let model = FakeModel(availability: .unavailable(.appleIntelligenceOff))
    let cleaner = OnDeviceSentenceCleaner(model: model)
    await #expect(throws: OnDeviceCleanupError.unavailable(.appleIntelligenceOff)) { _ = try await cleaner.clean(line()) }
    await #expect(throws: OnDeviceCleanupError.unavailable(.appleIntelligenceOff)) { _ = try await cleaner.cleanTake(.init(takeID: "t", text: "hi there")) }
    await cleaner.warmDictation(.line)
    #expect(model.calls.withLock { $0 }.isEmpty && model.warmed.withLock { $0 }.isEmpty)
    #expect(OnDeviceCleanupError.unavailable(.appleIntelligenceOff).notice.contains("Apple Intelligence is turned off"))
}

@Test func aTakeStreamsDeltasThatJoinToTheValidatedText() async throws {
    let model = FakeModel(reply: "So the release is on Friday. ")
    var deltas: [String] = []
    for try await delta in OnDeviceSentenceCleaner(model: model).cleanTakeStream(.init(takeID: "t", text: "so um the release is on friday")) {
        deltas.append(delta)
    }
    #expect(deltas.joined() == "So the release is on Friday.")
    #expect(deltas.count > 1)
}

@Test func aGuardrailFailureLeavesTypedForTheRawTranscript() async throws {
    let model = FakeModel(failure: .guardrail)
    await #expect(throws: OnDeviceCleanupError.guardrail) { _ = try await OnDeviceSentenceCleaner(model: model).clean(line()) }
    // The take cleaner lands the raw text at once (no retry) for any on-device failure.
    let result = await DictationTakeCleaner(cleaner: OnDeviceSentenceCleaner(model: model)).clean(.init(takeID: "t", text: "hello there"))
    #expect(result == .unavailable)
    #expect(model.calls.withLock { $0 }.count == 2, "One line call, one take call: nothing retried")
}

/// The keyboard spike's failure (#228): German in, English out behind "Sure, here is the cleaned text:". The cleaner
/// fails typed, so the raw words land with a notice at once; nothing is retried.
@Test func aTranslationOrALeadInFailsTypedAndTheRawWordsLand() async throws {
    let german = "ähm also ich wollte nur kurz sagen dass das treffen morgen um drei uhr stattfindet bitte bringt die unterlagen mit"
    let english = "I just wanted to say that the meeting is tomorrow at three o'clock. Please bring the documents."
    let translated = FakeModel(reply: english)
    await #expect(throws: OnDeviceCleanupError.drifted(.language)) { _ = try await OnDeviceSentenceCleaner(model: translated).clean(line(german)) }
    let take = await DictationTakeCleaner(cleaner: OnDeviceSentenceCleaner(model: translated)).clean(.init(takeID: "t", text: german))
    #expect(take == .unavailable, "The raw take goes in")
    #expect(translated.calls.withLock { $0 }.count == 2, "One line call, one take call: nothing retried")

    let prefaced = FakeModel(reply: "Sure, here is the cleaned text:\n\nAlso, ich wollte nur kurz sagen, dass das Treffen morgen um drei Uhr stattfindet.")
    await #expect(throws: OnDeviceCleanupError.drifted(.leadIn)) { _ = try await OnDeviceSentenceCleaner(model: prefaced).clean(line(german)) }
    #expect(OnDeviceCleanupError.drifted(.language).notice.contains("changed the language"))

    // A staged send that asks for English may answer in English.
    let asked = SentenceCleanupInput(sentenceID: "s", sequence: 0, text: german, vocabulary: [],
                                     dictation: .init(style: .send, instructions: "auf Englisch bitte"))
    #expect(try await OnDeviceSentenceCleaner(model: translated).clean(asked).text == english)
    // The eval scores the model's own text.
    #expect(try await OnDeviceSentenceCleaner(model: translated, rejectsDrift: false).clean(line(german)).text == english)
}

@Test func aSlowTakeEndsTypedJustBeforeTheAppStopsWaiting() async throws {
    #expect(OnDeviceSentenceCleaner.deadline(characters: 0) == .milliseconds(3700))
    await #expect(throws: OnDeviceCleanupError.timedOut) {
        _ = try await OnDeviceSentenceCleaner.within(.milliseconds(20)) { try await Task.sleep(for: .seconds(5)); return "late" }
    }
    #expect(try await OnDeviceSentenceCleaner.within(.seconds(5)) { "soon" } == "soon")
}

@Test func frameworkErrorsMapToTypedCleanupErrors() {
    typealias G = LanguageModelSession.GenerationError
    let context = G.Context(debugDescription: "test")
    func mapped(_ error: G) -> OnDeviceCleanupError? { SystemOnDeviceModel.map(error) as? OnDeviceCleanupError }
    #expect(mapped(.guardrailViolation(context)) == .guardrail)
    #expect(mapped(.refusal(.init(transcriptEntries: []), context)) == .guardrail)
    #expect(mapped(.exceededContextWindowSize(context)) == .contextTooLarge)
    #expect(mapped(.unsupportedLanguageOrLocale(context)) == .unsupportedLanguage)
    #expect(mapped(.rateLimited(context)) == .rateLimited)
    #expect(mapped(.assetsUnavailable(context)) == .assetsUnavailable)
    #expect(mapped(.decodingFailure(context)) == .failed)
    #expect(mapped(.concurrentRequests(context)) == .failed)
    #expect(SystemOnDeviceModel.map(CancellationError()) is CancellationError, "Cancellation stays cancellation")
    #expect(SystemOnDeviceModel.availability(.unavailable(.appleIntelligenceNotEnabled)) == .unavailable(.appleIntelligenceOff))
    #expect(SystemOnDeviceModel.availability(.unavailable(.deviceNotEligible)) == .unavailable(.deviceNotEligible))
    #expect(SystemOnDeviceModel.availability(.unavailable(.modelNotReady)) == .unavailable(.modelNotReady))
}

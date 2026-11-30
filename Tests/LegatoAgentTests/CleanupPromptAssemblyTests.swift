import CryptoKit
import Foundation
import Synchronization
import Testing
import LegatoClaude
import LegatoRoom
@testable import LegatoAgent

/// Records every request and ends each stream at once (the requests' bytes are all these tests read).
private final class RecordingMessages: MessagesStreaming {
    let requests = Mutex<[Data]>([])
    func stream(request: Data) -> AsyncThrowingStream<SSEEvent, any Error> {
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.finish() }
    }
}

private let examples = CleanupPersonalization(vocabulary: ["Legato", "Soniox"],
                                              examples: [.init(before: "legato app", after: "Legato app")])

/// Every request shape Claude receives, built through the client's public calls.
private func requests(personalization: CleanupPersonalization?) async -> [Data] {
    let recorder = RecordingMessages()
    var context: (@Sendable (String) async -> CleanupPersonalization)?
    if let personalization { context = { @Sendable _ in personalization } }
    let haiku = SentenceCleanupClient(client: recorder, model: { .haiku }, personalization: context)
    let sonnet = SentenceCleanupClient(client: recorder, model: { .sonnet }, personalization: context)
    let recent = [RecentTake(raw: "legato is great", cleaned: "Legato is great.", wasCleaned: true, date: Date(timeIntervalSince1970: 0))]
    _ = try? await haiku.clean(.init(sentenceID: "s-1", sequence: 1, text: "hello morgan", vocabulary: ["Morgan"]))
    _ = try? await haiku.clean(.init(sentenceID: "s-2", sequence: 2, text: "new line please", vocabulary: ["Anna"],
        dictation: .init(previousLines: ["Hi Anna,", "Thanks."], textBeforeCursor: "Dear Anna,\n")))
    _ = try? await sonnet.clean(.init(sentenceID: "s-3", sequence: 3, text: "um so the plan is ready", vocabulary: [],
        dictation: .init(previousLines: ["One."], textBeforeCursor: "Notes:")))
    _ = try? await haiku.clean(.init(sentenceID: "s-4", sequence: 4, text: "dear anna thanks best regards", vocabulary: ["Jakob"],
        dictation: .init(textBeforeCursor: "", style: .send, instructions: "make it formal")))
    _ = try? await haiku.clean(.init(sentenceID: "s-5", sequence: 5, text: "dear anna thanks best regards", vocabulary: [],
        dictation: .init(style: .send, instructions: "make it formal")), preview: { _ in })
    _ = try? await haiku.clean(.init(sentenceID: "s-6", sequence: 6, text: "fix this", vocabulary: [],
        writingSettings: nil))
    _ = try? await haiku.cleanTake(.init(takeID: "t-1", text: "so um the release is on friday", vocabulary: ["Legato"],
        recentTakes: recent, textBeforeCursor: String(repeating: "x", count: 700), fieldDocument: false))
    _ = try? await sonnet.cleanTake(.init(takeID: "t-2", text: "the release is friday", vocabulary: [], recentTakes: [],
        textBeforeCursor: "", fieldDocument: true, rawWords: "the release is on friday um"))
    await haiku.warmDictation(.line)
    await haiku.warmDictation(.send)
    await haiku.warmDictationTake()
    return recorder.requests.withLock { $0 }
}

private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// Claude's request bytes, taken before the prompt assembly moved into `DictationCleanupPrompt`: they must not change
/// (the prompt cache reads a byte-identical prefix, and the eval's numbers compare like with like).
@Test func claudeRequestBytesAreUnchangedByThePromptExtraction() async throws {
    let plain = await requests(personalization: nil).map(digest)
    let personalized = await requests(personalization: examples).map(digest)
    #expect(plain == expectedPlain, "\(plain)")
    #expect(personalized == expectedPersonalized, "\(personalized)")
}

private let expectedPlain = [
    "dfdeecb66d147ab07077ad8d46d390f11b6784bc34d8353c51175a80fabd73ce", "0c026ef53140d3d0d9f27ddee731c11b494c64ead3a449e4a13ba7274e6bab04",
    "095a1370b4a8ca62af9c4e1ca082c4c801e5e5639e973286050077f1166570ed", "01f34bcfa387d0b49147b9a0f52d09bc71a325d8cb08a6da6aed5b0682ce6bf5",
    "72eb2e806f191609c3abbf0b4ffa0b74f1412ea961f84745493c30b22130018a", "9cc699c3922067fabcfb7146fed3321c5a3e163405bfdfb465d97d7a73e9bf1f",
    "fba08880b82d0919738b82c06c0802ca2cf1b9fadd058f149b7655b7c5549174", "2a98cdc0470133729ab69c181e03a96fdb5dec430d43abfe0d955fea9dfe5c3b",
    "81810ba962138b0d388970eee12de97449858c5db0d3201b0095cad481b2e7c1", "c5a8f36cd266015d085dfa05a14796181d6702d644b0f8412f909a5e86d098b0",
    "1a4cfe386d64ac9a9ac6701d8abd4aef6760f6d8b203cd1fa3e25b28a95c5e53",
]
private let expectedPersonalized = [
    "4d6073190762d98e9148ea7475a06bb7113ce48cf508859167aa88fb91d2e4e5", "2dfb0c6243f97b5137ded8a5b1d2287ee98490f065a23587934602f46cf9eb04",
    "dc9b03a2394cecffbca45dbb65291f97357f01e3f334662aed8bd14ffcac7776", "fe8cd5775c8a325815b60a3834401e75c19cba741b62f73dc01a79866dbbba11",
    "a2e6369703eceb57ee7cb93a85c5affb66c543db890d09b336bd2fabf25faf14", "d48fde2b1afb642446a4213f53491d654eff195317f42a29d516aa7b7a090f50",
    "bd63ad1b372a3a4d77d93360c79575056b6799c12696a597183a7990adaa7a73", "ff06a8763df4421d27fff4570b29b22331336e630a15844fd2b4b2d7b1b0e2fc",
    "81810ba962138b0d388970eee12de97449858c5db0d3201b0095cad481b2e7c1", "c5a8f36cd266015d085dfa05a14796181d6702d644b0f8412f909a5e86d098b0",
    "1a4cfe386d64ac9a9ac6701d8abd4aef6760f6d8b203cd1fa3e25b28a95c5e53",
]

/// The compact variant (cleanup eval) swaps only the system text of a line or a take; the data the model reads, a staged
/// send and the shipped full prompt stay as they are. A plain-text reply gets the final rules only on the full prompt.
@Test func theCompactPromptSwapsOnlyTheSystemTextOfLinesAndTakes() throws {
    let line = SentenceCleanupInput(sentenceID: "s", sequence: 1, text: "um hello anna", vocabulary: ["Anna"], dictation: .init())
    let send = SentenceCleanupInput(sentenceID: "s", sequence: 1, text: "um hello anna", vocabulary: [], dictation: .init(style: .send))
    let take = DictationTakeInput(takeID: "t", text: "so um the release is on friday")
    let context = CleanupPersonalization(vocabulary: ["Anna"])
    let compact = PromptLayers.dictationCleanupCompact()
    #expect(!compact.isEmpty && compact.count < PromptLayers.dictationCleanup().count / 2)
    let fullLine = try DictationCleanupPrompt.line(line, context: context)
    let compactLine = try DictationCleanupPrompt.line(line, context: context, variant: .compact)
    #expect(compactLine.system == compact && compactLine.user == fullLine.user && fullLine.system == PromptLayers.dictationCleanup())
    let compactTake = try DictationCleanupPrompt.take(take, context: context, variant: .compact)
    let fullTake = try DictationCleanupPrompt.take(take, context: context)
    #expect(compactTake.system == compact && compactTake.user == fullTake.user)
    let compactSend = try DictationCleanupPrompt.line(send, context: context, variant: .compact)
    let fullSend = try DictationCleanupPrompt.line(send, context: context)
    #expect(compactSend == fullSend)
    #expect(fullLine.textReply(.full).system == fullLine.system + "\n\n" + DictationCleanupPrompt.textReplyRules)
    #expect(compactLine.textReply(.compact) == compactLine)
}

/// A chunk pass (`DictationCleanupPipeline.cleanAhead`) asks Claude in the same continuous conversation as a line: the take's
/// earlier lines, then its own frozen sentences, as previous lines, and the text before the cursor. Its bytes are exactly a
/// line's request with that context (one owner, the same cacheable prefix), and they are pinned like the others.
@Test func aChunkPassAsksClaudeWithTheTakesEarlierLinesAndTheTextBefore() async throws {
    let recorder = RecordingMessages()
    let haiku = SentenceCleanupClient(client: recorder, model: { .haiku }, personalization: nil)
    let pipeline = DictationCleanupPipeline(cleaner: haiku, timeout: .seconds(5)) { _ in }
    await pipeline.submit(sequence: 0, lineID: "s-0", raw: "we leave at five.", textBefore: "Plan:")
    while recorder.requests.withLock({ $0.count }) < 1 { try await Task.sleep(for: .milliseconds(2)) }
    _ = await pipeline.cleanAhead(lineID: "s-chunk-4", sequence: 1, raw: "and fuel for two days",
                                  textBefore: "Plan: we leave at five. Bring the charts.", earlier: ["Bring the charts."])
    let chunk = try #require(recorder.requests.withLock { $0.last })
    let body = String(decoding: chunk, as: UTF8.self)
    #expect(body.contains(#"\"previousLines\":[\"we leave at five.\",\"Bring the charts.\"]"#), "\(body)")
    #expect(body.contains(#"\"textBeforeCursor\":\"Plan: we leave at five. Bring the charts.\""#))
    _ = try? await haiku.clean(.init(sentenceID: "s-chunk-4", sequence: 1, text: "and fuel for two days", vocabulary: [],
        dictation: .init(previousLines: ["we leave at five.", "Bring the charts."], textBeforeCursor: "Plan: we leave at five. Bring the charts.")))
    let line = try #require(recorder.requests.withLock { $0.last })
    #expect(chunk == line, "A chunk pass is a line's request with its context")
    #expect(digest(chunk) == expectedChunkPass, "\(digest(chunk))")
}

private let expectedChunkPass = "a18576c6719a372987816d5dac8e6c666449cb1cf756e1e688e1e0054ed88d9a"

/// A chunk-mode tap's final whole pass is a staged unit's line request (`DictationCleanupPipeline.submit`, the send prompt) over
/// all of the unit's raw words, frozen sentences included, in the same continuous conversation: the take's earlier lines as
/// previous lines and the text before the unit. Its bytes are exactly that line's request, and they are pinned like the others.
@Test func aChunkTapsWholePassAsksClaudeForTheWholeUnitAsALine() async throws {
    let recorder = RecordingMessages()
    let haiku = SentenceCleanupClient(client: recorder, model: { .haiku }, personalization: nil)
    let pipeline = DictationCleanupPipeline(cleaner: haiku, style: .send, timeout: .seconds(5)) { _ in }
    await pipeline.submit(sequence: 0, lineID: "s-0", raw: "good morning team", textBefore: "", allowsEmpty: true)
    while recorder.requests.withLock({ $0.count }) < 1 { try await Task.sleep(for: .milliseconds(2)) }
    await pipeline.submit(sequence: 1, lineID: "s-1", raw: "we leave at five. bring the charts please. and fuel for two days",
                          textBefore: "good morning team.", allowsEmpty: true)
    while recorder.requests.withLock({ $0.count }) < 2 { try await Task.sleep(for: .milliseconds(2)) }
    let tap = try #require(recorder.requests.withLock { $0.last })
    let body = String(decoding: tap, as: UTF8.self)
    #expect(body.contains("we leave at five. bring the charts please. and fuel for two days"), "\(body)")
    #expect(body.contains(#"\"previousLines\":[\"good morning team\"]"#), "\(body)")
    _ = try? await haiku.clean(.init(sentenceID: "s-1", sequence: 1, text: "we leave at five. bring the charts please. and fuel for two days",
        vocabulary: [], dictation: .init(previousLines: ["good morning team"], textBeforeCursor: "good morning team.", style: .send)))
    let line = try #require(recorder.requests.withLock { $0.last })
    #expect(tap == line, "The whole pass is a staged line's request with its context")
    #expect(digest(tap) == expectedChunkTap, "\(digest(tap))")
}

private let expectedChunkTap = "cc8b705ec675a036a975ef258f8d6e85c1d432897733b171eaaacc34efe47971"

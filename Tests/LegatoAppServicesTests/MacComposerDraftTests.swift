import Foundation
import Testing
import LegatoAgent
import LegatoClaude
import LegatoCore
import LegatoRoom
import Synchronization
@testable import LegatoAppServices

private final class WritingRequestRecorder: MessagesStreaming {
    let bodies = Mutex<[Data]>([])
    func stream(request: Data) -> AsyncThrowingStream<SSEEvent, any Error> {
        bodies.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.finish(throwing: SentenceCleanupError.providerError) }
    }
}

private actor DraftHistory: HistoryStore {
    private var entries: [DictationEntry] = []
    private var rejectsWrites = false
    func rejectWrites(_ rejected: Bool) { rejectsWrites = rejected }
    func append(_ entry: DictationEntry) throws {
        if rejectsWrites { throw CocoaError(.fileWriteOutOfSpace) }
        entries.append(entry)
    }
    func upsert(_ entry: DictationEntry) throws {
        if rejectsWrites { throw CocoaError(.fileWriteOutOfSpace) }
        delete(id: entry.id)
        entries.append(entry)
    }
    func recent(limit: Int) -> [DictationEntry] { Array(entries.reversed().prefix(limit)) }
    func delete(id: UUID) { entries.removeAll { $0.id == id } }
}

@MainActor struct MacComposerDraftTests {
    /// "Clean as I speak" off unless `cleansAsYouSpeak`: Magic alone cleans (today's draft).
    private func session(_ cleaner: any SentenceCleaning, defaults: UserDefaults? = nil, cleansAsYouSpeak: Bool = false,
                         history: any HistoryStore = DraftHistory()) -> (MacDictationSession, MacComposerDraft) {
        let defaults = defaults ?? UserDefaults(suiteName: "MacComposerDraftTests-\(UUID().uuidString)")!
        defaults.set((cleansAsYouSpeak ? DictationSendSetting.LiveSend.sentence : .manual).rawValue, forKey: DictationSendSetting.liveSendKey)
        // The 2 s long-pause pass would add an uncounted pass on a slow runner.
        let draft = MacComposerDraft(defaults: defaults, chunkLongPause: .seconds(3600))
        let sockets = SocketBox()
        let session = MacDictationSession(pipeline: DictationPipeline(history: history, cleaner: cleaner), microphone: MacMic(),
                                          vocabularyURL: URL(fileURLWithPath: "/nonexistent/vocabulary.json"), composer: draft,
                                          sonioxKey: { "" }, makeSocket: { sockets.make() }, warmConnection: {})
        return (session, draft)
    }

    @Test func stoppedSpeechPersistsAndRepeatedMagicRevisesTheWholeDraftBeforeExplicitInsertion() async throws {
        let cleaner = Cleaner()
        let (session, draft) = session(cleaner)
        var captures = 0, inserts: [String] = []
        session.onBegin = { captures += 1 }
        session.prepareDraftInsertion = { .init { inserts.append($0); return true } }
        try await session.debugLine("one")
        await session.debugStop()
        try await session.debugLine("two")
        await session.debugStop()
        #expect(draft.text == "one two")
        #expect(captures == 1 && inserts.isEmpty && cleaner.inputs.withLock { $0.isEmpty })
        await session.magicDraft()
        await draft.settleCorrection()
        #expect(draft.text == "One two.")
        try await session.debugLine("three")
        await session.magicDraft()
        await draft.settleCorrection()
        #expect(cleaner.inputs.withLock { $0.map(\.text) } == ["one two", "One two. three"])
        #expect(inserts.isEmpty)
        await session.insertDraft()?.value
        await session.insertDraft()?.value
        #expect(inserts == ["One two. three."] && draft.isEmpty)
    }

    @Test func discardRevokesStreamingWorkAndUndoRestoresTheStableSource() async throws {
        let cleaner = Cleaner(slow: ["hello"])
        let (session, draft) = session(cleaner)
        try await session.debugLine("hello")
        await session.magicDraft()
        #expect(draft.isCorrecting)
        await session.discardDraft()
        #expect(draft.isEmpty && session.canUndoDiscard && !draft.isCorrecting)
        #expect(draft.dismissal == .discard && !session.isActivityInteractive)
        session.undoDiscard()
        #expect(draft.text == "hello" && session.isActivityInteractive && !session.canUndoDiscard)
    }

    @Test func anUnconfirmedInsertLeavesOneExactHistoryEntryWithoutKeepingTheActivityOpen() async throws {
        let history = DraftHistory()
        let (session, draft) = session(Cleaner(), history: history)
        try await session.debugLine("keep in history")
        await session.magicDraft()
        await draft.settleCorrection()
        var attempts = 0
        session.prepareDraftInsertion = {
            .init { text in
                attempts += 1
                let stored = await history.recent(limit: 2)
                #expect(stored.map(\.text) == [text])
                #expect(stored.first?.rawText == "keep in history")
                #expect(!session.isActivityInteractive)
                return false
            }
        }
        await session.insertDraft()?.value
        await session.insertDraft()?.value
        #expect(attempts == 1 && draft.isEmpty && !session.isActivityInteractive)
        #expect(await history.recent(limit: 2).map(\.text) == ["Keep in history."])
        try await session.debugLine("next take")
        #expect(session.isActivityInteractive && draft.text == "next take")
        await session.debugStop()
    }

    /// Insert with no writable field focused (Legato's own Settings is key): the draft stays open and says so; nothing is dropped.
    @Test func insertWithNoFieldKeepsTheDraftAndSaysWhatToDo() async throws {
        let (session, draft) = session(Cleaner())
        try await session.debugLine("keep me open")
        await session.debugStop()
        session.prepareDraftInsertion = { .noTarget() }
        #expect(session.insertDraft() == nil)
        #expect(draft.text == "keep me open" && draft.dismissal == nil && session.isActivityInteractive)
        #expect(draft.message == MacDictationSession.noFieldMessage)
        var delivered: [String] = []
        session.prepareDraftInsertion = { .init { delivered.append($0); return true } }
        await session.insertDraft()?.value
        #expect(delivered == ["keep me open"] && draft.isEmpty)
    }

    @Test func aFailedHistoryWritePreservesTheDraftAndDeliversOnlyAfterRetrySucceeds() async throws {
        let history = DraftHistory()
        await history.rejectWrites(true)
        let (session, draft) = session(Cleaner(), history: history)
        try await session.debugLine("recover me")
        var delivered: [String] = []
        session.prepareDraftInsertion = { .init { delivered.append($0); return true } }
        await session.insertDraft()?.value
        #expect(delivered.isEmpty && draft.text == "recover me" && draft.message != nil && session.isActivityInteractive)
        await history.rejectWrites(false)
        await session.insertDraft()?.value
        #expect(delivered == ["recover me"] && draft.isEmpty && !session.isActivityInteractive)
        #expect(await history.recent(limit: 2).map(\.text) == delivered)
    }

    @Test func insertCapturesPrivateDeliveryBeforeWaitingForAnInstructionTransition() async throws {
        let history = DraftHistory()
        let (session, draft) = session(Cleaner(), history: history)
        try await session.debugLine("private draft")
        #expect(await session.startMagic())
        var passwordFocused = true
        var delivered: [String] = []
        session.prepareDraftInsertion = {
            .init(isPrivate: passwordFocused) { delivered.append($0); return true }
        }

        let transition = Task {
            passwordFocused = false
            await session.endMagic(discard: true)
        }
        let insertion = try #require(session.insertDraft(after: transition))
        #expect(draft.isInserting && draft.dismissal == nil)
        #expect(session.insertDraft() == nil)
        await insertion.value

        #expect(delivered == ["private draft"])
        #expect(draft.isEmpty)
        #expect(await history.recent(limit: 1).isEmpty)
    }

    /// Both cuts end at their boundary, so the cut wait is only a hang guard: at 1.5 s, a loaded runner's main actor
    /// can let the second cut's timeout run before the boundary the test delivers.
    @Test func lateCompletionOfFirstCutCannotConsumeTheSecondBoundary() async {
        let draft = MacComposerDraft()
        let hangGuard = Duration.seconds(60)
        var firstRequest: CheckedContinuation<Bool, Never>?
        let first = Task {
            await draft.finalizeForMagic(cutWait: hangGuard) { await withCheckedContinuation { firstRequest = $0 } }
        }
        while firstRequest == nil { await Task.yield() }
        draft.boundary("finalize")
        #expect(await first.value)
        let second = Task { await draft.finalizeForMagic(cutWait: hangGuard) { true } }
        while draft.onCut == nil { await Task.yield() }
        firstRequest?.resume(returning: false)
        await Task.yield()
        draft.boundary("finalize")
        #expect(await second.value)
    }

    @Test func spokenInstructionEditsOnlyTheStagedDraft() async throws {
        let cleaner = DebugStreamingCleaner(chunkMilliseconds: 1)
        let (session, draft) = session(cleaner)
        try await session.debugLine("hello")
        #expect(await session.startMagic())
        try await session.debugLine("uppercase")
        #expect(session.instruction.transcript == "uppercase" && draft.text == "hello")
        await session.endMagic()
        await draft.settleCorrection()
        #expect(draft.text == "HELLO" && session.isActive)
        await session.debugStop()
    }

    /// One cleanup model and one personal prompt (`CleanupSettings`) for the automatic pass, Magic and a spoken instruction,
    /// read per request.
    @Test func everyDraftCleanupReadsTheCurrentCleanupModelAndPersonalInstructions() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func set(_ model: ModelChoice, _ preference: String) {
            defaults.set(model.settingValue, forKey: DictationSendSetting.cleanupModelKey)
            defaults.set(preference, forKey: ComposerWritingSettings.promptKey)
        }
        let recorder = WritingRequestRecorder()
        let client = CleanupSettings(models: defaults, prompts: defaults).client(recorder)
        let (session, draft) = session(client, defaults: defaults, cleansAsYouSpeak: true)
        set(.sonnet, "Use short paragraphs.")
        try await session.debugLine("we leave at five. then we bring all the charts")
        try await poll { recorder.bodies.withLock { $0.count } == 1 && draft.previewLayout.waiting.isEmpty }
        await session.magicDraft()
        await draft.settleCorrection()
        set(.opus, "Use British spelling.")
        #expect(await session.startMagic())
        try await session.debugLine("make it polite")
        await session.endMagic()
        await draft.settleCorrection()
        let requests = try recorder.bodies.withLock { bodies in try bodies.map { try JSONDecoder().decode(JSONValue.self, from: $0) } }
        #expect(requests.count == 3)
        let expected: [(ModelChoice, String)] = [(.sonnet, "Use short paragraphs."), (.sonnet, "Use short paragraphs."), (.opus, "Use British spelling.")]
        for (request, expected) in zip(requests, expected) {
            #expect(request["model"] == .string(expected.0.rawValue))
            let blocks = try #require(request["system"]).decode([JSONValue].self)
            let system = try #require(blocks.first?["text"]).decode(String.self)
            #expect(system.contains(expected.1))
        }
        let messages = try #require(requests.last?["messages"]).decode([JSONValue].self)
        let data = try #require(messages.first?["content"]).decode(String.self)
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(data.utf8))
        #expect(raw["instructions"] == .string("make it polite") && raw["text"] == .string("we leave at five. then we bring all the charts"))
        await session.debugStop()
    }

    @Test func chordingDuringAnInstructionPreservesTheRunningTakeWithoutRunningMagic() async throws {
        let cleaner = Cleaner()
        let (session, draft) = session(cleaner)
        try await session.debugLine("before")
        #expect(await session.startMagic())
        try await session.debugLine("unintended instruction")
        await session.endMagic(discard: true)
        #expect(session.phase == .listening && session.speechMode == .dictation)
        try await session.debugLine("after")
        await session.debugStop()
        #expect(draft.text == "before after" && cleaner.inputs.withLock { $0.isEmpty })
    }

    @Test func protectedDraftSkipsProvidersAndVoiceInstructions() async throws {
        let cleaner = Cleaner()
        let history = DraftHistory()
        let (session, draft) = session(cleaner, history: history)
        session.pipeline.keepsTakes = { false }
        try await session.debugLine("secret")
        await session.magicDraft()
        #expect(await session.startMagic() == false)
        #expect(draft.text == "secret" && !draft.isCorrecting && cleaner.inputs.withLock { $0.isEmpty })
        var inserted: String?
        session.prepareDraftInsertion = { .init { inserted = $0; return true } }
        await session.insertDraft()?.value
        #expect(inserted == "secret" && draft.isEmpty)
        #expect(await history.recent(limit: 1).isEmpty)
    }

    // MARK: Clean as I speak

    @Test func cleanAsISpeakShowsEachPassShimmersItsWordsAndInsertsWhatTheDraftShows() async throws {
        let cleaner = GatedCleaner()
        let (session, draft) = session(cleaner, cleansAsYouSpeak: true)
        var inserts: [String] = []
        session.prepareDraftInsertion = { .init { inserts.append($0); return true } }
        try await session.debugLine("we leave at five. then we bring all the charts")
        try await poll { cleaner.calls == 1 }
        // The pass's words shimmer until it lands; the draft shows them raw meanwhile.
        #expect(draft.text == "we leave at five. then we bring all the charts")
        #expect(draft.previewLayout.waiting == [0..<draft.text.count])
        cleaner.release()
        try await poll { draft.text == "We leave at five. then we bring all the charts." }
        #expect(draft.previewLayout.waiting.isEmpty)
        // Pausing never inserts; the draft keeps what it shows.
        await session.debugStop()
        #expect(inserts.isEmpty && draft.text == "We leave at five. then we bring all the charts.")
        // Magic cleans the whole draft once more from its raw words; all of it shimmers until it lands.
        await session.magicDraft()
        #expect(draft.isCorrecting && draft.text == "We leave at five. then we bring all the charts.")
        try await poll { cleaner.calls == 2 }
        #expect(cleaner.inputs.withLock { $0.last?.text } == "we leave at five. then we bring all the charts")
        cleaner.release()
        await draft.settleCorrection()
        let shown = draft.text
        await session.insertDraft()?.value
        #expect(inserts == [shown] && draft.isEmpty)
    }

    @Test func cleanAsISpeakOffLeavesTheDraftRawUntilMagic() async throws {
        let cleaner = GatedCleaner()
        let (session, draft) = session(cleaner, cleansAsYouSpeak: false)
        try await session.debugLine("we leave at five. then we bring all the charts")
        await session.debugStop()
        #expect(cleaner.calls == 0 && draft.text == "we leave at five. then we bring all the charts")
    }

    @Test func aSpokenInstructionDropsThePassInFlightAndRefinesFromTheRawWords() async throws {
        let cleaner = GatedCleaner()
        let (session, draft) = session(cleaner, cleansAsYouSpeak: true)
        try await session.debugLine("we leave at five. then we bring all the charts")
        try await poll { cleaner.calls == 1 }
        #expect(await session.startMagic())
        try await session.debugLine("make it formal")
        await session.endMagic()
        try await poll { cleaner.calls == 2 }
        cleaner.release(); cleaner.release()
        await draft.settleCorrection()
        let last = try #require(cleaner.inputs.withLock { $0.last })
        #expect(last.text == "we leave at five. then we bring all the charts" && last.dictation?.instructions == "make it formal")
        #expect(draft.text == "We leave at five. then we bring all the charts." && draft.previewLayout.waiting.isEmpty)
        await session.debugStop()
    }

    private func poll(_ condition: @MainActor () -> Bool) async throws {
        // Only a hang guard: a full parallel run on a cold runner stalls every test for ~17 s at start-up.
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline { if condition() { return }; try await Task.sleep(for: .milliseconds(2)) }
        #expect(condition(), "Timed out")
    }
}

/// Cleans like `Cleaner`, each call waiting for its own `release()`.
private final class GatedCleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    private let released = Mutex(0)
    var calls: Int { inputs.withLock { $0.count } }
    func release() { released.withLock { $0 += 1 } }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        let call = inputs.withLock { $0.append(input); return $0.count }
        while released.withLock({ $0 }) < call { try await Task.sleep(for: .milliseconds(1)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text.prefix(1).uppercased() + input.text.dropFirst() + ".")
    }
}

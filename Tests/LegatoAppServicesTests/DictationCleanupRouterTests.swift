import Foundation
import Synchronization
import Testing
import LegatoAgent
@testable import LegatoAppServices

private final class Tagging: SentenceCleaning {
    let tag: String
    let failure: (any Error)?
    init(_ tag: String, failure: (any Error)? = nil) { self.tag = tag; self.failure = failure }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        if let failure { throw failure }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: tag)
    }
    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        if let failure { throw failure }
        return tag
    }
}

@Suite struct DictationCleanupRouterTests {
    @Test func eachRequestGoesToTheEngineChosenNowAndTheComposerStaysOnClaude() async throws {
        let engine = Mutex(DictationCleanupEngine.claude(.haiku))
        let router = DictationCleanupRouter(engine: { engine.withLock { $0 } }, claude: Tagging("claude"), onDevice: Tagging("device"),
                                            onDeviceAvailability: { .available })
        let line = SentenceCleanupInput(sentenceID: "a", sequence: 0, text: "hi", vocabulary: [], dictation: .init())
        #expect(try await router.clean(line).text == "claude")
        engine.withLock { $0 = .onDevice }
        #expect(try await router.clean(line).text == "device", "The next sentence uses the new setting")
        #expect(try await router.cleanTake(.init(takeID: "t", text: "hi")) == "device")
        let copyedit = SentenceCleanupInput(sentenceID: "b", sequence: 1, text: "hi", vocabulary: [])
        #expect(try await router.clean(copyedit).text == "claude", "The composer's copyedit is not dictation cleanup")
        let writing = ComposerWritingSettings(in: UserDefaults(suiteName: "router-\(UUID().uuidString)")!)
        let magic = SentenceCleanupInput(sentenceID: "m", sequence: 0, text: "hi", vocabulary: [], dictation: .init(style: .send), writingSettings: writing)
        #expect(try await router.clean(magic).text == "device", "The Mac's Magic cleans the draft on-device when chosen")
        let instructed = SentenceCleanupInput(sentenceID: "i", sequence: 0, text: "hi", vocabulary: [],
                                              dictation: .init(style: .send, instructions: "make it formal"), writingSettings: writing)
        #expect(try await router.clean(instructed).text == "claude", "Drafting from spoken instructions stays with Claude")
        engine.withLock { $0 = .claude(.sonnet) }
        #expect(try await router.clean(magic).text == "claude")
    }

    @Test func anOnDeviceFailurePostsItsNoticeAndNeverFallsBackToClaude() async throws {
        let notices = Mutex<[String]>([])
        let claude = Tagging("claude")
        let router = DictationCleanupRouter(engine: { .onDevice }, claude: claude, onDevice: Tagging("device", failure: OnDeviceCleanupError.guardrail),
                                            onDeviceAvailability: { .available }, notice: { text in notices.withLock { $0.append(text) } })
        let result = await DictationTakeCleaner(cleaner: router).clean(.init(takeID: "t", text: "hello there"))
        #expect(result == .unavailable, "The raw take goes in")
        #expect(notices.withLock { $0 } == [OnDeviceCleanupError.guardrail.notice])
    }

    @Test func anUnavailableModelIsAnnouncedWhenATakeStarts() async {
        let notices = Mutex<[String]>([])
        let router = DictationCleanupRouter(engine: { .onDevice }, claude: Tagging("claude"), onDevice: Tagging("device"),
                                            onDeviceAvailability: { .unavailable(.modelNotReady) }, notice: { text in notices.withLock { $0.append(text) } })
        await router.warmDictation(.line)
        #expect(router.startNotice == OnDeviceCleanupError.unavailable(.modelNotReady).notice)
        #expect(notices.withLock { $0 } == [OnDeviceCleanupError.unavailable(.modelNotReady).notice])
        let claudeRouter = DictationCleanupRouter(engine: { .claude(.haiku) }, claude: Tagging("claude"), onDevice: Tagging("device"),
                                                  onDeviceAvailability: { .unavailable(.modelNotReady) })
        #expect(claudeRouter.startNotice == nil, "Only when on-device is chosen")
    }
}

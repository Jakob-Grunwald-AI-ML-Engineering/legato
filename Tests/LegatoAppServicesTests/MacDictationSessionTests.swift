import Foundation
import Synchronization
import Testing
import LegatoAgent
import LegatoCore
import LegatoSoniox
@testable import LegatoAppServices

final class Cleaner: SentenceCleaning {
    let inputs = Mutex<[SentenceCleanupInput]>([])
    let takes = Mutex<[DictationTakeInput]>([])
    let slow: Set<String>
    let takeDelay: Duration
    init(slow: Set<String> = [], takeDelay: Duration = .zero) { self.slow = slow; self.takeDelay = takeDelay }
    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        takes.withLock { $0.append(input) }
        try await Task.sleep(for: takeDelay)
        return input.text.prefix(1).uppercased() + input.text.dropFirst() + "."
    }
    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        inputs.withLock { $0.append(input) }
        if slow.contains(input.text) { try await Task.sleep(for: .seconds(10)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text.prefix(1).uppercased() + input.text.dropFirst() + ".")
    }
}

/// A microphone that hands out one stream per `start`.
actor MacMic: AudioSource {
    var starts = 0, stops = 0
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    func start(format: AudioFormatSpec) async throws -> AsyncStream<AudioChunk> {
        starts += 1
        let pair = AsyncStream<AudioChunk>.makeStream(); continuation = pair.continuation
        return pair.stream
    }
    func route() async throws -> AsyncStream<AudioChunk> { try await start(format: .init(sampleRate: 16000, channelCount: 1)) }
    func emit() { continuation?.yield(AudioChunk(samples: Array(repeating: 0.1, count: 320), format: .init(sampleRate: 16000, channelCount: 1))) }
    func detach() async { continuation?.finish() }
    func stop() async { stops += 1; continuation?.finish(); continuation = nil }
}

@MainActor private func until(_ condition: @MainActor () async -> Bool) async throws {
    // A wall-clock deadline, not an iteration count: under the full parallel suite each sleep runs long.
    let deadline = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < deadline { if await condition() { return }; try await Task.sleep(for: .milliseconds(2)) }
    Issue.record("Timed out waiting for condition")
    throw CancellationError()
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct MacDictationSessionTests {
    let mic = MacMic()
    let sockets = SocketBox()

    private func make(key: String = "test", cleaner: any SentenceCleaning = Cleaner()) -> MacDictationSession {
        let pipeline = DictationPipeline(cleaner: cleaner)
        let sockets = self.sockets
        return MacDictationSession(pipeline: pipeline, microphone: mic, vocabularyURL: URL(fileURLWithPath: "/nonexistent/vocabulary.json"),
                                   sonioxKey: { key }, claudeKey: { true }, makeSocket: { sockets.make() }, warmConnection: {})
    }

    @Test func idleHoldsAnUnbilledConnectionAndTheStartRequestGoesOutOnTheHotkey() async throws {
        let session = make()
        session.ensureWarm()
        try await until { await sockets.last?.held == true }
        #expect(await sockets.last?.configured == false, "Held, not billed")
        #expect(await mic.starts == 0, "No microphone while idle")
        #expect(await session.start())
        #expect(session.phase == .listening)
        #expect(await sockets.at(0)?.configured == true, "The held stream takes the start request")
        try await until { sockets.count == 2 } // the next connection is held right away
        await session.cancel()
    }

    @Test func theStartRequestCarriesTheTakesRecordedAfterTheConnectionWasWarmed() async throws {
        let session = make()
        session.ensureWarm()
        try await until { await sockets.last?.held == true }
        let socket = try #require(sockets.at(0))
        session.pipeline.recentTakes.record(raw: "lego", cleaned: "Legato läuft.", wasCleaned: true)
        #expect(await session.start())
        let sent = await socket.sent
        let config = try #require(sent.compactMap { message -> String? in
            if case .text(let text) = message, text.contains("stt-rt") { return text } else { return nil }
        }.first)
        #expect(config.contains("Legato läuft."), "Context is read when the take starts, not when the connection was warmed")
        await session.cancel()
    }

    @Test func aFreshSessionClearsThePreviousFieldFailureNotice() async throws {
        let session = make()
        session.report("The previous field could not be read.")
        let previousNotice = session.noticeID
        try await session.debugLine("a fresh sentence")
        #expect(session.notice == nil && session.noticeID == previousNotice + 1)
        await session.debugStop()
    }

    @Test func aMissingSonioxKeyStaysIdleAndSaysWhy() async throws {
        let session = make(key: "")
        let before = session.noticeID
        #expect(await session.start() == false)
        #expect(session.phase == .idle && session.notice?.contains("Soniox key") == true && session.noticeID == before + 1)
        #expect(await mic.starts == 0 && sockets.count == 0)
    }

    @Test func cancelDropsHalfSpokenWordsAndWarmsAgain() async throws {
        let session = make()
        session.ensureWarm()
        try await until { await sockets.last?.held == true }
        let active = try #require(sockets.last)
        #expect(await session.start())
        await mic.emit()
        await active.feed(#"{"tokens":[{"text":"halb","is_final":true},{"text":" gesp","is_final":false}]}"#)
        try await until { !session.tail.isEmpty }
        await session.cancel()
        #expect(session.phase == .idle)
        let finalized = await active.sent.contains(.text(#"{"type":"finalize"}"#))
        #expect(await active.closed && !finalized)
        try await until { await sockets.last?.held == true && sockets.last !== active }
    }

    @Test func magicSpeechNeverReachesTheDictationRunAndCancelResetsBothModes() async throws {
        let session = make()
        try await session.debugLine("before magic")
        #expect(session.pipeline.liveRun?.wholeRaw.text == "before magic")
        #expect(await session.startMagic())
        try await session.debugTail("make this")
        #expect(session.instruction.strip.transcript == "make this")
        try await session.debugLine("make this shorter")
        #expect(session.instruction.strip.transcript == "make this shorter")
        #expect(session.pipeline.liveRun?.wholeRaw.text == "before magic", "Magic speech never joins the dictation run")
        await session.cancel()
        #expect(session.speechMode == .dictation)
        #expect(session.pipeline.liveRun == nil, "Cancel drops the dictation run and the Magic speech")
        #expect(session.instruction.strip.phase == .idle)
        #expect(session.phase == .idle)
    }

}

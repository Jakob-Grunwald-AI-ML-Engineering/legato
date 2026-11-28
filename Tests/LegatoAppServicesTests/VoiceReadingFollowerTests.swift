import Foundation
import Synchronization
import Testing
import LegatoSoniox
import LegatoVoiceIdentity
@testable import LegatoAppServices

/// The voice setup's word check streams the recording to the dictation engine (a scripted socket here, never the
/// network): its answers come back as word events timed against the recording, and its stream closes with the
/// recording, after a failure included.
@Suite(.timeLimit(.minutes(1))) struct VoiceReadingFollowerTests {
    final class Events: Sendable {
        private let all = Mutex<[VoiceReadingFollower.Event]>([])
        func add(_ event: VoiceReadingFollower.Event) { all.withLock { $0.append(event) } }
        var heard: [VoiceHeardUpdate] { all.withLock { $0.compactMap { if case .heard(let update) = $0 { update } else { nil } } } }
        var lost: [SonioxError] { all.withLock { $0.compactMap { if case .lost(let error, _) = $0 { error } else { nil } } } }
        var connected: [Bool] { all.withLock { $0.compactMap { if case .lost(_, let connected) = $0 { connected } else { nil } } } }
    }
    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<500 where !(await condition()) { try? await Task.sleep(for: .milliseconds(5)) }
    }
    private let tenth = [Float](repeating: 0.1, count: 1600)

    @Test func theEnginesWordsComeBackTimedAndTheStreamClosesWithTheRecording() async throws {
        let socket = MeetingSocket(), events = Events()
        let follower = VoiceReadingFollower(apiKey: "test-key", makeSocket: { socket }, onEvent: events.add)
        for _ in 0..<3 { follower.send(tenth[...]) }
        await until { await socket.audio.count == 3 }
        #expect(await socket.audio.map(\.count) == [3200, 3200, 3200])
        await socket.feed(#"{"tokens":[{"text":" Please","is_final":true,"start_ms":40,"end_ms":250},{"text":" re","is_final":false,"start_ms":260,"end_ms":290},{"text":"<end>","is_final":true}]}"#)
        await until { !events.heard.isEmpty }
        let update = try #require(events.heard.first)
        #expect(update.endpoint && update.tokens == [.init(text: " Please", startMs: 40, endMs: 250, isFinal: true),
                                                    .init(text: " re", startMs: 260, endMs: 290, isFinal: false)])
        // Finishing finalizes the last words, then closes the stream; the answers are kept as the replay reads them.
        let cache = try #require(await follower.finish(within: .seconds(2)))
        let finalizes = await socket.finalizes, closed = await socket.closed
        #expect(finalizes == 1 && closed)
        #expect(cache.model == "stt-rt-v6" && cache.responses.first?.t == 0.3 && cache.responses.first?.tokens.first?.text == " Please")
        #expect(cache.responses.last?.finished == true && events.lost.isEmpty)
    }

    @Test func aFailingStreamIsReportedOnceSendsNothingMoreAndKeepsNoTokens() async throws {
        let socket = MeetingSocket(), events = Events()
        let follower = VoiceReadingFollower(apiKey: "test-key", makeSocket: { socket }, onEvent: events.add)
        follower.send(tenth[...])
        await until { await socket.audio.count == 1 }
        await socket.fail(.provider(402))
        await until { !events.lost.isEmpty }
        for _ in 0..<3 { follower.send(tenth[...]) }
        try await Task.sleep(for: .milliseconds(50))
        let sent = await socket.audio.count, closed = await socket.closed
        #expect(events.lost == [.provider(402)] && events.connected == [false] && sent == 1 && closed)
        #expect(await follower.finish(within: .seconds(1)) == nil)
    }

    /// A stream that answered and then dropped is a lost connection, not a missing one.
    @Test func aStreamThatAnsweredThenDroppedReportsAConnectionLost() async throws {
        let socket = MeetingSocket(), events = Events()
        let follower = VoiceReadingFollower(apiKey: "test-key", makeSocket: { socket }, onEvent: events.add)
        follower.send(tenth[...])
        await until { await socket.audio.count == 1 }
        await socket.feed(#"{"tokens":[{"text":" Please","is_final":true,"start_ms":40,"end_ms":250}]}"#)
        await until { !events.heard.isEmpty }
        await socket.fail(.network)
        await until { !events.lost.isEmpty }
        #expect(events.lost == [.network] && events.connected == [true])
        await follower.close()
    }

    @Test func aRefusedConnectionFallsBackAndClosingEndsAStreamStillConnecting() async {
        let refused = MeetingSocket(refuseConnect: true), events = Events()
        let follower = VoiceReadingFollower(apiKey: "test-key", makeSocket: { refused }, onEvent: events.add)
        await until { !events.lost.isEmpty }
        #expect(events.lost == [.network] && events.connected == [false])
        await follower.close()

        let gate = ConnectGate(), slow = MeetingSocket(gate: gate)
        let connecting = VoiceReadingFollower(apiKey: "test-key", makeSocket: { slow }, onEvent: events.add)
        connecting.send(tenth[...])
        try? await Task.sleep(for: .milliseconds(50))
        await connecting.close()
        gate.open()
        await until { await slow.closed }
        let closed = await slow.closed, audio = await slow.audio.count
        #expect(closed && audio == 0 && events.lost == [.network])
    }
}

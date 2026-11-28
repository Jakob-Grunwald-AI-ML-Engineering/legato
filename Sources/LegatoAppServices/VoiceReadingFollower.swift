import Foundation
import Synchronization
import LegatoAudio
import LegatoCore
import LegatoRoom
import LegatoSoniox
import LegatoVoiceIdentity

/// Follows a guided voice recording with the dictation engine: the recording's audio goes to Soniox through the
/// same ``SonioxClient`` dictation uses, with background-voice filtering off, and every answer comes back as a
/// ``VoiceHeardUpdate`` for the schedule. Its times are the recording's: the stream gets exactly the recorded
/// samples from the first one, in order (held back while it connects). It lives only while the recording runs, so
/// an idle stream is never billed: ``finish(within:)`` or ``close()`` ends it.
///
/// A missing key, a refused connection, exhausted credits or a dropped stream report ``Event/lost(_:connected:)``
/// once; the audio after that is not sent, and the recording goes on with manual pacing for the rest of the take.
final class VoiceReadingFollower: Sendable {
    /// `connected`: the engine had answered before it was lost (a dropped connection rather than none at all).
    enum Event: Sendable { case heard(VoiceHeardUpdate), lost(SonioxError, connected: Bool) }

    private struct State {
        var client: SonioxClient?
        var responses: [VoiceFilterReplay.Response] = []
        var sentSamples = 0
        var lost: SonioxError?
        var closed = false
        /// Every recorded sample reached the stream.
        var drained = false
    }
    /// The state shared with the stream's callbacks (a reference, so the closures can hold it).
    private final class Shared: Sendable {
        private let mutex = Mutex(State())
        func withLock<R: Sendable>(_ body: (inout State) -> R) -> R { mutex.withLock { body(&$0) } }
    }
    private let state = Shared()
    private let audio: AsyncStream<[Float]>.Continuation
    private let pump: Task<Void, Never>
    static let config = SonioxConfig(mode: "Voice setup")

    /// Starts connecting at once; audio sent meanwhile waits for the stream.
    init(apiKey: String, makeSocket: @escaping @Sendable () -> any SonioxSocket = { URLSessionSonioxSocket() },
         onEvent: @escaping @Sendable (Event) -> Void) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        audio = continuation

        let state = self.state
        let report: @Sendable (SonioxError) -> Void = { error in
            let first = state.withLock { state -> Bool? in
                guard state.lost == nil, !state.closed else { return nil }
                state.lost = error; return !state.responses.isEmpty
            }
            if let connected = first { onEvent(.lost(error, connected: connected)) }
        }
        pump = Task {
            let client = SonioxClient(
                room: Room(), config: Self.config, socket: makeSocket(), quietFailure: .always, voiceIsolationEnabled: false,
                onDrop: {
                    // `lastFailure` is read off the client that dropped, not through the follower.
                    let client = state.withLock { $0.client }
                    report(await client?.lastFailure ?? .network)
                },
                onResponse: { tokens, finished in
                    state.withLock { state in
                        state.responses.append(.init(t: Double(state.sentSamples) / 16000, tokens: tokens, finished: finished ? true : nil))
                    }
                    onEvent(.heard(VoiceHeardUpdate(soniox: tokens, finished: finished)))
                })
            let open = state.withLock { state -> Bool in
                guard !state.closed else { return false }
                state.client = client; return true
            }
            guard open else { return }
            do {
                try await client.open(apiKey: apiKey)
                try await client.begin()
            } catch {
                report(error as? SonioxError ?? .network)
                await client.close()
                for await _ in stream {}
                return
            }
            // Closed while connecting: the connection may have come up after `close` ran.
            if state.withLock({ $0.closed }) { await client.close(); return }
            var converter = PCM16Converter()
            for await samples in stream {
                guard state.withLock({ $0.lost == nil && !$0.closed }) else { continue }
                guard let pcm = try? converter.convert(AudioChunk(samples: samples, format: .init(sampleRate: 16000, channelCount: 1))) else { continue }
                do {
                    try await client.sendAudio(pcm)
                    state.withLock { $0.sentSamples += samples.count }
                } catch {
                    report(await client.lastFailure ?? .network)
                }
            }
            if state.withLock({ $0.closed }) { await client.close() } else { state.withLock { $0.drained = true } }
        }
    }

    /// The recording's next samples. Never waits: the stream sends them in order.
    func send(_ samples: ArraySlice<Float>) {
        guard !samples.isEmpty else { return }
        audio.yield(Array(samples))
    }

    /// The recording ended: sends what is left, asks the engine to finalize its last words (waiting at most
    /// `limit`), then closes the stream. The answers, as the replay tool reads them, when the engine followed the
    /// whole recording; nil when it was lost on the way.
    func finish(within limit: Duration) async -> VoiceFilterReplay.TokenCache? {
        audio.finish()
        // Bounded: a slow connection or acknowledgement must not keep the stream open. Closing ends both waits.
        let deadline = Task { [self] in
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { await close() }
        }
        await pump.value
        if let client = state.withLock({ $0.lost == nil && !$0.closed ? $0.client : nil }) {
            try? await client.finish(micOff: false)
        }
        deadline.cancel()
        let cache = state.withLock { state -> VoiceFilterReplay.TokenCache? in
            state.lost == nil && state.drained ? .init(model: Self.model, responses: state.responses) : nil
        }
        await close()
        return cache
    }

    /// Ends the stream now (cancel, an error, or after ``finish(within:)``); later answers and failures are ignored.
    func close() async {
        audio.finish()
        let client = state.withLock { state -> SonioxClient? in
            state.closed = true
            defer { state.client = nil }
            return state.client
        }
        pump.cancel()
        await client?.close()
    }

    private static let model = (try? JSONSerialization.jsonObject(with: config.message()) as? [String: Any])?["model"] as? String
}

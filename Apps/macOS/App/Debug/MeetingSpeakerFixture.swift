#if LEGATO_INTERNAL
import Foundation
import Synchronization
import LegatoAppServices
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoMeetings
import LegatoSoniox
import LegatoVoiceIdentity

/// Replays labeled audio through the normal Mac recorder and meeting transcript with both providers offline.
/// The fixture directory holds audio.wav and turns.json. All recordings go into its Meetings subdirectory.
final class MeetingSpeakerFixture: Sendable {
    private struct Script: Decodable {
        let reconnectAt: Double?
        let turns: [Turn]
    }

    private struct Turn: Decodable {
        let start: Double
        let end: Double
        let speaker: String
        let text: String
    }

    private let folder: URL
    private let samples: [Float]
    private let script: Script
    private let connections = Mutex(0)

    static func fromArguments() -> MeetingSpeakerFixture? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--meetings-speaker-fixture") else { return nil }
        guard args.indices.contains(index + 1) else { preconditionFailure("Missing meeting speaker fixture directory") }
        let url = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        do { return try MeetingSpeakerFixture(folder: url) }
        catch { preconditionFailure("Invalid meeting speaker fixture: \(error.localizedDescription)") }
    }

    private init(folder: URL) throws {
        let wav = try VoiceWAV.decode(Data(contentsOf: folder.appending(path: "audio.wav")))
        let script = try JSONDecoder().decode(Script.self, from: Data(contentsOf: folder.appending(path: "turns.json")))
        let duration = Double(wav.samples.count) / Double(wav.sampleRate)
        guard wav.sampleRate == 16_000, !script.turns.isEmpty,
              script.turns.allSatisfy({ 0 <= $0.start && $0.start < $0.end && $0.end <= duration && !$0.speaker.isEmpty && !$0.text.isEmpty })
        else { throw CocoaError(.fileReadCorruptFile) }
        if let reconnect = script.reconnectAt {
            guard 0 < reconnect, reconnect < duration, abs(reconnect * 10 - (reconnect * 10).rounded()) < 1e-8,
                  script.turns.allSatisfy({ $0.end <= reconnect || $0.start >= reconnect })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        self.folder = folder
        self.samples = wav.samples
        self.script = script
    }

    @MainActor func services() -> MeetingServices {
        let defaults = UserDefaults(suiteName: "de.gruenwald.legato.meetings-fixture.\(UUID().uuidString)")!
        var timing = SonioxMeetingEngine.Timing()
        // The socket fails at a known PCM boundary. The second fixture socket starts exactly there.
        timing.replay = 0
        return MeetingServices(
            store: MeetingStore(root: folder.appending(path: "Meetings")), settings: MeetingSettings(defaults: defaults),
            sonioxKey: { "offline-meeting-speaker-fixture" }, claudeKeys: InMemoryAPIKeyStore(),
            claudeBackend: ReplaySummary(), personalPrompt: { "" }, makeSocket: { [self] in socket() }, timing: timing,
            speakerCleanup: MeetingServices.isolatedSpeakerCleanup(executable: MeetingTools.helper),
            liveSpeakers: MeetingServices.onDeviceLiveSpeakers)
    }

    func microphone() -> any AudioSource {
        connections.withLock { $0 = 0 }
        return ReplayMicrophone(samples: samples)
    }

    private func socket() -> any SonioxSocket {
        let first = connections.withLock { count in
            defer { count += 1 }
            return count == 0
        }
        let origin = first ? 0 : script.reconnectAt ?? 0
        let turns = script.turns.filter { turn in
            guard let reconnect = script.reconnectAt else { return first }
            return first ? turn.end <= reconnect : turn.start >= reconnect
        }.sorted { $0.end < $1.end }
        return ReplaySocket(origin: origin, disconnectAt: first ? script.reconnectAt : nil, turns: turns)
    }

    /// Exercises summary scheduling and persistence without sending fixture text to a provider.
    private struct ReplaySummary: LLMBackend {
        let id = "offline-meeting-speaker-fixture"
        let availability = LLMAvailability.available
        let maxPromptCharacters: Int? = nil

        func respond(instructions: String, prompt: String) async throws -> String {
            guard instructions.contains("##") else { return "Meeting replay" }
            let excerpt = prompt.split(separator: "\n").first { $0.contains("]:") }
            return "## Summary\n\nOffline replay summary.\n\n" + (excerpt.map(String.init) ?? "")
        }
    }

    private actor ReplayMicrophone: AudioSource {
        let samples: [Float]
        private var task: Task<Void, Never>?
        private var sink: AsyncStream<AudioChunk>.Continuation?

        init(samples: [Float]) { self.samples = samples }

        func start(format: AudioFormatSpec) async throws -> AsyncStream<AudioChunk> {
            let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(8))
            sink = continuation
            task = Task { [samples] in
                let chunkSamples = 1_600
                let silence = [Float](repeating: 0, count: chunkSamples)
                let clock = ContinuousClock()
                var deadline = clock.now
                var offset = 0
                while !Task.isCancelled {
                    let end = min(offset + chunkSamples, samples.count)
                    var audio = offset < end ? Array(samples[offset..<end]) : silence
                    if audio.count < chunkSamples { audio += silence.prefix(chunkSamples - audio.count) }
                    continuation.yield(AudioChunk(samples: audio, format: format))
                    offset = end
                    deadline += .milliseconds(100)
                    try? await clock.sleep(until: deadline)
                }
            }
            return stream
        }

        func route() async throws -> AsyncStream<AudioChunk> { throw MicSourceError.notArmed }
        func detach() async {}
        func stop() async { task?.cancel(); task = nil; sink?.finish(); sink = nil }
    }

    private actor ReplaySocket: SonioxSocket {
        let origin: Double
        let disconnectAfterBytes: Int?
        let turns: [Turn]
        private var bytes = 0
        private var cursor = 0
        private var inbox: [SonioxFrame] = []
        private var waiter: CheckedContinuation<SonioxFrame, any Error>?
        private var closed = false

        init(origin: Double, disconnectAt: Double?, turns: [Turn]) {
            self.origin = origin
            disconnectAfterBytes = disconnectAt.map { Int((($0 - origin) * 32_000).rounded()) }
            self.turns = turns
        }

        func connect(request: URLRequest) async throws {}

        func send(_ frame: SonioxFrame) async throws {
            guard !closed else { throw SonioxError.cancelled }
            if frame == .text(#"{"type":"finalize"}"#) {
                deliver(try JSONEncoder().encode(Response(tokens: [SonioxToken(text: "<fin>", isFinal: true)], finished: true)))
                return
            }
            guard case .binary(let data) = frame else { return }
            if let disconnectAfterBytes, bytes >= disconnectAfterBytes { throw SonioxError.network }
            bytes += data.count
            while cursor < turns.count, Int(((turns[cursor].end - origin) * 32_000).rounded()) <= bytes {
                let turn = turns[cursor]
                cursor += 1
                let token = SonioxToken(
                    text: " " + turn.text,
                    isFinal: true,
                    startMs: ((turn.start - origin) * 1_000).rounded(),
                    endMs: ((turn.end - origin) * 1_000).rounded(),
                    speaker: turn.speaker)
                deliver(try JSONEncoder().encode(Response(tokens: [token, SonioxToken(text: "<fin>", isFinal: true)])))
            }
        }

        func receive() async throws -> SonioxFrame {
            if !inbox.isEmpty { return inbox.removeFirst() }
            guard !closed else { throw SonioxError.cancelled }
            return try await withCheckedThrowingContinuation { waiter = $0 }
        }

        func close() async {
            closed = true
            waiter?.resume(throwing: SonioxError.cancelled)
            waiter = nil
        }

        private func deliver(_ json: Data) {
            let frame = SonioxFrame.text(String(decoding: json, as: UTF8.self))
            if let waiter { self.waiter = nil; waiter.resume(returning: frame) }
            else { inbox.append(frame) }
        }

        private struct Response: Encodable {
            let tokens: [SonioxToken]
            var finished: Bool? = nil
        }
    }
}
#endif

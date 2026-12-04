#if LEGATO_INTERNAL
import Foundation
import LegatoAppServices
import LegatoAudio
import LegatoClaude
import LegatoCore
import LegatoMeetings
import LegatoSoniox

/// Internal-only offline acceptance. Both provider factories are replaced unconditionally, including
/// when exercising the physical microphone. Every fixture has its own files and summary defaults.
enum IOSMeetingFixtureConfiguration {
    static let name: String? = {
        let args = ProcessInfo.processInfo.arguments
        let name: String
        if let index = args.firstIndex(of: "--meetings-fixture") {
            guard args.indices.contains(index + 1) else { preconditionFailure("Missing offline meeting fixture name") }
            name = args[index + 1]
        } else if let configured = Bundle.main.object(forInfoDictionaryKey: "LegatoMeetingFixtureName") {
            guard let configured = configured as? String else { preconditionFailure("Invalid baked offline meeting fixture name") }
            name = configured
        } else {
            // Widget intents and OS relaunches do not preserve launch arguments. A dedicated UAT
            // identity must never silently become a production host or read the shared App Group.
            guard Bundle.main.bundleIdentifier?.contains(".meetingsuat") != true else {
                preconditionFailure("The meetings UAT app requires an offline fixture configuration")
            }
            return nil
        }
        guard !name.isEmpty, name.count <= 64, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { preconditionFailure("Invalid offline meeting fixture name") }
        return name
    }()
    static var realMicrophone: Bool {
        ProcessInfo.processInfo.arguments.contains("--meetings-real-microphone")
            || Bundle.main.object(forInfoDictionaryKey: "LegatoMeetingFixtureUsesMicrophone") as? Bool == true
    }
    static var applicationRoot: URL? { name.map { URL.applicationSupportDirectory.appending(path: "MeetingFixtures/\($0)", directoryHint: .isDirectory) } }
    static var defaults: UserDefaults? { name.flatMap { UserDefaults(suiteName: "de.gruenwald.legato.meeting-fixture.\($0)") } }
}

@MainActor
final class IOSMeetingFixture {
    static let current: IOSMeetingFixture? = IOSMeetingFixtureConfiguration.name.map {
        IOSMeetingFixture(name: $0, realMicrophone: IOSMeetingFixtureConfiguration.realMicrophone)
    }
    let applicationRoot: URL
    let defaults: UserDefaults
    let realMicrophone: Bool
    let services: MeetingServices
    private init(name: String, realMicrophone: Bool) {
        self.realMicrophone = realMicrophone
        applicationRoot = URL.applicationSupportDirectory.appending(path: "MeetingFixtures/\(name)", directoryHint: .isDirectory)
        defaults = UserDefaults(suiteName: "de.gruenwald.legato.meeting-fixture.\(name)")!
        services = MeetingServices(store: MeetingStore(root: applicationRoot.appending(path: "Meetings")),
            settings: MeetingSettings(defaults: defaults), sonioxKey: { "offline-fixture" },
            claudeKeys: InMemoryAPIKeyStore(apiKey: "offline-fixture"), claudeBackend: FixtureSummary(),
            personalPrompt: { "" }, makeSocket: { FixtureMeetingSocket() })
    }
    func microphone() -> any AudioSource { realMicrophone ? AutomaticInputSource() : FixtureMicrophone() }
}

private struct FixtureSummary: LLMBackend {
    let id = "offline-fixture"
    let maxPromptCharacters: Int? = 600_000
    var availability: LLMAvailability { get async { .available } }
    func respond(instructions: String, prompt: String) async throws -> String {
        if instructions == MeetingTitle.instructions { return "Offline planning meeting" }
        return "## Summary\n\nThe team discussed the launch plan.\n\n## Decisions\n\nPrepare a prototype before Friday.\n\n## Action items\n\n- Speaker 1 will prepare the prototype.\n- Speaker 2 will review it.\n\n_Offline acceptance fixture; this text is scripted._"
    }
}

private actor FixtureMicrophone: AudioSource {
    private var task: Task<Void, Never>?
    private var sink: AsyncStream<AudioChunk>.Continuation?
    func start(format: AudioFormatSpec) async throws -> AsyncStream<AudioChunk> {
        let pair = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(8))
        sink = pair.continuation
        task = Task {
            var offset = 0
            while !Task.isCancelled {
                let samples = (0..<1600).map { index in Float(sin(Double(offset + index) * 2 * .pi * 220 / 16000) * 0.02) }
                pair.continuation.yield(AudioChunk(samples: samples, format: format))
                offset += samples.count
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return pair.stream
    }
    func route() async throws -> AsyncStream<AudioChunk> { throw MicSourceError.notArmed }
    func detach() async {}
    func stop() async { task?.cancel(); task = nil; sink?.finish(); sink = nil }
}

private actor FixtureMeetingSocket: SonioxSocket {
    private var inbox: [SonioxFrame] = []
    private var waiter: CheckedContinuation<SonioxFrame, any Error>?
    private var closed = false
    private var bytes = 0
    private var delivered = 0
    private var emittedPartial = false
    // Keep emitting distinct lines long enough to overflow the transcript viewport during offline UAT.
    private let longTranscript = ProcessInfo.processInfo.arguments.contains("--meetings-long-transcript")
    private let partialTranscript = ProcessInfo.processInfo.arguments.contains("--meetings-partial-transcript")
    func connect(request: URLRequest) async throws {}
    func send(_ frame: SonioxFrame) async throws {
        guard !closed else { throw SonioxError.cancelled }
        if frame == .text(#"{"type":"finalize"}"#) { feed(#"{"tokens":[{"text":"<fin>","is_final":true}]}"#) }
        if frame == .text("") { feed(#"{"finished":true}"#) }
        if case .binary(let data) = frame {
            bytes += data.count
            let script = [" Let's discuss the launch plan.", " We should prepare a prototype before Friday.", " I will prepare it and you can review it.", " Agreed. Let's meet again next week."]
            if longTranscript || delivered < script.count {
                let line = script[delivered % script.count]
                let text = longTranscript ? " Line \(delivered + 1):" + line : line
                if bytes >= (delivered + 1) * 64000 {
                    try feedLine(text, isFinal: true, endOffset: 2000)
                    delivered += 1
                    emittedPartial = false
                } else if partialTranscript, !emittedPartial, bytes >= delivered * 64000 + 32000 {
                    let words = text.split(separator: " ")
                    try feedLine(" " + words.prefix(words.count / 2).joined(separator: " "), isFinal: false, endOffset: 1000)
                    emittedPartial = true
                }
            }
        }
    }
    private func feedLine(_ text: String, isFinal: Bool, endOffset: Int) throws {
        let start = delivered * 2000
        let json: [String: Any] = ["tokens": [["text": text, "is_final": isFinal,
            "start_ms": start, "end_ms": start + endOffset, "speaker": String(delivered % 2 + 1)]]]
        let data = try JSONSerialization.data(withJSONObject: json)
        feed(String(decoding: data, as: UTF8.self))
    }
    func receive() async throws -> SonioxFrame {
        if !inbox.isEmpty { return inbox.removeFirst() }
        guard !closed else { throw SonioxError.cancelled }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func close() async { closed = true; waiter?.resume(throwing: SonioxError.cancelled); waiter = nil }
    private func feed(_ text: String) {
        if let waiter { self.waiter = nil; waiter.resume(returning: .text(text)) }
        else { inbox.append(.text(text)) }
    }
}
#endif

#if os(macOS)
import Darwin
import Foundation
import LegatoAudio
import LegatoMeetings
import LegatoVoiceIdentity
import os

/// Private protocol for the app's embedded meeting command. The worker reads sealed windows from growing CAFs
/// and keeps only window evidence in memory. Closing the control pipe wakes it for final analysis.
public enum MeetingSpeakerWorker {
    public static let command = "--_meeting-speaker-worker"
    static let recordingFlag = "--recording"
    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "meeting-speaker-worker")

    public static func run(_ arguments: [String]) async throws {
        let recording = arguments.count == 3 && arguments[2] == recordingFlag
        guard arguments.count == 2 || recording,
              let id = UUID(uuidString: URL(fileURLWithPath: arguments[0]).lastPathComponent)
        else { throw CocoaError(.fileReadInvalidFileName) }

        // Core ML can write diagnostics to stdout, including during shutdown. Keep those bytes off the result pipe.
        let descriptor = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let result = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? result.close() }
        guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        setpriority(PRIO_PROCESS, 0, 10)
        let folder = URL(fileURLWithPath: arguments[0], isDirectory: true)
        let voiceRoot = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let store = MeetingStore(root: folder.deletingLastPathComponent())
        let tracks = MeetingAudioWriter(folder: folder)
        let cleaner = MeetingSpeakerCleanup(voice: VoiceIdentityService(root: voiceRoot))
        let diarizer = cleaner.diarizer

        var evidence = MeetingDiarizer.Evidence()
        var analyzedURL: URL?
        if recording {
            analyzedURL = try await collectLiveEvidence(cleaner: cleaner, diarizer: diarizer, tracks: tracks, evidence: &evidence)
        }
        guard let meeting = try await store.meeting(id: id),
              meeting.state == .processing || meeting.state == .interrupted,
              let mixURL = tracks.recordingURL(of: .mixed)
        else { return }
        let began = ContinuousClock.now
        var segments = try await store.segments(for: id)
        guard !segments.isEmpty else { return }
        RoomLogWords.fill(&segments, folder: folder)

        if analyzedURL != mixURL { evidence = .init() }
        if analyzedURL == nil { try await cleaner.prepare() }
        let reader = try MeetingTrackReader(url: mixURL)
        let preprocessedWindows = evidence.windowCount
        let diarization = try await diarizer.complete(reader, evidence: &evidence)
        let analysis = try await cleaner.analyze(diarization, segments: segments, tracks: tracks, mixURL: mixURL, began: began)
        log.notice(
            "Reused \(preprocessedWindows) of \(analysis.windows) speaker windows; final analysis \(analysis.runSeconds, format: .fixed(precision: 2), privacy: .public) s")

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try result.write(contentsOf: encoder.encode(analysis))
    }

    private static func collectLiveEvidence(
        cleaner: MeetingSpeakerCleanup, diarizer: MeetingDiarizer, tracks: MeetingAudioWriter,
        evidence: inout MeetingDiarizer.Evidence
    ) async throws -> URL? {
        var analyzedURL: URL?
        let (pulses, controlClosed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        DispatchQueue.global(qos: .utility).async {
            _ = try? FileHandle.standardInput.read(upToCount: 1)
            controlClosed.finish()
        }
        let timer = Task(priority: .utility) {
            while !Task.isCancelled {
                if case .terminated = controlClosed.yield(()) { return }
                try await Task.sleep(for: .seconds(diarizer.options.windowStep))
            }
        }
        defer { timer.cancel() }

        for await _ in pulses {
            guard let url = tracks.recordingURL(of: .mixed), let reader = try? MeetingTrackReader(url: url),
                  reader.frameCount >= SpeakerSegmentationModel.windowSamples else { continue }
            if analyzedURL == nil { try await cleaner.prepare() }
            if analyzedURL != url {
                evidence = MeetingDiarizer.Evidence()
                analyzedURL = url
            }
            try await diarizer.advance(reader, evidence: &evidence)
        }
        return analyzedURL
    }
}
#endif

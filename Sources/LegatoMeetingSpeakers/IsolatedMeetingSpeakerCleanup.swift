#if os(macOS)
import Foundation
import LegatoMeetings
import os

/// Owns the speaker worker's lifetime. Only the helper reads the growing audio and holds embeddings.
public actor IsolatedMeetingSpeakerCleanup: MeetingSpeakerCleaning {
    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "meeting-speaker-worker")
    private let executable: URL
    private let voiceRoot: URL
    private var recording: (id: UUID, worker: Worker)?
    // Recovery may start many saved meeting chains at once. Allow one finalization at a time alongside live work.
    private var finalizationInProgress = false
    private var waitingFinalizations: [CheckedContinuation<Void, Never>] = []

    public init(executable: URL, voiceRoot: URL) {
        self.executable = executable
        self.voiceRoot = voiceRoot
    }

    public func beginRecording(id: UUID, folder: URL) {
        guard recording == nil else { return }
        do {
            let worker = try Worker(executable: executable, folder: folder, voiceRoot: voiceRoot, recording: true)
            recording = (id, worker)
        } catch {
            Self.log.error("Could not start speaker preprocessing: \(error.localizedDescription, privacy: .private)")
        }
    }

    public func discardRecording(id: UUID) {
        takeRecording(id: id)?.cancel()
    }

    public func analyze(meeting: Meeting, segments: [MeetingSegment], folder: URL) async throws -> SpeakerAnalysis {
        await beginFinalization()
        defer { endFinalization() }
        try Task.checkCancellation()
        if let worker = takeRecording(id: meeting.id) {
            do {
                return try await worker.result()
            } catch {
                try Task.checkCancellation()
                Self.log.error("Speaker preprocessing failed, retrying from recording: \(error.localizedDescription, privacy: .private)")
            }
        }
        let worker = try Worker(executable: executable, folder: folder, voiceRoot: voiceRoot)
        return try await worker.result()
    }

    private func takeRecording(id: UUID) -> Worker? {
        guard let recording, recording.id == id else { return nil }
        self.recording = nil
        return recording.worker
    }

    private func beginFinalization() async {
        if finalizationInProgress {
            await withCheckedContinuation { waitingFinalizations.append($0) }
        } else {
            finalizationInProgress = true
        }
    }

    private func endFinalization() {
        if waitingFinalizations.isEmpty {
            finalizationInProgress = false
        } else {
            waitingFinalizations.removeFirst().resume()
        }
    }

    private struct WorkerFailure: LocalizedError {
        let exitStatus: Int32
        var errorDescription: String? { "The speaker worker returned no usable result (status \(exitStatus))." }
    }

    private struct Worker: Sendable {
        private let process: Process
        private let control: FileHandle
        private let output: FileHandle

        init(executable: URL, folder: URL, voiceRoot: URL, recording: Bool = false) throws {
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            process = Process()
            process.executableURL = executable
            let arguments = [MeetingSpeakerWorker.command, folder.path, voiceRoot.path]
            process.arguments = recording ? arguments + [MeetingSpeakerWorker.recordingFlag] : arguments
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = FileHandle.nullDevice
            control = inputPipe.fileHandleForWriting
            output = outputPipe.fileHandleForReading
            try process.run()
            try? inputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
        }

        func cancel() {
            if process.isRunning { process.terminate() }
            try? control.close()
            try? output.close()
        }

        func result() async throws -> SpeakerAnalysis {
            try? control.close()
            return try await withTaskCancellationHandler {
                // Pipe reads and process waiting block; never use the cooperative executor for either.
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        defer { try? output.close() }
                        do {
                            let data = try output.readToEnd() ?? Data()
                            process.waitUntilExit()
                            guard process.terminationStatus == 0, !data.isEmpty else {
                                throw WorkerFailure(exitStatus: process.terminationStatus)
                            }
                            continuation.resume(returning: try PropertyListDecoder().decode(SpeakerAnalysis.self, from: data))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
#endif

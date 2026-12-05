#if os(macOS)
import CoreAudio
import Foundation
import LegatoAudioBridge
import LegatoCore
import OSLog

/// Records the meetings driver's input. The helper owns the system output change for the lifetime
/// of the stdin pipe, so it can also restore playback when the app exits unexpectedly.
public actor MeetingLoopbackSource: AudioSource {
    public static let deviceUID = LEGATO_MEETING_LOOPBACK_UID

    public enum Failure: LocalizedError {
        case driverUnavailable
        case routeUnavailable(String)
        case routeTimedOut

        public var errorDescription: String? {
            switch self {
            case .driverUnavailable:
                "Legato Meeting Audio is unavailable. Reinstall Legato with the Mac installer and restart your Mac."
            case .routeUnavailable(let explanation):
                "Could not route meeting audio. \(explanation)"
            case .routeTimedOut:
                "Could not route meeting audio. macOS took too long to select the output."
            }
        }
    }

    private struct Lease {
        let input: MeetingHALMicSource
        let control: FileHandle
        let worker: Process
        let events: Task<Void, Never>
        let exited: AsyncStream<Void>
    }

    private static let log = Logger(subsystem: "de.gruenwald.legato", category: "meeting-route")
    private let helper: URL
    private var lease: Lease?
    private var revision = 0

    public init(helper: URL) { self.helper = helper }

    public func start(format: AudioFormatSpec) async throws -> AsyncStream<AudioChunk> {
        revision += 1
        let request = revision
        await closeLease()
        guard revision == request else { throw CancellationError() }
        try Task.checkCancellation()

        let device = try Self.device()
        let input = MeetingHALMicSource(device: device, reportsFramePosition: true)
        let stream = try await input.start(format: format)
        guard revision == request, !Task.isCancelled else {
            await input.stop()
            throw CancellationError()
        }

        let control = Pipe()
        let output = Pipe()
        let worker = Process()
        worker.executableURL = helper
        worker.arguments = [Self.deviceUID]
        worker.standardInput = control
        worker.standardOutput = output
        let (exited, exit) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        worker.terminationHandler = { _ in
            exit.yield()
            exit.finish()
        }

        let (events, feed) = AsyncStream.makeStream(of: Data.self)
        let reading = output.fileHandleForReading
        reading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                feed.finish()
            } else {
                feed.yield(data)
            }
        }
        let (ready, readiness) = AsyncThrowingStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        do {
            try worker.run()
        } catch {
            reading.readabilityHandler = nil
            try? control.fileHandleForWriting.close()
            await input.stop()
            throw Failure.routeUnavailable("The Legato audio helper could not start.")
        }

        let eventTask = Task { [weak self] in
            var buffer = Data()
            for await data in events {
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[..<newline], as: UTF8.self)
                    buffer.removeSubrange(...newline)
                    if line == "ready" {
                        readiness.yield()
                        readiness.finish()
                    } else if line.hasPrefix("error ") {
                        let description = String(line.dropFirst("error ".count))
                        readiness.finish(throwing: Failure.routeUnavailable(description))
                        Self.log.error("Meeting audio helper reported \(description, privacy: .public)")
                    }
                }
            }
            readiness.finish(throwing: Failure.routeUnavailable("The Legato audio helper stopped."))
            await self?.workerEnded(revision: request)
        }
        lease = Lease(input: input, control: control.fileHandleForWriting, worker: worker, events: eventTask, exited: exited)

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var records = ready.makeAsyncIterator()
                    guard try await records.next() != nil else { throw CancellationError() }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw Failure.routeTimedOut
                }
                defer { group.cancelAll() }
                try await group.next()
            }
            guard revision == request, lease != nil else { throw CancellationError() }
            try Task.checkCancellation()
            return stream
        } catch {
            if revision == request { await closeLease() }
            throw error
        }
    }

    public func route() async throws -> AsyncStream<AudioChunk> {
        guard let lease else { throw MicSourceError.notArmed }
        return try await lease.input.route()
    }

    public func detach() async { await lease?.input.detach() }

    public func stop() async {
        revision += 1
        await closeLease()
    }

    private func closeLease() async {
        guard let previous = lease else { return }
        lease = nil
        try? previous.control.close()
        await previous.input.stop()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in previous.exited { break }
            }
            group.addTask { try? await Task.sleep(for: .seconds(4)) }
            await group.next()
            group.cancelAll()
        }
        previous.events.cancel()
    }

    private func workerEnded(revision: Int) async {
        guard revision == self.revision, let previous = lease else { return }
        lease = nil
        try? previous.control.close()
        await previous.input.stop()
    }

    private static func device() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid = deviceUID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let status = withUnsafePointer(to: &uid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { throw Failure.driverUnavailable }
        return device
    }
}
#endif

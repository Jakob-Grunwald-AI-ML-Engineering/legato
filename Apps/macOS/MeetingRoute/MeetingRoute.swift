import CoreAudio
import Darwin
import Foundation

private struct RouteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct Route: Codable, Equatable {
    static let prefix = "de.gruenwald.legato.meeting-output."
    let listeningUID: String
    let mirrorUID: String

    init(listeningUID: String) {
        self.listeningUID = listeningUID
        self.mirrorUID = Self.prefix + UUID().uuidString
    }

    var isOwned: Bool {
        mirrorUID.hasPrefix(Self.prefix) &&
            UUID(uuidString: String(mirrorUID.dropFirst(Self.prefix.count))) != nil
    }
}

private enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)
    static let defaultOutput = kAudioHardwarePropertyDefaultOutputDevice

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw RouteError(message: "\(operation) (Core Audio \(status)).") }
    }

    static func read<Value>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout Value) throws {
        var property = address(selector)
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutableBytes(of: &value) { storage in
            AudioObjectGetPropertyData(id, &property, 0, nil, &size, storage.baseAddress!)
        }
        try check(status, "Could not read the audio route")
    }

    static func output() throws -> AudioObjectID {
        var id = unknown
        try read(system, defaultOutput, into: &id)
        return id
    }

    static func uid(_ id: AudioObjectID) throws -> String {
        var value: Unmanaged<CFString>?
        try read(id, kAudioDevicePropertyDeviceUID, into: &value)
        guard let value else { throw RouteError(message: "The selected audio output has no device identifier.") }
        return value.takeRetainedValue() as String
    }

    static func find(_ uid: String) throws -> AudioObjectID {
        var result = unknown
        var qualifier = uid as CFString
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        let status = withUnsafePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<CFString>.size), pointer, &size, &result)
        }
        try check(status, "Could not find the audio device")
        return result
    }

    /// There is no compare-and-set API for the system audio route. Make the ownership check immediately
    /// before writing, and never retry a write over a selection we did not make.
    static func select(_ device: AudioObjectID, replacing expected: AudioObjectID) throws -> Bool {
        guard try output() == expected else { return false }
        var property = address(defaultOutput)
        var id = device
        try check(AudioObjectSetPropertyData(system, &property, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &id),
                  "Could not select the meeting audio output")
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let current = try output()
            if current == device { return true }
            if current != expected { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw RouteError(message: "macOS did not select the meeting audio output.")
    }

    static func makeMirror(_ route: Route, loopbackUID: String) throws -> AudioObjectID {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Legato Meeting Audio",
            kAudioAggregateDeviceUIDKey: route.mirrorUID,
            kAudioAggregateDeviceIsPrivateKey: false,
            kAudioAggregateDeviceIsStackedKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: route.listeningUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: route.listeningUID, kAudioSubDeviceDriftCompensationKey: false],
                [kAudioSubDeviceUIDKey: loopbackUID, kAudioSubDeviceDriftCompensationKey: true]
            ]
        ]
        var device = unknown
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &device),
                  "Could not create the meeting audio output")
        return device
    }

    static func verifyMirror(_ device: AudioObjectID, listening: AudioObjectID, loopback: AudioObjectID) throws {
        var property = address(kAudioAggregateDevicePropertyActiveSubDeviceList)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            var size: UInt32 = 0
            try check(AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size),
                      "Could not read the meeting audio output devices")
            var devices = [AudioObjectID](repeating: unknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            if !devices.isEmpty {
                let status = devices.withUnsafeMutableBytes { storage in
                    AudioObjectGetPropertyData(device, &property, 0, nil, &size, storage.baseAddress!)
                }
                try check(status, "Could not read the meeting audio output devices")
                if devices.contains(listening) && devices.contains(loopback) { return }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw RouteError(message: "macOS could not combine the selected output and the Legato meeting audio device.")
    }

    static func listeningUID(_ device: AudioObjectID, loopbackUID: String) throws -> String {
        guard device != unknown else {
            throw RouteError(message: "Select a speaker or headphones in macOS Sound settings and try again.")
        }
        let uid = try uid(device)
        var transport: UInt32 = 0
        try read(device, kAudioDevicePropertyTransportType, into: &transport)
        guard uid != loopbackUID, !uid.hasPrefix(Route.prefix), transport != kAudioDeviceTransportTypeAggregate else {
            throw RouteError(message: "Select a single speaker or headphones in macOS Sound settings and try again.")
        }
        return uid
    }

    static func remove(_ route: Route) throws -> Bool {
        let device = try find(route.mirrorUID)
        if device == unknown { return true }
        if try output() == device {
            let original = try find(route.listeningUID)
            // If the original is gone, leave the aggregate active for macOS to pick a new output.
            guard original != unknown else { return false }
            _ = try select(original, replacing: device)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            guard try output() != device else { return false }
            var running: UInt32 = 0
            try read(device, kAudioDevicePropertyDeviceIsRunningSomewhere, into: &running)
            if running == 0 {
                guard try output() != device else { return false }
                try check(AudioHardwareDestroyAggregateDevice(device), "Could not remove the meeting audio output")
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
}

/// Persist ownership before touching the shared route. A later helper can finish cleanup even if
/// this helper exits without running its defer. The file lock serializes independent app instances.
private final class RouteJournal {
    private let descriptor: Int32
    private let url: URL
    private(set) var routes: [Route]

    init() throws {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appending(path: "Legato/MeetingRoute", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.appending(path: "lease").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw RouteError(message: "Could not open the meeting audio route lock.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw RouteError(message: "Another Legato session is recording meeting audio.")
        }
        let url = directory.appending(path: "routes.json")
        do {
            let routes: [Route]
            if FileManager.default.fileExists(atPath: url.path) {
                routes = try JSONDecoder().decode([Route].self, from: Data(contentsOf: url))
            } else {
                routes = []
            }
            guard routes.allSatisfy(\.isOwned) else {
                throw RouteError(message: "Could not verify the saved Legato audio routes.")
            }
            self.routes = routes
            self.url = url
            self.descriptor = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit { close(descriptor) }

    func add(_ route: Route) throws { try save(routes + [route]) }

    func cleanUp(except active: Route? = nil) throws {
        for route in routes.reversed() where route != active {
            if try HAL.remove(route) { try save(routes.filter { $0 != route }) }
        }
    }

    private func save(_ newRoutes: [Route]) throws {
        try JSONEncoder().encode(newRoutes).write(to: url, options: .atomic)
        routes = newRoutes
    }
}

@main
private struct MeetingRoute {
    static func main() {
        // The app may disappear while an error is being reported. The helper must still restore audio.
        signal(SIGPIPE, SIG_IGN)
        do { try run() }
        catch {
            let message = error.localizedDescription.replacingOccurrences(of: "\n", with: " ")
            notify("error \(message)")
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        guard CommandLine.arguments.count == 2, !CommandLine.arguments[1].isEmpty else {
            throw RouteError(message: "The meeting audio device was not specified.")
        }
        let loopbackUID = CommandLine.arguments[1]
        let journal = try RouteJournal()
        try journal.cleanUp()
        let loopback = try HAL.find(loopbackUID)
        guard loopback != HAL.unknown else {
            throw RouteError(message: "The Legato meeting audio driver is unavailable. Reinstall Legato or restart your Mac.")
        }

        do {
            try holdRoute(loopbackUID: loopbackUID, loopback: loopback, journal: journal)
        } catch {
            try? journal.cleanUp()
            throw error
        }
        try journal.cleanUp()
    }

    private static func holdRoute(loopbackUID: String, loopback: AudioObjectID, journal: RouteJournal) throws {
        var selected = HAL.unknown
        var active: Route?
        var ready = false
        while try parentStillOpen(wait: ready ? 200 : 0) {
            let current = try HAL.output()
            if ready && current == selected { continue }
            let listeningUID = try HAL.listeningUID(current, loopbackUID: loopbackUID)
            let route = Route(listeningUID: listeningUID)
            try journal.add(route)
            let mirror = try HAL.makeMirror(route, loopbackUID: loopbackUID)
            try HAL.verifyMirror(mirror, listening: current, loopback: loopback)
            if try HAL.select(mirror, replacing: current) {
                selected = mirror
                active = route
                if !ready {
                    // Report readiness exactly once. Keep the stream open for terminal errors.
                    notify("ready")
                    ready = true
                }
            }
            try journal.cleanUp(except: active)
        }
    }

    /// Both normal stop and the app's abrupt exit close the write end of this pipe.
    private static func parentStillOpen(wait milliseconds: Int32) throws -> Bool {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let result = poll(&descriptor, 1, milliseconds)
        if result == 0 || (result < 0 && errno == EINTR) { return true }
        if result > 0 && descriptor.revents & Int16(POLLHUP) != 0 { return false }
        throw RouteError(message: "The meeting audio route lost its connection to Legato.")
    }

    private static func notify(_ message: String) {
        try? FileHandle.standardOutput.write(contentsOf: Data((message + "\n").utf8))
    }
}

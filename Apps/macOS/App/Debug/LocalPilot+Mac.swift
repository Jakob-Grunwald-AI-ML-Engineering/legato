#if DEBUG && canImport(llama)
// Opt-in Debug pilot (scripts/dev/local-llama.md): the Mac's start-up of the shared local cleanup engine
// (Apps/Shared/LocalCleanup/). No armed microphone keeps the model: it loads when dictation warms up or a call needs it,
// stays 5 minutes after the last call, and drops at once under memory pressure.
import Dispatch
import Foundation

extension LocalPilot {
    /// Holds the memory-pressure source for the app's lifetime.
    nonisolated(unsafe) private static var pressure: (any DispatchSourceMemoryPressure)?

    func startMac() {
        guard !started else { return }
        started = true
        idleGrace = .seconds(300)
        idleRestartsOnUse = true
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { LocalPilot.shared.unload(reason: "memoryPressure") }
        }
        source.resume()
        Self.pressure = source
    }
}
#endif

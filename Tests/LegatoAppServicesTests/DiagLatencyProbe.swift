// TEMPORARY DIAGNOSTIC (real-deps runner evidence; remove before merging).
import Foundation
import Testing

/// Timestamped lines for one test, from any thread.
final class Diag: Sendable {
    let name: String
    let start = ContinuousClock.now
    init(_ name: String) { self.name = name }
    func log(_ message: String) {
        let ms = start.duration(to: .now).components
        print("DIAG up=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime)) \(name) +\(ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000)ms main=\(Thread.isMainThread) \(message)")
    }
}

/// For 45 s from the start of the run, once a second: the worst wait for a main-actor job and for a pool job (the
/// cooperative pool), measured from a thread of its own, plus the processor count.
@Test func diagnosticMainActorAndPoolLatency() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        Thread.detachNewThread {
            print("DIAG-LAT cpus=\(ProcessInfo.processInfo.activeProcessorCount)")
            let start = ContinuousClock.now
            var worstMain = Duration.zero, worstPool = Duration.zero, window = ContinuousClock.now
            func hop(_ body: @escaping @Sendable (DispatchSemaphore) -> Void) -> Duration {
                let sent = ContinuousClock.now, done = DispatchSemaphore(value: 0)
                body(done)
                done.wait()
                return sent.duration(to: .now)
            }
            while start.duration(to: .now) < .seconds(45) {
                worstMain = max(worstMain, hop { s in Task { @MainActor in s.signal() } })
                worstPool = max(worstPool, hop { s in Task.detached { s.signal() } })
                if window.duration(to: .now) >= .seconds(1) {
                    func ms(_ d: Duration) -> Int64 { d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000 }
                    print("DIAG-LAT up=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime)) t=\(start.duration(to: .now).components.seconds)s mainMs=\(ms(worstMain)) poolMs=\(ms(worstPool))")
                    worstMain = .zero; worstPool = .zero; window = .now
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            done.resume()
        }
    }
}

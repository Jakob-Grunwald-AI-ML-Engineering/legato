import Foundation
import Synchronization
import Testing
@testable import LegatoCore

@Suite struct LingerTests {
    @Test func zeroOrNegativeSecondsMeanOff() {
        #expect(Linger.seconds(0) == .off)
        #expect(Linger.seconds(-5) == .off)
        #expect(Linger.zero == .off)
        #expect(!Linger.off.holdsLease)
    }

    @Test func aDurationHoldsTheLeaseWithATimeout() {
        #expect(Linger.seconds(30).holdsLease)
        #expect(Linger.seconds(30).timeout == .seconds(30))
    }

    @Test func indefiniteHoldsTheLeaseWithoutATimeout() {
        #expect(Linger.indefinite.holdsLease)
        #expect(Linger.indefinite.timeout == nil)
        #expect(Linger.off.timeout == nil)
    }
}

/// Virtual time for sleeps: `advance(by:)` wakes the sleepers whose deadline has come. A cancelled
/// sleeper throws.
final class VirtualClock: Sendable {
    private struct State {
        var now = Duration.zero
        var nextID = 0
        var waiters: [Int: (deadline: Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var requested: [Duration] = []
    }
    private let state = Mutex(State())

    /// The durations every sleep asked for, in order.
    var requested: [Duration] { state.withLock { $0.requested } }
    var pendingCount: Int { state.withLock { $0.waiters.count } }
    var now: Duration { state.withLock { $0.now } }

    func advance(by d: Duration) {
        let due = state.withLock { s -> [CheckedContinuation<Void, any Error>] in
            s.now += d
            let ids = s.waiters.filter { $0.value.deadline <= s.now }.keys
            return ids.compactMap { s.waiters.removeValue(forKey: $0)?.continuation }
        }
        for c in due { c.resume() }
    }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] d in
            let id = state.withLock { s -> Int in
                s.nextID += 1
                return s.nextID
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    let cancelled = state.withLock { s -> Bool in
                        if Task.isCancelled { return true }
                        s.waiters[id] = (s.now + d, c)
                        s.requested.append(d)
                        return false
                    }
                    if cancelled { c.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let c = state.withLock { $0.waiters.removeValue(forKey: id)?.continuation }
                c?.resume(throwing: CancellationError())
            }
        }
    }
}

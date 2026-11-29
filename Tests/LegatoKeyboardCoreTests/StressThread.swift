import Foundation

/// Runs a long, CPU-bound seeded loop on a thread of its own and awaits its result. A synchronous test runs on a Swift
/// concurrency pool thread, and the pool has one thread per core (three on a CI runner, where every test of the package
/// shares one process): a loop holding one for half a minute starves the async tests around it until their deadlines
/// pass. On its own thread the loop still takes its CPU time, but the pool stays free. Issues are recorded by the
/// caller, in the test's task.
func onStressThread<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

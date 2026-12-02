/// Time this process was running to see an outcome, for judging a device by a timeout. Each observation credits the
/// time since the previous one, but at most `cap`: a wait that resumes long after it asked to (heavy load, a starved
/// concurrency pool, a debugger) was a stall of the whole process, in which the device's buffers could not have been
/// processed either, so it is not evidence against the device. The credit never exceeds the real elapsed time, and
/// a wait that keeps observing every `cap` or sooner still ends after `timeout`.
struct ObservedTime {
    private(set) var elapsed: Double = 0
    private var last: Double
    let cap: Double

    init(now: Double, cap: Double) {
        last = now; self.cap = cap
    }

    mutating func observe(_ now: Double) {
        elapsed += min(max(0, now - last), cap)
        last = now
    }
}

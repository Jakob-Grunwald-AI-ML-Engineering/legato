import Foundation

/// How long a mic lease outlives a run, so the next run starts without activating the audio session again.
public enum Linger: Sendable, Hashable {
    /// Released as soon as the run ends.
    case off
    /// Released this long after the run ends, unless a new run starts first (each run restarts the whole time).
    case duration(Duration)
    /// Never expires on its own: held until it is ended explicitly (`endLease`, `endKeepAlive`), a system
    /// event takes the mic, or a start finds it dead.
    case indefinite

    /// Alias of `.off`, for call sites that read as "no linger".
    public static let zero = Linger.off

    /// `.off` for zero or less.
    public static func seconds(_ seconds: Int) -> Linger {
        seconds > 0 ? .duration(.seconds(seconds)) : .off
    }

    /// The lease outlives the run, for a while or for good.
    public var holdsLease: Bool { self != .off }

    /// How long the lease lives after a run; nil for `.off` and `.indefinite` (no timer).
    public var timeout: Duration? {
        if case .duration(let d) = self { return d }
        return nil
    }
}

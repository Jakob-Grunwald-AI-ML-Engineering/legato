import Foundation
import LegatoCore
import Synchronization

public struct AudioInputCandidate: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable { case combined, builtIn, wired, bluetooth, continuity, aggregate, virtual, other }
    public let id: String
    public let name: String
    public let kind: Kind
    public let available: Bool
    public let channels: Int?
    public let sampleRate: Double?
    /// Stable across launches and reconnects (Core Audio's device UID on the Mac; `id` there is the session-local
    /// device number). Nil where `id` is already stable (iOS port UIDs).
    public let uid: String?
    public init(id: String, name: String, kind: Kind, available: Bool = true, channels: Int? = nil, sampleRate: Double? = nil,
                uid: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.available = available
        self.channels = channels; self.sampleRate = sampleRate; self.uid = uid
    }
    public var isUsable: Bool {
        available && !id.isEmpty && kind != .aggregate && kind != .virtual && kind != .other
            && (channels.map { $0 > 0 } ?? true) && (sampleRate.map { $0.isFinite && $0 > 0 } ?? true)
    }
    public static func ordered(_ inputs: [Self]) -> [Self] {
        func rank(_ kind: Kind) -> Int {
            switch kind { case .combined: -1; case .builtIn: 0; case .wired: 1; case .bluetooth: 2; case .continuity: 3; default: 4 }
        }
        return inputs.filter(\.isUsable).sorted { a, b in
            rank(a.kind) == rank(b.kind) ? a.id < b.id : rank(a.kind) < rank(b.kind)
        }
    }
}

public struct AutomaticInputDiagnostics: Sendable, Codable {
    public var selected: AudioInputCandidate?
    public var candidates: [AudioInputCandidate] = []
    public var convertedSampleRate: Double = 0
    public var convertedChannels = 0
    public var buffers = 0
    public var frames = 0
    public var lastBufferUptime: Double?
    public var rms: Double = 0
    public var quality = InputSignalQuality()
    public var calibration = "idle"
    public var selectedReason = "none"
    public var recoveries = 0
    public var state = "idle"
    public var rejectedInputs: [String: String] = [:]
    public var qualityComparison = "not attempted"
    public var error: String?
    /// Reports actual PCM freshness, including while the keyboard has detached its consumer.
    public var captureHealthy: Bool {
        state == "capturing" && lastBufferUptime.map { ProcessInfo.processInfo.systemUptime - $0 < 2 } == true
    }
    public init() {}
}

struct AutomaticInputHardware: Sendable {
    let candidates: @Sendable () async -> [AudioInputCandidate]
    let make: @Sendable (AudioInputCandidate) -> any AudioSource
    let isCurrent: @Sendable (AudioInputCandidate) async -> Bool
    var fallbackFromCombined: (@Sendable (String) async throws -> Void)? = nil
    /// The `id` of the system's default input, for `MicrophonePreference.systemDefault`.
    var defaultInputID: @Sendable () -> String? = { nil }
}

/// Distinguishes a rejected category downgrade from a recoverable engine-start failure.
/// Preserve the native cause so a background admission refusal remains diagnosable.
struct CombinedInputFallbackFailure: Error, LocalizedError, CustomNSError {
    let cause: any Error
    var errorDescription: String? { "Open Legato to ready the microphone again." }
    static var errorDomain: String { "Legato.CombinedInputFallback" }
    var errorCode: Int { 1 }
    var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: errorDescription!, NSUnderlyingErrorKey: cause as NSError]
    }
}

public enum AutomaticInputError: Error, Sendable, LocalizedError {
    case noUsableInput, noPCM
    public var errorDescription: String? {
        switch self {
        case .noUsableInput: "No working microphone input is available. Reconnect a microphone and tap Record again."
        case .noPCM: "The selected microphone stopped delivering audio. Tap Record to retry."
        }
    }
}

/// Uses the system's combined input when admitted in dual-route mode; otherwise prefers built-in, or the input
/// `preference` names (see `MicrophonePreference`). Silence is healthy PCM.
/// Missing/invalid buffers and native source failure trigger bounded same-stream recovery.
public actor AutomaticInputSource: ResumableAudioSource {
    public nonisolated let resumptions: AsyncStream<Void>
    private let resumeSink: AsyncStream<Void>.Continuation
    private nonisolated let diagnosticState = Mutex(AutomaticInputDiagnostics())
    public nonisolated var diagnostics: AutomaticInputDiagnostics { diagnosticState.withLock { $0 } }
    public static func availableInputs() async -> [AudioInputCandidate] { await AutomaticInputHardware.live.candidates() }
    private let hardware: AutomaticInputHardware
    /// Read at every connect (start and recovery), so a changed setting applies to the next capture.
    private let preference: @Sendable () -> MicrophonePreference
    private let timeout: Duration
    private let clock: @Sendable () -> Double
    private let preflight: Duration
    private let healthInterval: Duration
    private var qualityMeter = InputQualityMeter()
    private var clippingWindows = 0
    private var qualityTrialUsed = false
    private let router = TapRouter()
    private var source: (any AudioSource)?
    private var selected: AudioInputCandidate?
    private var pump: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var format: AudioFormatSpec?
    private var generation = 0
    private var routeGeneration = 0
    private var attached = false
    private var connecting = false
    private var fault = false
    private var failed: Set<String> = []
    private var combinedFallbackUsed = false
    private var recoveryCount = 0
    private var recoveryBudgetUsed = 0
    private var healthySince: Double?
    /// Silence since the selected input's last buffer, as observed while this process ran (`ObservedTime`).
    private var silence = ObservedTime(now: 0, cap: 0)

    public init(preference: @escaping @Sendable () -> MicrophonePreference = { .automatic }) {
        self.preference = preference
        hardware = .live; timeout = .seconds(2); preflight = .zero; healthInterval = .seconds(1); clock = { ProcessInfo.processInfo.systemUptime }
        (resumptions, resumeSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }
    /// `healthInterval` defaults to half the no-PCM timeout. Both timeouts count observed time (`ObservedTime`), so a
    /// stall of the whole process cannot fake a dead microphone. Tests pass a large timeout (an upper bound that
    /// only a silent input reaches) with a short interval.
    init(hardware: AutomaticInputHardware, timeout: Duration = .milliseconds(100), preflight: Duration = .zero,
         healthInterval: Duration? = nil, clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
         preference: @escaping @Sendable () -> MicrophonePreference = { .automatic }) {
        self.hardware = hardware; self.preference = preference; self.timeout = timeout; self.preflight = preflight; self.clock = clock
        self.healthInterval = healthInterval ?? timeout / 2
        (resumptions, resumeSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }
    public func start(format: AudioFormatSpec) async throws -> AsyncStream<AudioChunk> {
        await stop()
        try Task.checkCancellation()
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else { throw MicSourceError.invalidInputFormat }
        let token = generation
        combinedFallbackUsed = false
        self.format = format; attached = true; failed = []; recoveryCount = 0; recoveryBudgetUsed = 0; healthySince = nil; qualityTrialUsed = false
        diagnosticState.withLock { $0 = AutomaticInputDiagnostics(); $0.state = "starting" }
        let stream = makeStream()
        do { try await connect(format: format, token: token) }
        catch {
            if token == generation { await stop(); diagnosticState.withLock { $0.state = "failed"; $0.error = Self.diagnosticFailure(error) } }
            throw error
        }
        installWatchdog(token: token)
        return stream
    }
    public func route() async throws -> AsyncStream<AudioChunk> {
        guard let format else { throw MicSourceError.notArmed }
        attached = true
        let stream = makeStream(), token = generation
        // A keyboard may reopen during an autonomous repair. Join that repair rather than
        // treating its temporarily absent engine as a lost foreground admission.
        while connecting {
            try await Task.sleep(for: .milliseconds(10))
            try check(token)
        }
        guard source != nil else { throw MicSourceError.notArmed }
        // A device that vanished while detached is found here, not only when its stream-end is processed.
        let routeChanged = if let selected { await !hardware.isCurrent(selected) } else { false }
        guard token == generation else { throw CancellationError() }
        if fault || isStale() || routeChanged {
            try await recover(token: token, format: format)
        }
        return stream
    }
    #if DEBUG || LEGATO_INTERNAL
    /// Stops only the physical engine, preserving the held lease and consumer. Exercises the
    /// same recovery path as an unexpected engine loss, without changing system audio routes.
    public func interruptCaptureForDiagnostics() async {
        await source?.stop()
    }
    #endif
    public func detach() async {
        attached = false
        router.setSink(nil)
        // The engine remains owned by the lease. Monitor and repair it even without a run,
        // otherwise a headset disconnect silently leaves the Live Activity claiming readiness.
    }
    public func stop() async {
        generation += 1; routeGeneration += 1; attached = false; connecting = false; format = nil
        watchdog?.cancel(); watchdog = nil
        let old = source, oldPump = pump
        source = nil; selected = nil; pump = nil
        oldPump?.cancel(); router.setSink(nil)
        await old?.stop(); await oldPump?.value
        diagnosticState.withLock { $0.state = "idle" }
    }
    private func makeStream() -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(256))
        router.setSink(continuation); return stream
    }
    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
    /// The first-PCM wait polls every 10 ms; a resumption later than this was the process stalling, not the input.
    private static let pollCap = 0.05
    /// No buffer for `timeout` of observed time. The watchdog observes every `healthInterval`, so a stall of the
    /// whole process credits one interval: the pump that would have delivered the buffers was not running either.
    private func isStale() -> Bool {
        silence.observe(clock())
        return silence.elapsed > Self.seconds(timeout)
    }
    private func connect(format: AudioFormatSpec, token: Int, only: [AudioInputCandidate]? = nil) async throws {
        connecting = true
        defer { if token == generation { connecting = false } }
        let candidates = await hardware.candidates()
        diagnosticState.withLock { $0.candidates = candidates }
        let order = only?.filter(\.isSelectable)
            ?? AudioInputCandidate.ordered(candidates, preference: preference(), defaultID: hardware.defaultInputID())
        for candidate in order where !failed.contains(candidate.id) {
            try check(token)
            let fresh = hardware.make(candidate)
            source = fresh; selected = candidate; routeGeneration += 1
            let route = routeGeneration
            fault = false; qualityMeter = InputQualityMeter(); clippingWindows = 0
            diagnosticState.withLock {
                $0.selected = candidate; $0.state = "starting"; $0.error = nil
                $0.buffers = 0; $0.frames = 0; $0.lastBufferUptime = nil; $0.rms = 0
                $0.quality = InputSignalQuality(); $0.calibration = "checking"
            }
            silence = ObservedTime(now: clock(), cap: Self.seconds(healthInterval))
            do {
                let chunks = try await fresh.start(format: format)
                try check(token)
                pump = Task { [weak self] in
                    for await chunk in chunks {
                        guard !Task.isCancelled, await self?.receive(chunk, token: token, route: route) == true else { break }
                    }
                    await self?.ended(token: token, route: route)
                }
                // Judged on observed time, and the PCM is checked again after every wait: a process that stalled
                // past the timeout (the pump starved with it) has not seen the input fail.
                var waited = ObservedTime(now: clock(), cap: Self.pollCap)
                let minimumFrames = format.sampleRate * Self.seconds(preflight)
                while true {
                    try check(token)
                    if fault { throw AutomaticInputError.noPCM }
                    if diagnosticState.withLock({ $0.buffers > 0 && Double($0.frames) >= minimumFrames }) {
                        let current = await hardware.candidates().first { $0.id == candidate.id }
                        try check(token)
                        diagnosticState.withLock {
                            $0.selected = current ?? candidate; $0.state = "capturing"; $0.calibration = "ready-" + $0.quality.state
                            $0.selectedReason = candidate.kind == .combined ? "combined route, measured PCM" :
                                (candidate.kind == .builtIn ? "built-in preference, measured PCM" : "physical fallback, measured PCM")
                        }
                        return
                    }
                    if waited.elapsed >= Self.seconds(timeout) { throw AutomaticInputError.noPCM }
                    try await Task.sleep(for: .milliseconds(10))
                    waited.observe(clock())
                }
            } catch {
                await fresh.stop()
                pump?.cancel(); pump = nil
                try check(token)
                failed.insert(candidate.id)
                diagnosticState.withLock { $0.error = error.localizedDescription; $0.rejectedInputs[candidate.id] = error.localizedDescription }
                source = nil
            }
        }
        // Admission may have succeeded while the device/engine cannot supply the full
        // combined route. Downgrade once per lease, then inventory the single-input session.
        if !combinedFallbackUsed, candidates.contains(where: { $0.kind == .combined && failed.contains($0.id) }),
           let fallback = hardware.fallbackFromCombined {
            try check(token)
            combinedFallbackUsed = true
            do { try await fallback(diagnostics.error ?? "Combined input delivered no audio") }
            catch {
                try check(token)
                throw CombinedInputFallbackFailure(cause: error)
            }
            try check(token)
            try await connect(format: format, token: token)
            diagnosticState.withLock { $0.selectedReason = "combined capture unavailable; physical fallback, measured PCM" }
            return
        }
        throw AutomaticInputError.noUsableInput
    }
    private func receive(_ chunk: AudioChunk, token: Int, route: Int) async -> Bool {
        guard token == generation, route == routeGeneration, let format else { return false }
        guard chunk.format == format, !chunk.samples.isEmpty,
              chunk.samples.count % max(1, format.channelCount) == 0, chunk.samples.allSatisfy(\.isFinite) else {
            if !chunk.samples.isEmpty { fault = true; return false }
            return true
        }
        if healthySince == nil { healthySince = clock() }
        if let healthySince, clock() - healthySince >= 30 { recoveryBudgetUsed = 0 }
        let quality = qualityMeter.observe(chunk)
        if quality.seconds >= 2 {
            clippingWindows = quality.clippedFraction >= 0.15 ? clippingWindows + 1 : 0
            qualityMeter = InputQualityMeter()
        }
        silence = ObservedTime(now: clock(), cap: silence.cap)
        diagnosticState.withLock {
            $0.buffers += 1; $0.frames += chunk.samples.count / max(1, format.channelCount)
            $0.lastBufferUptime = clock(); $0.rms = quality.rms; $0.quality = quality
            $0.convertedSampleRate = format.sampleRate; $0.convertedChannels = format.channelCount
        }
        if attached { router.handle(chunk) }
        return true
    }
    private func ended(token: Int, route: Int) async {
        guard token == generation, route == routeGeneration else { return }
        fault = true
        guard !connecting, format != nil else { return }
        Task { [weak self] in await self?.checkHealth(token: token) }
    }
    private func installWatchdog(token: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self, healthInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: healthInterval) } catch { return }
                await self?.checkHealth(token: token)
            }
        }
    }
    private func checkHealth(token: Int) async {
        guard token == generation, !connecting, let format else { return }
        let routeChanged = if let selected { await !hardware.isCurrent(selected) } else { true }
        guard token == generation, !connecting else { return }
        // A microphone the user chose stays, clipping or not.
        if !fault && !isStale() && !routeChanged && clippingWindows >= 2 && !qualityTrialUsed && preference() == .automatic {
            await compareClippingAlternative(token: token, format: format)
            return
        }
        guard fault || isStale() || routeChanged else { return }
        do { try await recover(token: token, format: format) } catch { await failIfCurrent(token, error: error) }
    }
    /// One sequential comparison per requested recording, only after four seconds of severe clipping.
    /// Quiet audio is never classified as broken or accepted as evidence of clearer speech.
    private func compareClippingAlternative(token: Int, format: AudioFormatSpec) async {
        guard let original = selected else { return }
        let baseline = diagnostics.quality
        let alternatives = AudioInputCandidate.ordered(await hardware.candidates()).filter {
            $0.id != original.id && !failed.contains($0.id)
        }
        guard token == generation, attached, !connecting, let alternate = alternatives.first else { return }
        qualityTrialUsed = true; connecting = true
        diagnosticState.withLock { $0.qualityComparison = "checking lower distortion" }
        let old = source; source = nil; routeGeneration += 1; pump?.cancel(); pump = nil
        await old?.stop()
        do {
            try check(token)
            try await connect(format: format, token: token, only: [alternate])
            let measured = diagnostics.quality
            if measured.rms > 0 && measured.clippedFraction < baseline.clippedFraction / 2 {
                diagnosticState.withLock {
                    $0.selectedReason = "measured lower clipping; speech clarity unranked"
                    $0.qualityComparison = "lower distortion accepted"
                }
            } else {
                let trial = source; source = nil; routeGeneration += 1; pump?.cancel(); pump = nil
                await trial?.stop()
                try check(token)
                try await connect(format: format, token: token, only: [original])
                diagnosticState.withLock { $0.qualityComparison = "no measured improvement; original restored" }
            }
            resumeSink.yield()
        } catch {
            guard token == generation else { return }
            // A failed trial must not sacrifice the previously working input.
            do {
                try await connect(format: format, token: token, only: [original])
                diagnosticState.withLock { $0.qualityComparison = "trial failed; original restored" }
                resumeSink.yield()
            } catch { await failIfCurrent(token, error: error) }
        }
    }
    private func recover(token: Int, format: AudioFormatSpec) async throws {
        try check(token)
        guard !connecting, recoveryBudgetUsed < 3 else { throw AutomaticInputError.noPCM }
        connecting = true
        healthySince = nil
        defer { if token == generation { connecting = false } }
        var lastError: any Error = AutomaticInputError.noPCM
        while recoveryBudgetUsed < 3 {
            recoveryCount += 1
            recoveryBudgetUsed += 1
            diagnosticState.withLock { $0.state = "recovering"; $0.recoveries = recoveryCount }
            let old = source, oldPump = pump
            source = nil; pump = nil; routeGeneration += 1
            oldPump?.cancel(); await old?.stop()
            try check(token)
            // A route that failed during a transient Bluetooth transition can become healthy
            // again. Reconsider it within the bounded recovery budget, including a sole mic.
            failed = []
            do {
                try await connect(format: format, token: token)
                resumeSink.yield()
                return
            } catch {
                try check(token)
                if error is CombinedInputFallbackFailure { throw error }
                lastError = error
                connecting = true
                if recoveryBudgetUsed < 3 { try await Task.sleep(for: .milliseconds(150)) }
            }
        }
        throw lastError
    }
    private func failIfCurrent(_ token: Int, error: any Error) async {
        guard token == generation else { return }
        watchdog?.cancel(); watchdog = nil
        let old = source; source = nil; pump?.cancel(); pump = nil
        await old?.stop()
        guard token == generation else { return }
        diagnosticState.withLock { $0.state = "failed"; $0.error = Self.diagnosticFailure(error) }
        router.setSink(nil)
    }
    private static func diagnosticFailure(_ error: any Error) -> String {
        if let fallback = error as? CombinedInputFallbackFailure { return String(describing: fallback.cause) }
        return error.localizedDescription
    }
    private func check(_ token: Int) throws { try Task.checkCancellation(); guard token == generation else { throw CancellationError() } }
}

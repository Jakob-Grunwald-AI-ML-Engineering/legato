import Foundation
import LegatoAgent
import LegatoKeyboardCore

/// Chunk mode's run ("Clean as I speak"; `LiveChunking` holds its rules), one owner for the iPhone's staged live run
/// (`DictationPipeline`) and the Mac draft (`MacComposerDraft`): when a pass starts, the window it cleans (valve, frozen
/// sentences, continuous context), one pass at a time with one follow-up queued, what a landed pass freezes and shows (at
/// once, or dropped: nothing is kept to apply later), the long-pause timer and the stop's rest. The host says what its open
/// unit is, why a pass may not start or show now, how a window is cleaned, and draws the shimmer and the shown text.
@MainActor final class LiveChunkDriver {
    /// The open unit's raw final words, starting at run word `start`.
    struct Open: Equatable {
        var start: Int
        var text: String
        var end: Int { start + LiveChunkDriver.wordCount(text) }
    }

    struct Host {
        /// The chunk run in progress (nil: none): its owner (a run or a draft) and its open unit (nil: none now).
        var current: @MainActor () -> (owner: String, open: Open?)?
        /// Why a pass may not start now, nil when it may.
        var blocked: @MainActor () -> String? = { nil }
        /// Why a landed pass may not show now, nil when it may.
        var holdsLanding: @MainActor () -> String? = { nil }
        /// The text before the open unit, as context.
        var before: @MainActor () -> String
        /// One cleanup of `raw` (the raw words from run word `start`) after `before`, with `earlier` (the unit's frozen
        /// sentences) as context: prepared when the pass starts, awaited in its task. Nil: no result (the host is gone).
        var clean: @MainActor (_ raw: String, _ start: Int, _ before: String, _ earlier: [String]) -> @MainActor (SentenceCleanupProgress?) async -> DictationCleanedLine?
        /// Optional display of the running pass, independent of the text that lands and can be sent.
        var progress: (@MainActor (_ owner: String, _ start: Int, _ progress: LiveDictationRun.CleanupProgress) -> Void)? = nil
        /// The open unit starting at `start` of `owner` shimmers `mark` (nil: nothing is being cleaned).
        var cleaning: @MainActor (_ owner: String, _ start: Int, _ mark: LiveDictationRun.Cleaning?) -> Void
        /// A pass landed and shows: the open unit starting at `start` shows `shown.text` in place of its raw words up to
        /// `shown.end` (nil: nothing yet), and nothing shimmers.
        var show: @MainActor (_ owner: String, _ start: Int, _ shown: (end: Int, text: String)?) -> Void
        /// Counts and timings, never text.
        var log: @MainActor (_ event: String, _ fields: [String: Any]) -> Void = { _, _ in }
    }

    /// The chunk state of the run in progress: its open unit's frozen sentences and last pass (`unit`, which applies while the
    /// open unit starts at `unit.start`) and the pass running over the raw words `start..<end`. `again`: a trigger came while
    /// one ran; the next pass starts when it lands. Nothing here sends.
    private struct State {
        let owner: String
        var unit: LiveChunking.Unit
        var running: (id: UUID, start: Int, end: Int, task: Task<LiveChunking.Pass?, Never>)?
        var again = false
    }
    private var state: State?
    private var longPauseTimer: Task<Void, Never>?
    private let host: Host
    private let longPause: Duration
    private let clock: any Clock<Duration>

    init(host: Host, longPause: Duration = LiveChunking.longPause, clock: any Clock<Duration> = ContinuousClock()) {
        self.host = host; self.longPause = longPause; self.clock = clock
    }

    nonisolated static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// The chunk state of `owner`'s open unit starting at `start`, if there is one.
    func unit(owner: String, start: Int) -> LiveChunking.Unit? {
        guard let state, state.owner == owner, state.unit.start == start else { return nil }
        return state.unit
    }

    /// Drops the chunk state: a pass still running is cancelled and its result dropped.
    func reset() {
        state?.running?.task.cancel(); state = nil
        cancelLongPause()
    }

    private func state(owner: String, start: Int) -> State {
        if let state, state.owner == owner, state.unit.start == start { return state }
        return State(owner: owner, unit: .init(start: start))
    }

    /// The run word where the last pass ended: the one running, else the last that landed, else the frozen end.
    private static func passEnd(_ state: State) -> Int { state.running?.end ?? state.unit.last?.end ?? state.unit.frozenEnd }

    private func log(_ event: String, _ owner: String, _ fields: [String: Any] = [:]) {
        host.log(event, fields.merging(["run": String(owner.prefix(8))]) { $1 })
    }

    // MARK: Passes

    /// Final words arrived, an admitted pause came (`endpoint`) or the long pause ran out (`longPause`): a pass starts when the
    /// final words since the last pass meet `LiveChunking.trigger`'s rule. Words still being recognised are not in the open
    /// unit's raw words, so a window ends at the last final word.
    func onWords(endpoint: Bool = false, longPause: Bool = false) {
        guard let current = host.current(), let open = current.open else { return }
        let since = Self.passEnd(state(owner: current.owner, start: open.start))
        guard let trigger = LiveChunking.trigger(text: open.text, start: open.start, since: since, endpoint: endpoint,
                                                 longPause: longPause) else {
            // Counts only: an admitted pause after too few new words (the long pause will take them).
            let new = open.end - since
            if endpoint, new > 0 { log("live2.chunk.skip", current.owner, ["guard": "fewWords", "words": new]) }
            return
        }
        pass(trigger)
    }

    /// A pass (a trigger, or nil: a pause or the stop, or the follow-up a landing starts): the valve freezes sentences so the
    /// window stays within the cap, then a pass cleans the open unit's raw words after the frozen ones and, when it lands,
    /// the host shows it. One pass at a time: a trigger while one runs queues one follow-up.
    func pass(_ trigger: LiveChunking.Trigger? = nil) {
        guard let current = host.current() else { return }
        let owner = current.owner
        if let trigger {
            // Counts only: what started a pass, how many final words it found since the last pass, and whether one was running.
            var fields: [String: Any] = ["reason": trigger.reason, "running": state?.owner == owner && state?.running != nil]
            if let open = current.open { fields["words"] = open.end - Self.passEnd(state(owner: owner, start: open.start)) }
            log("live2.chunk.trigger", owner, fields)
        }
        // Counts only: why a pause or a trigger started no pass.
        func skip(_ reason: String) { log("live2.chunk.skip", owner, ["guard": reason]) }
        if let reason = host.blocked() { return skip(reason) }
        guard let open = current.open else { return skip("noOpenUnit") }
        var next = state(owner: owner, start: open.start)
        defer { state = next }
        guard next.running == nil else { next.again = true; return skip("running") }
        let end = open.end
        guard let froze = next.unit.prepare(end: end) else { return skip("nothingNew") }
        if froze > 0 { log("live2.chunk.valve", owner, ["frozen": froze, "words": end - next.unit.frozenEnd]) }
        let windowStart = next.unit.frozenEnd
        let raw = LiveChunking.words(from: windowStart - open.start, of: open.text)
        // The same continuous context as a line: the text before the unit, then its frozen sentences.
        let before = [host.before(), next.unit.frozenText].filter { !$0.isEmpty }.joined(separator: " ")
        let clean = host.clean(raw, windowStart, before, next.unit.frozen.map(\.text))
        let id = UUID()
        let preview: SentenceCleanupProgress? = if host.progress != nil {
            { [weak self, source = CleanupPreviewSource(raw), frozen = next.unit.frozenText] update in
                guard let update, let progress = source.render(update, frozen: frozen, precedingWords: windowStart - open.start) else { return }
                await self?.showProgress(progress, id: id, owner: owner, open: open)
            }
        } else { nil }
        let task = Task { [weak self] () -> LiveChunking.Pass? in
            let started = ContinuousClock.now
            guard let line = await clean(preview) else { return nil }
            var pass = LiveChunking.pass(start: windowStart, raw: raw, cleaned: line.text)
            pass.cleaned = line.status == .cleaned
            self?.log("live2.chunk.pass", owner, ["words": end - windowStart, "sentences": pass.sentences.count, "landed": pass.cleaned,
                                                  "reason": line.reason ?? "", "ms": Self.milliseconds(since: started)])
            return pass
        }
        next.running = (id, windowStart, end, task)
        // The words in the pass shimmer (not the frozen sentences, not words said after it) until it lands.
        host.cleaning(owner, open.start, .init(skip: Self.wordCount(next.unit.frozenText), end: end))
        Task { [weak self] in
            let pass = await task.value
            self?.landed(pass, owner: owner, task: task)
        }
    }

    private func showProgress(_ progress: LiveDictationRun.CleanupProgress, id: UUID, owner: String, open: Open) {
        guard state?.running?.id == id, host.blocked() == nil, host.holdsLanding() == nil,
              let current = host.current(), current.owner == owner, current.open?.start == open.start else { return }
        host.progress?(owner, open.start, progress)
    }

    /// A pass landed: the sentences it settled (`LiveChunking.settled`, against the pass before) are frozen, and the host shows
    /// the frozen sentences and the rest of the pass, then the raw words said since, at once. A pass that cannot show now (the
    /// run moved past it: the unit closed, the run ended, a hold is on the text) is dropped (`live2.chunk.dropped`).
    private func landed(_ pass: LiveChunking.Pass?, owner: String, task: Task<LiveChunking.Pass?, Never>) {
        guard var landing = state, landing.owner == owner, landing.running?.task == task else {
            return log("live2.chunk.dropped", owner, ["reason": "superseded"])
        }
        landing.running = nil
        defer {
            if state?.again == true { state?.again = false; self.pass() }
        }
        // Why the pass cannot show now, if it cannot.
        func dropReason() -> String? {
            guard let pass else { return "noResult" }
            guard let current = host.current(), current.owner == owner else { return "runEnded" }
            if let held = host.holdsLanding() { return held }
            guard let open = current.open, open.start == landing.unit.start else { return "unitClosed" }
            if pass.end > open.end { return "wordsChanged" }
            return pass.start == landing.unit.frozenEnd ? nil : "otherWords"
        }
        let dropped = dropReason()
        guard dropped == nil, let pass, let froze = landing.unit.land(pass) else {
            log("live2.chunk.dropped", owner, ["reason": dropped ?? "otherWords"])
            state = landing
            // Nothing is cleaning the open unit now. A unit a tap or the stop closed keeps the mark they set.
            host.cleaning(owner, landing.unit.start, nil)
            return
        }
        state = landing
        host.show(owner, landing.unit.start, landing.unit.shown)
        log("live2.chunk.show", owner, ["frozen": landing.unit.frozen.count, "froze": froze, "held": landing.unit.last?.sentences.count ?? 0])
    }

    /// The unit of `owner` starting at `start` closed by the stop (`unit`: its raw words): the frozen sentences and the last
    /// pass's text when they cover it (or the pass running over the rest, awaited); otherwise the frozen sentences and the rest
    /// cleaned once more after `before`, a window of about `LiveChunking.capWords`. Nil when nothing is frozen and no pass
    /// covers it (the unit is cleaned as usual), or when that last call failed.
    func rest(owner: String, start: Int, unit: String, before: String) async -> String? {
        guard let current = state, current.owner == owner, current.unit.start == start else { return nil }
        let end = start + Self.wordCount(unit)
        let frozenEnd = current.unit.frozenEnd
        guard frozenEnd <= end else { return nil }
        if let text = current.unit.text(through: end) { return text }
        if let running = current.running, running.start == frozenEnd, running.end == end {
            if let pass = await running.task.value, pass.cleaned { return LiveSegment.joined([current.unit.frozenText, pass.text]) }
            return nil
        }
        guard !current.unit.frozen.isEmpty else { return nil }
        let raw = LiveChunking.words(from: frozenEnd - start, of: unit)
        let context = [before, current.unit.frozenText].filter { !$0.isEmpty }.joined(separator: " ")
        let started = ContinuousClock.now
        guard let line = await host.clean(raw, frozenEnd, context, current.unit.frozen.map(\.text))(nil) else { return nil }
        log("live2.chunk.rest", owner, ["words": end - frozenEnd, "landed": line.status == .cleaned, "ms": Self.milliseconds(since: started)])
        guard line.status == .cleaned else { return nil }
        return LiveSegment.joined([current.unit.frozenText, line.text])
    }

    // MARK: Long pause

    /// Starts the long-pause timer again, measured from now (words heard, an endpoint): `LiveChunking.longPause` later a pass
    /// cleans any new final words.
    func restartLongPause() {
        cancelLongPause()
        guard let owner = host.current()?.owner else { return }
        longPauseTimer = Task { [weak self, clock, longPause] in
            do { try await clock.sleep(for: longPause) } catch { return }
            guard let self, !Task.isCancelled, self.host.current()?.owner == owner else { return }
            self.longPauseTimer = nil
            self.onWords(longPause: true)
        }
    }

    func cancelLongPause() { longPauseTimer?.cancel(); longPauseTimer = nil }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let parts = start.duration(to: .now).components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}

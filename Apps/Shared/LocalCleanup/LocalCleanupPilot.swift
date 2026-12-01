#if DEBUG && canImport(llama)
// Opt-in Debug pilot (scripts/dev/local-llama.md): "Local (pilot)", a third dictation cleanup engine beside Haiku and Sonnet,
// shared by the iPhone and Mac apps (their own start-up: `LocalPilot+iOS.swift`, `LocalPilot+Mac.swift`).
import Foundation
import LegatoAgent
import LegatoAppServices
import Synchronization

/// The pilot's settings, beside the cleanup model (`LocalCleanupHost.defaults`: the App Group on the iPhone, the Mac
/// app's standard defaults): `dictation.cleanupModel == "local"` selects it (a build without the pilot reads that value as
/// the default, Haiku) and `dictation.localCleanupQuant` picks the base.
enum LocalPilotSetting {
    static let engineValue = "local"
    static let quantKey = "dictation.localCleanupQuant"
    private static var defaults: UserDefaults { LocalCleanupHost.defaults }
    static var isSelected: Bool { defaults.string(forKey: DictationSendSetting.cleanupModelKey) == engineValue }
    static var quant: LocalCleanupQuant {
        defaults.string(forKey: quantKey).flatMap(LocalCleanupQuant.init(rawValue:)) ?? .default
    }
    /// Experiment switches (bridge `local-cleanup-config`): threads and flash attention apply at load; prompt-lookup
    /// draft lengths per call. Defaults are the phone measurements of 2026-11-29: 4 threads match 6 at less heat; prompt
    /// lookup saves whole takes about 1.5 s on Q6_K but costs lines 60–250 ms. Every call is a line-sized section now, so
    /// `draft` applies only to the engine bench's take prompts (`local-cleanup-bench`).
    static let threadsKey = "dictation.localCleanup.threads", flashKey = "dictation.localCleanup.flashAttention"
    static let draftKey = "dictation.localCleanup.draft", lineDraftKey = "dictation.localCleanup.lineDraft"
    static var threads: Int32 { Int32(defaults.object(forKey: threadsKey) as? Int ?? 4) }
    /// -1 auto (llama.cpp decides; phase 1 ran this way), 0 off, 1 on.
    static var flashAttention: Int { defaults.object(forKey: flashKey) as? Int ?? -1 }
    /// Draft tokens for take prompts (`draft`) and for line prompts (`lineDraft`).
    static var draft: Int { defaults.object(forKey: draftKey) as? Int ?? 4 }
    static var lineDraft: Int { defaults.object(forKey: lineDraftKey) as? Int ?? 0 }
    static let ubatchKey = "dictation.localCleanup.ubatch"
    static var ubatch: Int { defaults.object(forKey: ubatchKey) as? Int ?? 512 }
    /// Sections carry the continuous context (`DictationSections.Context`): 1 on (the default), 0 off (as trained).
    static let contextKey = "dictation.localCleanup.context"
    static var context: Bool { (defaults.object(forKey: contextKey) as? Int ?? 1) != 0 }
    /// How long a call waits for the model to load before it gives up (the load is not counted in a section's timeout).
    static let loadWait: Duration = .seconds(30)
    /// Layers on Metal: none on the iPhone (a background app cannot use the GPU), all on the Mac.
    static let gpuLayersKey = "dictation.localCleanup.gpuLayers"
    #if os(iOS)
    static let defaultGPULayers: Int32 = 0
    #else
    static let defaultGPULayers: Int32 = 999
    #endif
    static var gpuLayers: Int32 { Int32(defaults.object(forKey: gpuLayersKey) as? Int ?? Int(defaultGPULayers)) }
    static var loadConfig: LocalCleanupLoadConfig {
        .init(quant: quant, threads: threads, flashAttention: flashAttention, ubatch: ubatch, gpuLayers: gpuLayers)
    }
    static func decodeConfig(take: Bool) -> LocalCleanupDecodeConfig { .init(draft: take ? draft : lineDraft) }
    /// The compact system text lines and takes share (no personalization layer): the cached prefix.
    static let system: String = (try? DictationCleanupPrompt.take(.init(takeID: "warm", text: "warm"), context: .init(vocabulary: []),
                                                                  variant: .compact).system) ?? ""
}

/// Keeps the local model loaded while it can be needed: it loads when the engine is selected or dictation warms up (and on
/// demand), and unloads on memory pressure, when deselected, and once idle. The iPhone also loads when the microphone arms,
/// keeps it while armed and unloads 15 s after the microphone is released or the app goes to the background unarmed
/// (`LocalPilot+iOS.swift`); the Mac has no armed microphone and unloads 5 minutes after the last use (`LocalPilot+Mac.swift`).
/// Loading runs on the engine's own queue, never the main thread.
@MainActor final class LocalPilot {
    static let shared = LocalPilot()
    private let engine = LocalCleanupLlama.shared
    /// The host's armed microphone (the iPhone's); while true the model stays loaded.
    var isArmed: @MainActor () -> Bool = { false }
    private var loading: (config: LocalCleanupLoadConfig, task: Task<LocalCleanupLoadReport?, any Error>)?
    private var idleUnload: Task<Void, Never>?
    var started = false
    /// The router the dictation pipeline cleans with (set when the pipeline is built), for the bridge's run command.
    private(set) var router: LocalPilotCleaner?
    /// How long an unused model stays loaded, and whether each call restarts that wait (the Mac: no armed microphone keeps
    /// it).
    var idleGrace: Duration = .seconds(15)
    var idleRestartsOnUse = false

    func makeRouter(remote: any SentenceCleaning,
                    personalization: @escaping @Sendable (String) async -> CleanupPersonalization) -> any SentenceCleaning {
        let router = LocalPilotCleaner(remote: remote, personalization: personalization)
        self.router = router
        return router
    }

    func armingChanged() {
        if isArmed() {
            idleUnload?.cancel(); idleUnload = nil
            if LocalPilotSetting.isSelected { preload(reason: "armed") }
        } else {
            scheduleIdleUnloadIfUnarmed()
        }
    }

    /// The cleanup model or base changed in Settings (or through the bridge).
    func settingsChanged() {
        if LocalPilotSetting.isSelected { preload(reason: "selected") } else { unload(reason: "deselected") }
    }

    func preload(reason: String) {
        _ = loadTask(reason: reason)
    }

    private func loadTask(reason: String) -> Task<LocalCleanupLoadReport?, any Error> {
        let config = LocalPilotSetting.loadConfig
        if let loading, loading.config == config { return loading.task }
        idleUnload?.cancel(); idleUnload = nil
        let engine = self.engine
        engine.want(config)
        let task = Task.detached(priority: .userInitiated) { try await engine.load(config, system: LocalPilotSetting.system) }
        loading = (config, task)
        Task { @MainActor in
            let result = await task.result
            if self.loading?.task == task { self.loading = nil }
            switch result {
            case .success(let report?):
                var event = report.fields
                event["reason"] = reason
                event.merge(ProcessMemory.snapshot()) { a, _ in a }
                LocalPilotLog.record("load", event)
            case .success(nil): break
            case .failure(let error):
                LocalPilotLog.record("loadFailed", ["reason": reason, "config": config.label, "error": String(describing: error)]
                    .merging(ProcessMemory.snapshot()) { a, _ in a })
            }
            self.scheduleIdleUnloadIfUnarmed()
        }
        return task
    }

    /// Waits until the selected base is loaded; returns at once when the caller's task is cancelled (the load goes on).
    nonisolated func ensureLoaded() async throws {
        let task = await loadTask(reason: "request")
        _ = try await awaitCancellable { try await task.value }
    }

    func unload(reason: String) {
        idleUnload?.cancel(); idleUnload = nil
        let busy = loading != nil || engine.loadedQuant != nil
        loading = nil
        engine.unloadNow()
        if busy { LocalPilotLog.record("unload", ["reason": reason]) }
    }

    func scheduleIdleUnloadIfUnarmed() {
        guard !isArmed(), idleUnload == nil, loading != nil || engine.loadedQuant != nil else { return }
        let grace = idleGrace
        idleUnload = Task { @MainActor in
            do { try await Task.sleep(for: grace) } catch { return }
            self.idleUnload = nil
            guard !self.isArmed() else { return }
            self.unload(reason: "unarmed")
        }
    }

    /// A cleanup call ran: where the idle wait restarts on use (the Mac), it starts over.
    func used() {
        guard idleRestartsOnUse, let pending = idleUnload else { return }
        pending.cancel()
        idleUnload = nil
        scheduleIdleUnloadIfUnarmed()
    }

    var state: [String: Any] {
        ["selected": LocalPilotSetting.isSelected, "config": LocalPilotSetting.loadConfig.label, "draft": LocalPilotSetting.draft,
         "lineDraft": LocalPilotSetting.lineDraft, "flow": "sections", "context": LocalPilotSetting.context,
         "loaded": engine.loadedConfig?.label ?? "none", "loading": loading?.config.label ?? "none",
         "armed": isArmed(), "idleUnloadPending": idleUnload != nil, "events": LocalPilotLog.recent(12)]
            .merging(ProcessMemory.snapshot()) { a, _ in a }
    }
}

/// Numbers only (never text): `local-cleanup-calls.jsonl` in `LocalCleanupHost.callLogDirectory` (the App Group's
/// `Library/Caches/` on the iPhone), plus the last 256 in memory.
enum LocalPilotLog {
    private static let queue = DispatchQueue(label: "de.gruenwald.legato.local-cleanup.log", qos: .utility)
    /// The last 256 rows and how many were ever recorded (the ring drops the oldest).
    private static let lines = Mutex<(rows: [Data], total: Int)>(([], 0))
    static var url: URL? { LocalCleanupHost.callLogDirectory?.appending(path: "local-cleanup-calls.jsonl") }
    /// Rows recorded so far: a position for `rows(after:)`.
    static var count: Int { lines.withLock { $0.total } }
    static func recent(_ count: Int) -> [Any] {
        lines.withLock { Array($0.rows.suffix(count)) }.compactMap { try? JSONSerialization.jsonObject(with: $0) }
    }
    /// The rows recorded after position `index` that are still held (the bridge's run command reads its own calls).
    static func rows(after index: Int) -> [[String: Any]] {
        lines.withLock { Array($0.rows.suffix(max(0, min($0.rows.count, $0.total - index)))) }
            .compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    static func record(_ event: String, _ fields: [String: Any]) {
        var row = fields
        row["event"] = event
        row["t"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        lines.withLock { lines in
            lines.rows.append(data)
            lines.total += 1
            if lines.rows.count > 256 { lines.rows.removeFirst(lines.rows.count - 256) }
        }
        guard let url else { return }
        queue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(data + Data("\n".utf8)); try? handle.close()
            } else {
                try? (data + Data("\n".utf8)).write(to: url)
            }
        }
    }
}

/// The dictation pipeline's cleaner: Claude (`remote`) or, with "Local (pilot)" selected, the local model for dictated
/// lines, units and takes. The local model was trained on standalone lines of at most 25 words with the compact line
/// prompt, so whatever reaches it is cut into sections (`DictationSections`: whole sentences, up to about 25 words) and
/// each section is cleaned with that prompt and the continuous context Claude's request carries, kept short
/// (`DictationSections.Context`: the last two sentences before it, chunk passes' frozen sentences included, and about 200
/// characters before it; `LocalPilotSetting.context` off: none, as trained). No recent takes; vocabulary terms stay.
/// Sections run in order, each within its own line-sized timeout; nothing limits the whole (`boundsItself`), so any length
/// is cleaned. A section that fails, times out, is rejected by the line guard or repeats its context stands as its raw
/// words. A take streams each section as it lands. A staged send's spoken instructions and the composer's copyedit stay on
/// Claude.
struct LocalPilotCleaner: SentenceCleaning {
    let remote: any SentenceCleaning
    let personalization: @Sendable (String) async -> CleanupPersonalization
    /// Vocabulary terms a local prompt carries at most (prefill time grows with every term).
    static let maxTerms = 40

    private static func local(_ input: SentenceCleanupInput) -> Bool {
        LocalPilotSetting.isSelected && input.dictation != nil && input.dictation?.instructions == nil
    }

    func boundsItself(_ input: SentenceCleanupInput) -> Bool { Self.local(input) || remote.boundsItself(input) }
    func boundsItself(_ input: DictationTakeInput) -> Bool { LocalPilotSetting.isSelected || remote.boundsItself(input) }

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        Self.local(input) ? try await cleanLocally(input) : try await remote.clean(input)
    }
    func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        Self.local(input) ? try await cleanLocally(input) : try await remote.clean(input, preview: preview)
    }
    func cleanLine(_ input: SentenceCleanupInput, progress: @escaping SentenceCleanupProgress) async throws -> ValidatedSentence {
        if Self.local(input) { return try await cleanLocally(input, progress: progress) }
        return try await remote.cleanLine(input, progress: progress)
    }
    func warmDictation(_ style: DictationCleanupStyle) async {
        if LocalPilotSetting.isSelected { await LocalPilot.shared.preload(reason: "warm") } else { await remote.warmDictation(style) }
    }
    func warmDictationTake() async {
        if LocalPilotSetting.isSelected { await LocalPilot.shared.preload(reason: "warm") } else { await remote.warmDictationTake() }
    }
    func cleanTake(_ input: DictationTakeInput) async throws -> String {
        LocalPilotSetting.isSelected ? try await takeLocally(input, onDelta: nil) : try await remote.cleanTake(input)
    }
    func cleanTakeStream(_ input: DictationTakeInput) -> AsyncThrowingStream<String, any Error> {
        guard LocalPilotSetting.isSelected else { return remote.cleanTakeStream(input) }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await takeLocally(input) { continuation.yield($0) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Every section stood as its raw words (`reasons`: why, per section); a caller with a fallback of its own uses it.
    struct SectionsFailed: Error, CustomStringConvertible {
        var reasons: [String]
        var description: String { "sections(\(reasons.joined(separator: ",")))" }
    }

    private func terms(_ text: String, warming: Bool, fallback: [String]) async -> [String] {
        let selected = await DictationCleanupPrompt.personalization(text: text, vocabulary: fallback, warming: warming, using: personalization)
        return Array(selected.vocabulary.prefix(Self.maxTerms))
    }

    /// A unit or line (any length): its sections cleaned in order and joined. Throws only when no section was cleaned, so
    /// the pipeline's raw fallback and its reason apply as before.
    private func cleanLocally(_ input: SentenceCleanupInput, progress: SentenceCleanupProgress? = nil) async throws -> ValidatedSentence {
        guard !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SentenceCleanupError.invalidInput }
        let context = input.dictation.flatMap { LocalPilotSetting.context ? DictationSections.Context(previous: $0.previousLines, before: $0.textBeforeCursor) : nil }
        let preview = Mutex((joiner: DictationSections.Joiner(), sourceWords: 0))
        let landed: (@Sendable (DictationSections.Piece) async -> Void)? = if let progress {
            { piece in
                let update = preview.withLock { state in
                    _ = state.joiner.append(piece)
                    state.sourceWords += piece.section.text.split(whereSeparator: \.isWhitespace).count
                    return SentenceCleanupPreview(state.joiner.text, sourceWords: state.sourceWords)
                }
                await progress(update)
            }
        } else { nil }
        let (pieces, timings) = try await sectioned(input.text, warming: input.sentenceID == "warm", vocabulary: input.vocabulary,
                                                    context: context, kind: "line", turn: input.sequence, landed: landed)
        guard pieces.contains(where: { $0.fallback == nil }) else { throw SectionsFailed(reasons: pieces.compactMap(\.fallback)) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: DictationSections.join(pieces),
                     metrics: Self.metrics(timings))
    }

    /// A take (any length): each section is streamed (`onDelta`) as soon as it lands, cleaned or raw, so the text
    /// appears in speaking order without waiting for the whole take.
    private func takeLocally(_ input: DictationTakeInput, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        guard !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SentenceCleanupError.invalidInput }
        let joiner = Mutex(DictationSections.Joiner())
        let context = LocalPilotSetting.context ? DictationSections.Context(before: input.textBeforeCursor) : nil
        let (pieces, _) = try await sectioned(input.text, warming: input.takeID == "warm", vocabulary: input.vocabulary, context: context,
                                              kind: "take", turn: Int.max / 2) { piece in
            let delta = joiner.withLock { $0.append(piece) }
            if !delta.isEmpty { onDelta?(delta) }
        }
        let tail = joiner.withLock { $0.finish() }
        if !tail.isEmpty { onDelta?(tail) }
        // Streamed raw sections stay: only a take that showed nothing yet can still fall back as a whole.
        if onDelta == nil, !pieces.contains(where: { $0.fallback == nil }) { throw SectionsFailed(reasons: pieces.compactMap(\.fallback)) }
        try Task.checkCancellation()
        return try DictationCleanupValidation.takeText(DictationSections.join(pieces))
    }

    /// `turn`: the order among waiting calls (a line's cleanup sequence; takes after lines).
    private func sectioned(_ text: String, warming: Bool, vocabulary: [String], context: DictationSections.Context?, kind: String,
                           turn: Int, landed: (@Sendable (DictationSections.Piece) async -> Void)?)
        async throws -> ([DictationSections.Piece], [LocalCleanupTiming]) {
        // One call at a time, earliest dictation first: a section's time starts when it runs, not while it queues.
        try await LocalTurns.shared.acquire(turn)
        defer { LocalTurns.shared.release() }
        try Task.checkCancellation()
        let started = Date()
        // The model loads when the microphone arms; a call that finds it loading waits for that (not a section's time).
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await LocalPilot.shared.ensureLoaded() }
            group.addTask { try await Task.sleep(for: LocalPilotSetting.loadWait); throw LocalCleanupFailure.notLoaded }
            defer { group.cancelAll() }
            try await group.next()
        }
        let sections = DictationSections.split(text)
        let timings = Mutex<[LocalCleanupTiming]>([])
        // The system text leads (the engine's cached prefix). The user message keeps the shared sorted-key layout the adapter
        // was trained on (previous lines first); its context and terms change from section to section, so no longer prefix
        // could be reused.
        await LocalPilot.shared.used()
        let pieces = await DictationSections.clean(sections, context: context, clean: { _, section, context in
            let terms = await terms(section, warming: warming, fallback: vocabulary)
            let line = DictationSections.lineInput(section, vocabulary: terms, context: context)
            let prompt = try DictationCleanupPrompt.line(line, context: .init(vocabulary: terms), variant: .compact).textReply(.compact)
            let (output, timing) = try await Self.generate(prompt, kind: kind, characters: section.count)
            if let timing { timings.withLock { $0.append(timing) } }
            return try DictationCleanupValidation.lineText(output, for: line, wholeDraft: false)
        }, landed: { piece in
            LocalPilotLog.record("section", ["kind": kind, "index": piece.index, "count": sections.count,
                                             "words": piece.section.text.split(whereSeparator: \.isWhitespace).count,
                                             "status": piece.fallback ?? "cleaned", "ms": piece.milliseconds,
                                             "sinceStartMs": Date().timeIntervalSince(started) * 1000])
            await landed?(piece)
        })
        await LocalPilot.shared.used()
        return (pieces, timings.withLock { $0 })
    }

    /// Recent section results by prompt: the same section with the same terms is the same greedy reply, so a tap after a
    /// speculative pass (or a take after its units) reuses what is already cleaned. Nil timing: from memory.
    private static let memo = Mutex<[(key: String, text: String)]>([])
    private static let memoSize = 64

    private static func generate(_ prompt: DictationCleanupPrompt, kind: String, characters: Int) async throws -> (String, LocalCleanupTiming?) {
        let key = (LocalCleanupLlama.shared.loadedConfig?.label ?? "") + "\n" + prompt.user
        if let hit = memo.withLock({ $0.last { $0.key == key }?.text }) {
            LocalPilotLog.record("memo", ["kind": kind, "characters": characters])
            return (hit, nil)
        }
        let started = Date()
        do {
            let result = try await LocalCleanupLlama.shared.generate(system: prompt.system, user: prompt.user,
                                                                     maxTokens: DictationTakeLimits.maxTokens(characters: characters),
                                                                     options: LocalPilotSetting.decodeConfig(take: false))
            var row = result.timing.fields
            row["kind"] = kind; row["characters"] = characters; row["callMs"] = Date().timeIntervalSince(started) * 1000
            LocalPilotLog.record("call", row)
            memo.withLock { memo in
                memo.append((key, result.text))
                if memo.count > memoSize { memo.removeFirst(memo.count - memoSize) }
            }
            return (result.text, result.timing)
        } catch {
            LocalPilotLog.record("callFailed", ["kind": kind, "characters": characters, "error": String(describing: error),
                                                "callMs": Date().timeIntervalSince(started) * 1000])
            throw error
        }
    }

    private static func metrics(_ timings: [LocalCleanupTiming]) -> CleanupMetrics? {
        guard let first = timings.first else { return nil }
        return .init(model: "local-\(first.quant)", firstTextMs: Int(first.firstTokenMs), totalMs: Int(timings.reduce(0) { $0 + $1.totalMs }),
                     inputTokens: timings.reduce(0) { $0 + $1.promptTokens }, outputTokens: timings.reduce(0) { $0 + $1.decodeTokens },
                     cacheReadTokens: timings.reduce(0) { $0 + $1.cachedTokens })
    }
}

/// Local cleanup calls take turns on the single engine: one at a time, the waiting call with the smallest turn next (the
/// live pipeline sends up to four units at once; the earliest must be cleaned first), ties in arrival order.
final class LocalTurns: Sendable {
    static let shared = LocalTurns()
    private struct Waiter { let turn: Int, order: Int, id: UUID; let continuation: CheckedContinuation<Void, any Error> }
    private struct State { var busy = false; var order = 0; var waiters: [Waiter] = [] }
    private let state = Mutex(State())

    func acquire(_ turn: Int) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let now: Bool = state.withLock { state in
                    if !state.busy { state.busy = true; return true }
                    state.order += 1
                    state.waiters.append(Waiter(turn: turn, order: state.order, id: id, continuation: continuation))
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        let next = state.withLock { state -> Waiter? in
            guard let index = state.waiters.indices.min(by: { (state.waiters[$0].turn, state.waiters[$0].order) < (state.waiters[$1].turn, state.waiters[$1].order) })
            else { state.busy = false; return nil }
            return state.waiters.remove(at: index)
        }
        next?.continuation.resume()
    }
}
#endif

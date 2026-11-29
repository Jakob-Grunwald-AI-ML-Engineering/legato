#if DEBUG && canImport(llama)
// dev/phone-local-cleanup only (never merged): "Local (pilot)", a third dictation cleanup engine beside Haiku and Sonnet.
import Foundation
import LegatoAgent
import LegatoAppServices
import Observation
import Synchronization
import UIKit

/// The pilot's settings, in the App Group beside the cleanup model: `dictation.cleanupModel == "local"` selects it (a
/// build without the pilot reads that value as the default, Haiku) and `dictation.localCleanupQuant` picks the base.
enum LocalPilotSetting {
    static let engineValue = "local"
    static let quantKey = "dictation.localCleanupQuant"
    static var isSelected: Bool { AppGroup.defaults.string(forKey: DictationSendSetting.cleanupModelKey) == engineValue }
    static var quant: LocalCleanupQuant {
        AppGroup.defaults.string(forKey: quantKey).flatMap(LocalCleanupQuant.init(rawValue:)) ?? .default
    }
    /// Experiment switches (bridge `local-cleanup-config`): threads and flash attention apply at load; prompt-lookup
    /// draft lengths and the next-line pre-warm per call. Defaults are the phone measurements of 2026-11-29: 4 threads
    /// match 6 at less heat; prompt lookup saves takes about 1.5 s on Q6_K but costs lines 60–250 ms, so it drafts for
    /// takes only; the pre-warm saves lines about 150 ms of prefill.
    static let threadsKey = "dictation.localCleanup.threads", flashKey = "dictation.localCleanup.flashAttention"
    static let draftKey = "dictation.localCleanup.draft", lineDraftKey = "dictation.localCleanup.lineDraft"
    static let prewarmKey = "dictation.localCleanup.prewarm"
    static var threads: Int32 { Int32(AppGroup.defaults.object(forKey: threadsKey) as? Int ?? 4) }
    /// -1 auto (llama.cpp decides; phase 1 ran this way), 0 off, 1 on.
    static var flashAttention: Int { AppGroup.defaults.object(forKey: flashKey) as? Int ?? -1 }
    /// Draft tokens for takes (`draft`) and for lines (`lineDraft`).
    static var draft: Int { AppGroup.defaults.object(forKey: draftKey) as? Int ?? 4 }
    static var lineDraft: Int { AppGroup.defaults.object(forKey: lineDraftKey) as? Int ?? 0 }
    static var prewarm: Bool { AppGroup.defaults.object(forKey: prewarmKey) as? Bool ?? true }
    static let ubatchKey = "dictation.localCleanup.ubatch"
    static var ubatch: Int { AppGroup.defaults.object(forKey: ubatchKey) as? Int ?? 512 }
    /// Seconds a whole take may take with Local selected (bridge `taketimeout=S`); 0 keeps the shipping limit
    /// (`DictationTakeLimits.timeout`). The pipeline applies it to every take-length call while Local is selected,
    /// including a staged send's instructions, which still go to Claude.
    static let takeTimeoutKey = "dictation.localCleanup.takeTimeout"
    static var takeTimeoutSeconds: Int { AppGroup.defaults.integer(forKey: takeTimeoutKey) }
    @Sendable static func takeTimeout(characters: Int) -> Duration {
        isSelected && takeTimeoutSeconds > 0 ? .seconds(takeTimeoutSeconds) : DictationTakeLimits.timeout(characters: characters)
    }
    static var loadConfig: LocalCleanupLoadConfig { .init(quant: quant, threads: threads, flashAttention: flashAttention, ubatch: ubatch) }
    static func decodeConfig(take: Bool) -> LocalCleanupDecodeConfig { .init(draft: take ? draft : lineDraft) }
    /// The compact system text lines and takes share (no personalization layer): the cached prefix.
    static let system: String = (try? DictationCleanupPrompt.take(.init(takeID: "warm", text: "warm"), context: .init(vocabulary: []),
                                                                  variant: .compact).system) ?? ""
}

/// Keeps the local model loaded while it can be needed: it loads when the engine is selected or the microphone arms (and
/// on demand), stays while armed, and unloads on a memory warning, when deselected, and 15 s after the microphone is
/// released or the app goes to the background unarmed. Loading runs on the engine's own queue, never the main thread.
@MainActor final class LocalPilot {
    static let shared = LocalPilot()
    private let engine = LocalCleanupLlama.shared
    private weak var microphone: MicrophoneHost?
    private var loading: (config: LocalCleanupLoadConfig, task: Task<LocalCleanupLoadReport?, any Error>)?
    private var idleUnload: Task<Void, Never>?
    private var started = false
    /// The router the dictation pipeline cleans with (set when the pipeline is built), for the bridge's run command.
    private(set) var router: LocalPilotCleaner?
    static let idleGrace: Duration = .seconds(15)

    func makeRouter(remote: any SentenceCleaning,
                    personalization: @escaping @Sendable (String) async -> CleanupPersonalization) -> any SentenceCleaning {
        let router = LocalPilotCleaner(remote: remote, personalization: personalization)
        self.router = router
        return router
    }

    func start(microphone: MicrophoneHost) {
        guard !started else { return }
        started = true
        self.microphone = microphone
        observeArming()
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LocalPilot.shared.unload(reason: "memoryWarning") }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LocalPilot.shared.scheduleIdleUnloadIfUnarmed() }
        }
        if microphone.isArmed, LocalPilotSetting.isSelected { preload(reason: "armed") }
    }

    private func observeArming() {
        guard let microphone else { return }
        withObservationTracking { _ = microphone.isArmed } onChange: {
            Task { @MainActor in
                LocalPilot.shared.armingChanged()
                LocalPilot.shared.observeArming()
            }
        }
    }

    private func armingChanged() {
        guard let microphone else { return }
        if microphone.isArmed {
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
        guard microphone?.isArmed != true, idleUnload == nil, loading != nil || engine.loadedQuant != nil else { return }
        idleUnload = Task { @MainActor in
            do { try await Task.sleep(for: Self.idleGrace) } catch { return }
            self.idleUnload = nil
            guard self.microphone?.isArmed != true else { return }
            self.unload(reason: "unarmed")
        }
    }

    var state: [String: Any] {
        ["selected": LocalPilotSetting.isSelected, "config": LocalPilotSetting.loadConfig.label, "draft": LocalPilotSetting.draft,
         "lineDraft": LocalPilotSetting.lineDraft,
         "prewarm": LocalPilotSetting.prewarm, "takeTimeoutS": LocalPilotSetting.takeTimeoutSeconds,
         "loaded": engine.loadedConfig?.label ?? "none", "loading": loading?.config.label ?? "none",
         "armed": microphone?.isArmed ?? false, "idleUnloadPending": idleUnload != nil, "events": LocalPilotLog.recent(12)]
            .merging(ProcessMemory.snapshot()) { a, _ in a }
    }
}

/// Numbers only (never text): `Library/Caches/local-cleanup-calls.jsonl` in the App Group, plus the last 256 in memory.
enum LocalPilotLog {
    private static let queue = DispatchQueue(label: "de.gruenwald.legato.local-cleanup.log", qos: .utility)
    /// The last 256 rows and how many were ever recorded (the ring drops the oldest).
    private static let lines = Mutex<(rows: [Data], total: Int)>(([], 0))
    static var url: URL? { AppGroup.containerURL?.appending(path: "Library/Caches/local-cleanup-calls.jsonl") }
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
/// lines and takes. The local prompt is the compact variant exactly as trained (line style, vocabulary only, no personal
/// layer). A staged send's spoken instructions and the composer's copyedit stay on Claude. Errors propagate, so the
/// pipeline's timeouts, guards and raw fallback apply unchanged.
struct LocalPilotCleaner: SentenceCleaning {
    let remote: any SentenceCleaning
    let personalization: @Sendable (String) async -> CleanupPersonalization
    /// Vocabulary terms a local prompt carries at most (prefill time grows with every term).
    static let maxTerms = 40

    private static func local(_ input: SentenceCleanupInput) -> Bool {
        LocalPilotSetting.isSelected && input.dictation != nil && input.dictation?.instructions == nil && input.writingSettings == nil
    }

    func clean(_ input: SentenceCleanupInput) async throws -> ValidatedSentence {
        Self.local(input) ? try await cleanLocally(input, preview: nil) : try await remote.clean(input)
    }
    func clean(_ input: SentenceCleanupInput, preview: @escaping @Sendable (String) async -> Void) async throws -> ValidatedSentence {
        Self.local(input) ? try await cleanLocally(input, preview: preview) : try await remote.clean(input, preview: preview)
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

    private func terms(_ text: String, warming: Bool, fallback: [String]) async -> [String] {
        let selected = await DictationCleanupPrompt.personalization(text: text, vocabulary: fallback, warming: warming, using: personalization)
        return Array(selected.vocabulary.prefix(Self.maxTerms))
    }

    private func cleanLocally(_ input: SentenceCleanupInput, preview: (@Sendable (String) async -> Void)?) async throws -> ValidatedSentence {
        try Task.checkCancellation()
        let wholeDraft = input.dictation?.style == .send && preview != nil
        try DictationCleanupValidation.checkLine(input, wholeDraft: wholeDraft)
        let vocabulary = await terms(input.text, warming: input.sentenceID == "warm", fallback: input.vocabulary)
        let dictation = input.dictation ?? .init()
        let line = SentenceCleanupInput(sentenceID: input.sentenceID, sequence: input.sequence, text: input.text, vocabulary: vocabulary,
                                        dictation: .init(previousLines: dictation.previousLines, textBeforeCursor: dictation.textBeforeCursor,
                                                         style: .line))
        let prompt = try DictationCleanupPrompt.line(line, context: .init(vocabulary: vocabulary), variant: .compact).textReply(.compact)
        // Previews reach the pipeline in order (the newest when it falls behind), all before the result.
        var continuation: AsyncStream<String>.Continuation?
        var consumer: Task<Void, Never>?
        var onText: (@Sendable (String) -> Void)?
        if let preview {
            let (stream, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            continuation = sink
            consumer = Task { for await text in stream { await preview(text) } }
            onText = { @Sendable text in sink.yield(text) }
        }
        let generated: (String, LocalCleanupTiming)
        do {
            generated = try await generate(prompt, kind: "line", characters: input.text.count, onText: onText)
            continuation?.finish()
            await consumer?.value
        } catch {
            continuation?.finish(); consumer?.cancel()
            throw error
        }
        let text = try DictationCleanupValidation.lineText(generated.0, for: input, wholeDraft: wholeDraft)
        if LocalPilotSetting.prewarm { Self.prewarmNextLine(after: line, cleaned: text) }
        return .init(sentenceID: input.sentenceID, sequence: input.sequence, text: text, metrics: Self.metrics(generated.1))
    }

    /// The next line of this take will carry the last two cleaned lines as `previousLines` (the pipeline's rule), and its
    /// JSON starts with them (sorted keys): put the system text and those lines into the cache while the speaker talks,
    /// so the next call prefills only its own fields. A wrong guess costs nothing but idle time.
    private static func prewarmNextLine(after line: SentenceCleanupInput, cleaned: String) {
        let previous = Array(((line.dictation?.previousLines ?? []) + [cleaned]).filter { !$0.isEmpty }.suffix(2))
        func user(_ id: String) -> String? {
            let next = SentenceCleanupInput(sentenceID: id, sequence: line.sequence + 1, text: "x", vocabulary: [],
                                            dictation: .init(previousLines: previous, style: .line))
            return try? DictationCleanupPrompt.line(next, context: .init(vocabulary: []), variant: .compact).textReply(.compact).user
        }
        guard let a = user("A"), let b = user("B") else { return }
        LocalCleanupLlama.shared.prewarm(system: LocalPilotSetting.system, userA: a, userB: b)
    }

    private func takeLocally(_ input: DictationTakeInput, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        try Task.checkCancellation()
        try DictationCleanupValidation.checkTake(input)
        var take = input
        take.vocabulary = await terms(input.text, warming: input.takeID == "warm", fallback: input.vocabulary)
        let prompt = try DictationCleanupPrompt.take(take, context: .init(vocabulary: take.vocabulary), variant: .compact).textReply(.compact)
        var onText: (@Sendable (String) -> Void)?
        if let onDelta {
            let streamer = TakeStreamer(onDelta: onDelta)
            onText = { @Sendable text in streamer.push(text) }
        }
        let (output, _) = try await generate(prompt, kind: "take", characters: input.text.count, onText: onText)
        return try DictationCleanupValidation.takeText(output)
    }

    private func generate(_ prompt: DictationCleanupPrompt, kind: String, characters: Int,
                          onText: (@Sendable (String) -> Void)?) async throws -> (String, LocalCleanupTiming) {
        let started = Date()
        do {
            try await LocalPilot.shared.ensureLoaded()
            let result = try await LocalCleanupLlama.shared.generate(system: prompt.system, user: prompt.user,
                                                                     maxTokens: DictationTakeLimits.maxTokens(characters: characters),
                                                                     options: LocalPilotSetting.decodeConfig(take: kind == "take"), onText: onText)
            var row = result.timing.fields
            row["kind"] = kind; row["characters"] = characters; row["callMs"] = Date().timeIntervalSince(started) * 1000
            LocalPilotLog.record("call", row)
            return result
        } catch {
            LocalPilotLog.record("callFailed", ["kind": kind, "characters": characters, "error": String(describing: error),
                                                "callMs": Date().timeIntervalSince(started) * 1000])
            throw error
        }
    }

    private static func metrics(_ timing: LocalCleanupTiming) -> CleanupMetrics {
        .init(model: "local-\(timing.quant)", firstTextMs: Int(timing.firstTokenMs), totalMs: Int(timing.totalMs),
              inputTokens: timing.promptTokens, outputTokens: timing.decodeTokens, cacheReadTokens: timing.cachedTokens)
    }
}

/// Turns the engine's growing reply into deltas whose concatenation is the trimmed reply (as Claude's take stream does).
private final class TakeStreamer: @unchecked Sendable {
    private let lock = NSLock()
    private var trimmer = StreamTrimmer()
    private var emitted = 0
    private let onDelta: @Sendable (String) -> Void
    init(onDelta: @escaping @Sendable (String) -> Void) { self.onDelta = onDelta }
    func push(_ text: String) {
        let delta: String = lock.withLock {
            let scalars = text.unicodeScalars
            guard scalars.count > emitted else { return "" }
            var fresh = String.UnicodeScalarView()
            fresh.append(contentsOf: scalars.dropFirst(emitted))
            emitted = scalars.count
            return trimmer.push(String(fresh))
        }
        if !delta.isEmpty { onDelta(delta) }
    }
}
#endif

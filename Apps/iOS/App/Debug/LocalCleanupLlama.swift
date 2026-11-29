#if DEBUG && canImport(llama)
// dev/phone-local-cleanup only (never merged): the pilot cleanup model through llama.cpp b12843 on the CPU only.
import Accelerate
import Foundation
import llama
import Synchronization

/// What a load fixes: the base, the thread count and flash attention (a change reloads).
struct LocalCleanupLoadConfig: Equatable, Sendable {
    var quant: LocalCleanupQuant
    var threads: Int32
    var flashAttention: Int
    /// Prefill batch size: the compute buffer grows with it (about 560 MB at 512).
    var ubatch: Int
    var label: String { "\(quant.label) t\(threads) fa\(flashAttention < 0 ? "auto" : flashAttention == 1 ? "on" : "off") ub\(ubatch)" }
}

/// Per-call decoding options (no reload).
struct LocalCleanupDecodeConfig: Sendable {
    /// Prompt lookup: drafts up to `draft` tokens copied from the prompt after the longest matching n-gram (3…1) and
    /// verifies them in one batch; the result is the greedy one. 0 is plain greedy.
    var draft = 0
}

/// llama.cpp with the CPU as its only device (no Metal, so nothing is submitted to the GPU in the background): the
/// GGUF base (memory-mapped) plus the LoRA adapter at scale 1. One serial queue owns the model; the main thread never
/// waits on it. The KV cache keeps the tokens of the last request (or a pre-warmed prefix), and the next one reuses
/// their longest common prefix, so the 440-token system prompt is prefilled once per load.
final class LocalCleanupLlama: @unchecked Sendable {
    static let shared = LocalCleanupLlama()
    static let contextSize = 4096
    /// The most tokens one verify batch decodes with logits: the draft is at most this minus one.
    static let maxOutputs = 16

    private let queue = DispatchQueue(label: "de.gruenwald.legato.local-cleanup.llama", qos: .userInitiated)
    // Touched only on `queue`.
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var vocab: OpaquePointer?
    private var devices: UnsafeMutablePointer<ggml_backend_dev_t?>?
    private var cached: [llama_token] = []
    /// llama.cpp's own log (warnings and up, no prompt text) in the app's `Library/Caches/llama.log`.
    nonisolated(unsafe) private static var logFile: UnsafeMutablePointer<FILE>?
    private static let backend: Void = {
        llama_backend_init()
        logFile = fopen(URL.cachesDirectory.appending(path: "llama.log").path, "a")
        llama_log_set({ level, text, _ in
            guard let text, let file = LocalCleanupLlama.logFile, level.rawValue >= GGML_LOG_LEVEL_INFO.rawValue else { return }
            fputs(text, file); fflush(file)
        }, nil)
    }()

    private let loaded = Mutex<LocalCleanupLoadConfig?>(nil)
    /// The base in memory now (nil while unloaded).
    var loadedConfig: LocalCleanupLoadConfig? { loaded.withLock { $0 } }
    var loadedQuant: LocalCleanupQuant? { loadedConfig?.quant }
    /// The configuration the app wants: a queued load of another one (or after `unloadNow`) is skipped, whatever order
    /// the requests reach the queue in.
    private let wanted = Mutex<LocalCleanupLoadConfig?>(nil)
    /// Generations waiting for the queue: a pre-warm gives way to them.
    private let waiting = Atomic(0)

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    /// Call before `load`, synchronously from the requester, so a later `unloadNow` wins.
    func want(_ config: LocalCleanupLoadConfig) { wanted.withLock { $0 = config } }

    /// Loads `config` (dropping another first) and prefills `system`'s prompt prefix. Already loaded returns nil.
    func load(_ config: LocalCleanupLoadConfig, system: String) async throws -> LocalCleanupLoadReport? {
        try await run { [self] in
            if loadedConfig == config, context != nil { return nil }
            guard wanted.withLock({ $0 }) == config else { throw CancellationError() }
            freeAll()
            let base = LocalCleanupFiles.gguf(config.quant), lora = LocalCleanupFiles.lora
            guard LocalCleanupFiles.exists(base), LocalCleanupFiles.exists(lora) else {
                throw LocalCleanupFailure.missingFiles("gguf/\(config.quant.fileName) or gguf/lora.gguf")
            }
            _ = Self.backend
            var report = LocalCleanupLoadReport(quant: config.label)
            let started = Date()
            var modelParams = llama_model_default_params()
            modelParams.n_gpu_layers = 0
            let devices = UnsafeMutablePointer<ggml_backend_dev_t?>.allocate(capacity: 2)
            devices[0] = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU)
            devices[1] = nil
            self.devices = devices
            modelParams.devices = devices
            guard let model = llama_model_load_from_file(base.path, modelParams) else {
                freeAll()
                throw LocalCleanupFailure.engine("llama_model_load_from_file failed")
            }
            self.model = model
            report.loadMs = Date().timeIntervalSince(started) * 1000
            let adapterStarted = Date()
            guard let adapter = llama_adapter_lora_init(model, lora.path) else {
                freeAll()
                throw LocalCleanupFailure.engine("llama_adapter_lora_init failed")
            }
            var contextParams = llama_context_default_params()
            contextParams.n_ctx = UInt32(Self.contextSize)
            contextParams.n_batch = UInt32(config.ubatch)
            contextParams.n_ubatch = UInt32(config.ubatch)
            // Logits for a verify batch (the pending token and a prompt-lookup draft); 1 MB each (262k vocabulary).
            contextParams.n_outputs_max = UInt32(Self.maxOutputs)
            contextParams.n_outputs_max_per_seq = UInt32(Self.maxOutputs)
            contextParams.n_threads = config.threads
            contextParams.n_threads_batch = config.threads
            contextParams.offload_kqv = false
            contextParams.op_offload = false
            contextParams.flash_attn_type = llama_flash_attn_type(rawValue: Int32(config.flashAttention))
            // Gemma 4 attends to a 512-token window in most layers; a full-size window cache can be cut back anywhere.
            contextParams.swa_full = true
            guard let context = llama_init_from_model(model, contextParams) else {
                freeAll()
                throw LocalCleanupFailure.engine("llama_init_from_model failed")
            }
            self.context = context
            var adapters: [OpaquePointer?] = [adapter]
            var scales: [Float] = [1]
            let set = adapters.withUnsafeMutableBufferPointer { a in
                scales.withUnsafeMutableBufferPointer { s in llama_set_adapters_lora(context, a.baseAddress, 1, s.baseAddress) }
            }
            guard set == 0 else {
                freeAll()
                throw LocalCleanupFailure.engine("llama_set_adapters_lora \(set)")
            }
            report.adapterMs = Date().timeIntervalSince(adapterStarted) * 1000
            vocab = llama_model_get_vocab(model)
            cached = []
            let prefixStarted = Date()
            let prefix = sharedPrefix(GemmaChat.render(system: system, user: "A"), GemmaChat.render(system: system, user: "B"))
            try decode(prefix, cancel: nil)
            report.prefixTokens = prefix.count
            report.prefixMs = Date().timeIntervalSince(prefixStarted) * 1000
            loaded.withLock { $0 = config }
            return report
        }
    }

    /// Drops the model once the queue gets to it (after a running generation); returns at once.
    func unloadNow() {
        wanted.withLock { $0 = nil }
        queue.async { [self] in freeAll() }
    }

    private func freeAll() {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }  // frees its adapters too
        context = nil; model = nil; vocab = nil; cached = []
        devices?.deallocate(); devices = nil
        loaded.withLock { $0 = nil }
    }

    private func tokenize(_ text: String) -> [llama_token] {
        let utf8 = Array(text.utf8CString)
        var tokens = [llama_token](repeating: 0, count: utf8.count + 8)
        let count = llama_tokenize(vocab, utf8, Int32(utf8.count - 1), &tokens, Int32(tokens.count), false, true)
        return count >= 0 ? Array(tokens.prefix(Int(count))) : []
    }

    /// The tokens two renders share: what every request that differs only after that point can reuse.
    private func sharedPrefix(_ a: String, _ b: String) -> [llama_token] {
        let a = tokenize(a), b = tokenize(b)
        return Array(a.prefix(zip(a, b).prefix { $0 == $1 }.count))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        if count < 0 {
            buffer = [CChar](repeating: 0, count: Int(-count))
            count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        }
        return buffer.prefix(Int(max(0, count))).map { UInt8(bitPattern: $0) }
    }

    /// Appends `tokens` to the KV cache in batches of `chunk`; `cached` always says what the cache holds.
    /// `yieldTo` stops early (without error) when it returns true between chunks.
    private func decode(_ tokens: [llama_token], cancel: LocalCleanupCancel?, chunk: Int = 512, yieldTo: (() -> Bool)? = nil) throws {
        guard let context else { throw LocalCleanupFailure.notLoaded }
        var start = 0
        while start < tokens.count {
            if cancel?.isCancelled == true { throw CancellationError() }
            if yieldTo?() == true { return }
            let end = min(tokens.count, start + chunk)
            var part = Array(tokens[start..<end])
            let result = part.withUnsafeMutableBufferPointer { llama_decode(context, llama_batch_get_one($0.baseAddress, Int32($0.count))) }
            guard result == 0 else { reset(); throw LocalCleanupFailure.engine("llama_decode \(result)") }
            cached += part
            start = end
        }
    }

    private func reset() {
        if let context { llama_memory_clear(llama_get_memory(context), true) }
        cached = []
    }

    /// Cuts the cache back to its first `keep` tokens.
    private func truncate(to keep: Int) {
        guard keep < cached.count, let context else { return }
        if llama_memory_seq_rm(llama_get_memory(context), 0, llama_pos(keep), -1) {
            cached = Array(cached.prefix(keep))
        } else {
            reset()
        }
    }

    private func argmax(_ logits: UnsafeMutablePointer<Float>, vocabulary: Int) -> llama_token {
        var value: Float = 0
        var index: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &value, &index, vDSP_Length(vocabulary))
        return llama_token(index)
    }

    /// Decodes `tokens` at the cache's end with logits for every one; returns each position's greedy next token.
    private func verify(_ tokens: [llama_token], vocabulary: Int) throws -> [llama_token] {
        guard let context else { throw LocalCleanupFailure.notLoaded }
        var batch = llama_batch_init(Int32(tokens.count), 0, 1)
        defer { llama_batch_free(batch) }
        let base = cached.count
        for (i, token) in tokens.enumerated() {
            batch.token[i] = token
            batch.pos[i] = llama_pos(base + i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = 0
            batch.logits[i] = 1
        }
        batch.n_tokens = Int32(tokens.count)
        let result = llama_decode(context, batch)
        guard result == 0 else { reset(); throw LocalCleanupFailure.engine("llama_decode \(result)") }
        cached += tokens
        return try (0..<tokens.count).map { i in
            guard let logits = llama_get_logits_ith(context, Int32(i)) else { throw LocalCleanupFailure.engine("no logits") }
            return argmax(logits, vocabulary: vocabulary)
        }
    }

    /// The continuation of the latest place in `corpus` where the last 3 (else 2, else 1) tokens of `context` occur.
    private static func lookup(_ corpus: [llama_token], context: [llama_token], limit: Int) -> [llama_token] {
        guard limit > 0 else { return [] }
        for n in stride(from: min(3, context.count), through: 1, by: -1) {
            let key = Array(context.suffix(n))
            var start = corpus.count - n - 1
            while start >= 0 {
                if corpus[start] == key[0], Array(corpus[start..<(start + n)]) == key {
                    let from = start + n
                    return Array(corpus[from..<min(corpus.count, from + limit)])
                }
                start -= 1
            }
        }
        return []
    }

    private static func stops(_ token: llama_token, vocab: OpaquePointer?) -> Bool {
        GemmaChat.stops.contains(token) || llama_vocab_is_eog(vocab, token)
    }

    /// Greedy reply to one system + user pair. `onText` gets the whole reply so far whenever it is valid UTF-8.
    /// Returns at once when the calling task is cancelled; the engine stops at its next token.
    func generate(system: String, user: String, maxTokens: Int, options: LocalCleanupDecodeConfig = .init(),
                  onText: (@Sendable (String) -> Void)? = nil) async throws -> (text: String, timing: LocalCleanupTiming) {
        let cancel = LocalCleanupCancel()
        let enqueued = Date()
        waiting.add(1, ordering: .relaxed)
        return try await awaitCancellable(onCancel: { cancel.cancel() }) { [self] in
            try await run { [self] in
                waiting.subtract(1, ordering: .relaxed)
                return try generateOnQueue(system: system, user: user, maxTokens: maxTokens, options: options, cancel: cancel,
                                           enqueued: enqueued, onText: onText)
            }
        }
    }

    /// Extends the cache to the prefix two renders share (the next request's predictable start, such as the system text
    /// and the previous lines), in small batches that give way as soon as a generation is waiting.
    func prewarm(system: String, userA: String, userB: String) {
        queue.async { [self] in
            guard context != nil, waiting.load(ordering: .relaxed) == 0 else { return }
            let started = Date()
            let prefix = sharedPrefix(GemmaChat.render(system: system, user: userA), GemmaChat.render(system: system, user: userB))
            let keep = zip(cached, prefix).prefix { $0 == $1 }.count
            guard keep < prefix.count else { return }
            truncate(to: keep)
            let before = cached.count
            try? decode(Array(prefix[cached.count...]), cancel: nil, chunk: 32) { self.waiting.load(ordering: .relaxed) > 0 }
            LocalPilotLog.record("prewarm", ["tokens": cached.count - before, "kept": keep, "target": prefix.count,
                                             "ms": Date().timeIntervalSince(started) * 1000])
        }
    }

    private func generateOnQueue(system: String, user: String, maxTokens: Int, options: LocalCleanupDecodeConfig,
                                 cancel: LocalCleanupCancel, enqueued: Date,
                                 onText: (@Sendable (String) -> Void)?) throws -> (text: String, timing: LocalCleanupTiming) {
        if cancel.isCancelled { throw CancellationError() }
        guard let context, let model, let config = loadedConfig else { throw LocalCleanupFailure.notLoaded }
        let started = Date()
        let cpuStart = ProcessCPU.seconds()
        let vocabulary = Int(llama_vocab_n_tokens(llama_model_get_vocab(model)))
        let ids = tokenize(GemmaChat.render(system: system, user: user))
        guard !ids.isEmpty, ids.count + 16 < Self.contextSize else { throw LocalCleanupFailure.promptTooLong(ids.count) }
        // Reuse what the cache already holds of this prompt; at least the last token is decoded again for its logits.
        let keep = min(zip(cached, ids).prefix { $0 == $1 }.count, ids.count - 1)
        truncate(to: keep)
        let reused = cached.count
        try decode(Array(ids[cached.count...]), cancel: cancel)
        guard let logits = llama_get_logits_ith(context, -1) else { throw LocalCleanupFailure.engine("no logits") }
        var next = argmax(logits, vocabulary: vocabulary)
        let prefillMs = Date().timeIntervalSince(started) * 1000
        let decodeStarted = Date()
        var out: [llama_token] = []
        var bytes: [UInt8] = []
        var stopped = "max", steps = 0, drafted = 0, accepted = 0
        func emit(_ token: llama_token) {
            out.append(token)
            bytes += piece(token)
        }
        while true {
            if cancel.isCancelled {
                LocalPilotLog.record("cancelled", ["promptTokens": ids.count, "cachedTokens": reused, "prefillMs": prefillMs,
                    "decodeTokens": out.count, "decodeMs": Date().timeIntervalSince(decodeStarted) * 1000, "waitMs": started.timeIntervalSince(enqueued) * 1000,
                    "cores": (ProcessCPU.seconds() - cpuStart) / max(Date().timeIntervalSince(started), 0.001)])
                throw CancellationError()
            }
            if Self.stops(next, vocab: vocab) { stopped = "eos"; break }
            if out.count >= maxTokens { break }
            if cached.count + 2 >= Self.contextSize { stopped = "context"; break }
            steps += 1
            let room = min(options.draft, Self.maxOutputs - 1, maxTokens - out.count - 1, Self.contextSize - cached.count - 2)
            let draft = options.draft > 0 ? Self.lookup(ids, context: Array(out.suffix(2)) + [next], limit: room) : []
            if draft.isEmpty {
                emit(next)
                try decode([next], cancel: cancel)
                guard let logits = llama_get_logits_ith(context, -1) else { throw LocalCleanupFailure.engine("no logits") }
                next = argmax(logits, vocabulary: vocabulary)
            } else {
                // One batch: the pending token and the draft. Each draft token stands while it is what greedy decoding
                // would have produced after the tokens before it.
                let base = cached.count
                let predictions = try verify([next] + draft, vocabulary: vocabulary)
                emit(next)
                drafted += draft.count
                var matched = 0
                while matched < draft.count, predictions[matched] == draft[matched], !Self.stops(draft[matched], vocab: vocab) {
                    emit(draft[matched])
                    matched += 1
                }
                accepted += matched
                next = predictions[matched]
                truncate(to: base + 1 + matched)
            }
            if let onText, let text = String(validating: bytes, as: UTF8.self) { onText(text) }
        }
        let decodeMs = Date().timeIntervalSince(decodeStarted) * 1000
        let timing = LocalCleanupTiming(
            quant: config.label, promptTokens: ids.count, cachedTokens: reused, waitMs: started.timeIntervalSince(enqueued) * 1000,
            prefillMs: prefillMs, firstTokenMs: started.timeIntervalSince(enqueued) * 1000 + prefillMs, decodeTokens: out.count,
            decodeMs: decodeMs, totalMs: Date().timeIntervalSince(enqueued) * 1000, stopped: stopped, tokenHash: GemmaChat.fnv(ids),
            steps: steps, drafted: drafted, accepted: accepted,
            cores: (ProcessCPU.seconds() - cpuStart) / max(Date().timeIntervalSince(started), 0.001))
        return (String(decoding: bytes, as: UTF8.self), timing)
    }
}
#endif

#if DEBUG
// dev/phone-local-cleanup only (never merged): the pilot cleanup model through llama.cpp b12843 on the CPU only.
import Accelerate
import Foundation
import llama
import Synchronization
import Tokenizers

/// llama.cpp with the CPU as its only device (no Metal, so nothing is submitted to the GPU in the background): the
/// GGUF base (memory-mapped) plus the LoRA adapter at scale 1 (its alpha/rank is in the GGUF). Prompts are rendered and
/// tokenized by the same swift-transformers template as the MLX engine; the static system prefix stays in the KV cache
/// and each call drops everything after it.
final class LocalCleanupLlama: LocalCleanupEngine, @unchecked Sendable {
    static let shared = LocalCleanupLlama()
    let name = "llama"

    private let queue = DispatchQueue(label: "de.gruenwald.legato.local-cleanup.llama", qos: .userInitiated)
    // Touched only on `queue`.
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var adapter: OpaquePointer?
    private var tokenizer: (any Tokenizers.Tokenizer)?
    private var prefix: (system: String, ids: [Int])?
    private var devices: UnsafeMutablePointer<ggml_backend_dev_t?>?

    var usePrefixCache = true
    /// Threads for prompt and generation; set before `load`.
    var threads: Int32 = 2
    private let loaded = Mutex(false)
    var isLoaded: Bool { loaded.withLock { $0 } }

    func load(system: String?) async throws -> LocalCleanupLoadReport {
        guard LocalCleanupFiles.exists(LocalCleanupFiles.gguf), LocalCleanupFiles.exists(LocalCleanupFiles.ggufLora) else {
            throw LocalCleanupFailure.missingFiles("gguf/model.gguf or gguf/lora.gguf")
        }
        let tokenizer = try await LocalCleanupTemplate.tokenizer()
        let threads = self.threads
        return try await LocalCleanupTemplate.run(on: queue) { [self] in
            llama_backend_init()
            let started = Date()
            var modelParams = llama_model_default_params()
            modelParams.n_gpu_layers = 0
            let devices = UnsafeMutablePointer<ggml_backend_dev_t?>.allocate(capacity: 2)
            devices[0] = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU)
            devices[1] = nil
            self.devices = devices
            modelParams.devices = devices
            guard let model = llama_model_load_from_file(LocalCleanupFiles.gguf.path, modelParams) else {
                throw LocalCleanupFailure.engine("llama_model_load_from_file failed")
            }
            let loadMs = Date().timeIntervalSince(started) * 1000
            let adapterStarted = Date()
            guard let adapter = llama_adapter_lora_init(model, LocalCleanupFiles.ggufLora.path) else {
                llama_model_free(model)
                throw LocalCleanupFailure.engine("llama_adapter_lora_init failed")
            }
            var contextParams = llama_context_default_params()
            contextParams.n_ctx = 4096
            contextParams.n_batch = 512
            contextParams.n_ubatch = 512
            contextParams.n_threads = threads
            contextParams.n_threads_batch = threads
            contextParams.offload_kqv = false
            contextParams.op_offload = false
            // Gemma 4 attends to a 512-token window in most layers; a full-size window cache can be cut back to the prefix.
            contextParams.swa_full = true
            guard let context = llama_init_from_model(model, contextParams) else {
                llama_model_free(model)
                throw LocalCleanupFailure.engine("llama_init_from_model failed")
            }
            var adapters: [OpaquePointer?] = [adapter]
            var scales: [Float] = [1]
            let set = adapters.withUnsafeMutableBufferPointer { a in
                scales.withUnsafeMutableBufferPointer { s in llama_set_adapters_lora(context, a.baseAddress, 1, s.baseAddress) }
            }
            guard set == 0 else { throw LocalCleanupFailure.engine("llama_set_adapters_lora \(set)") }
            let adapterMs = Date().timeIntervalSince(adapterStarted) * 1000
            self.model = model
            self.adapter = adapter
            self.context = context
            self.tokenizer = tokenizer
            self.prefix = nil
            loaded.withLock { $0 = true }
            var report = LocalCleanupLoadReport(loadMs: loadMs, adapterMs: adapterMs,
                                                notes: "llama.cpp b12843 CPU only, \(threads) threads, mmap")
            if let system, usePrefixCache {
                let prefixStarted = Date()
                report.prefixTokens = try buildPrefix(system: system)
                report.prefixMs = Date().timeIntervalSince(prefixStarted) * 1000
            }
            return report
        }
    }

    func unload() async {
        _ = try? await LocalCleanupTemplate.run(on: queue) { [self] in
            if let context { llama_free(context) }
            if let model { llama_model_free(model) }  // frees its adapters too
            context = nil; model = nil; adapter = nil; tokenizer = nil; prefix = nil
            devices?.deallocate(); devices = nil
            loaded.withLock { $0 = false }
        }
    }

    private func decode(_ tokens: [Int]) throws {
        guard let context else { throw LocalCleanupFailure.notLoaded }
        var start = 0
        while start < tokens.count {
            let end = min(tokens.count, start + 512)
            var chunk = tokens[start..<end].map { llama_token($0) }
            let result = chunk.withUnsafeMutableBufferPointer { llama_decode(context, llama_batch_get_one($0.baseAddress, Int32($0.count))) }
            guard result == 0 else { throw LocalCleanupFailure.engine("llama_decode \(result)") }
            start = end
        }
    }

    private func buildPrefix(system: String) throws -> Int {
        guard let context, let tokenizer else { throw LocalCleanupFailure.notLoaded }
        llama_memory_clear(llama_get_memory(context), true)
        let ids = try LocalCleanupTemplate.prefix(tokenizer, system: system)
        try decode(ids)
        prefix = (system, ids)
        return ids.count
    }

    private func argmax(_ context: OpaquePointer, vocabulary: Int) -> Int {
        guard let logits = llama_get_logits_ith(context, -1) else { return 1 }
        var value: Float = 0
        var index: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &value, &index, vDSP_Length(vocabulary))
        return Int(index)
    }

    func generate(system: String, user: String, maxTokens: Int) async throws -> (text: String, timing: LocalCleanupTiming) {
        try await LocalCleanupTemplate.run(on: queue) { [self] in
            guard let context, let model, let tokenizer else { throw LocalCleanupFailure.notLoaded }
            let vocabulary = Int(llama_vocab_n_tokens(llama_model_get_vocab(model)))
            let cpuStart = LocalCleanupTemplate.cpuTime()
            let started = Date()
            let ids = try LocalCleanupTemplate.ids(tokenizer, system: system, user: user)
            let templateMs = Date().timeIntervalSince(started) * 1000
            let prefillStarted = Date()
            let memory = llama_get_memory(context)
            var cached = 0
            if usePrefixCache {
                if prefix?.system != system { _ = try buildPrefix(system: system) }
                if let prefix, ids.starts(with: prefix.ids), ids.count > prefix.ids.count,
                   llama_memory_seq_rm(memory, 0, llama_pos(prefix.ids.count), -1) {
                    cached = prefix.ids.count
                } else {
                    llama_memory_clear(memory, true)
                    self.prefix = nil
                }
            } else {
                llama_memory_clear(memory, true)
            }
            try decode(Array(ids[cached...]))
            var next = argmax(context, vocabulary: vocabulary)
            let prefillMs = Date().timeIntervalSince(prefillStarted) * 1000
            let decodeStarted = Date()
            var out: [Int] = []
            var stopped = "max"
            while out.count < maxTokens {
                if LocalCleanupTemplate.stops.contains(next) { stopped = "eos"; break }
                out.append(next)
                try decode([next])
                next = argmax(context, vocabulary: vocabulary)
            }
            let decodeMs = Date().timeIntervalSince(decodeStarted) * 1000
            let text = tokenizer.decode(tokens: out, skipSpecialTokens: true)
            let timing = LocalCleanupTiming(
                promptTokens: ids.count, cachedTokens: cached, templateMs: templateMs, prefillMs: prefillMs, decodeTokens: out.count,
                decodeMs: decodeMs, totalMs: Date().timeIntervalSince(started) * 1000,
                cpuMs: (LocalCleanupTemplate.cpuTime() - cpuStart) * 1000, stopped: stopped, tokenHash: LocalCleanupTemplate.fnv(ids))
            return (text, timing)
        }
    }
}
#endif

#if DEBUG
// dev/phone-local-cleanup only (never merged): the pilot LoRA cleanup model (Gemma 4 E2B + the unfused n1000 adapter)
// on the phone's CPU, through MLX (`LocalCleanupModel`) or llama.cpp (`LocalCleanupLlama`). The files are copied onto
// the phone by hand (`Library/LocalCleanup/` in the app's data container); nothing here downloads.
import Darwin
import Foundation
import LegatoAgent
import MLX
import MLXLLM
import MLXLMCommon
import Synchronization
import Tokenizers

/// Where the hand-copied files live, in the app's data container: `Library/LocalCleanup/tokenizer` (the
/// mlx-community tokenizer files and chat template both engines read), `model` and `adapter` (MLX weights and LoRA),
/// `gguf/model.gguf` and `gguf/lora.gguf` (llama.cpp), `bench.jsonl` (synthetic fixtures).
enum LocalCleanupFiles {
    static var root: URL { URL.libraryDirectory.appending(path: "LocalCleanup", directoryHint: .isDirectory) }
    static var tokenizer: URL { root.appending(path: "tokenizer", directoryHint: .isDirectory) }
    static var model: URL { root.appending(path: "model", directoryHint: .isDirectory) }
    static var adapter: URL { root.appending(path: "adapter", directoryHint: .isDirectory) }
    /// The GGUF base `LocalCleanupLlama` loads (bench argument; default `model.gguf`).
    nonisolated(unsafe) static var ggufName = "model.gguf"
    static var gguf: URL { root.appending(path: "gguf/\(ggufName)") }
    static var ggufLora: URL { root.appending(path: "gguf/lora.gguf") }
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

/// One generation's numbers (never text; the caller logs the synthetic fixtures' output itself).
struct LocalCleanupTiming: Sendable {
    var promptTokens: Int
    var cachedTokens: Int
    var templateMs: Double
    var prefillMs: Double
    var decodeTokens: Int
    var decodeMs: Double
    var totalMs: Double
    var cpuMs: Double
    var stopped: String
    var tokenHash: String
}

struct LocalCleanupLoadReport: Sendable {
    var loadMs = 0.0, adapterMs = 0.0, castMs = 0.0, prefixMs = 0.0
    var prefixTokens = 0
    var notes = ""
}

enum LocalCleanupFailure: Error, CustomStringConvertible {
    case missingFiles(String), notLoaded, engine(String)
    var description: String {
        switch self {
        case .missingFiles(let what): "missing \(what) in Library/LocalCleanup"
        case .notLoaded: "not loaded"
        case .engine(let message): message
        }
    }
}

/// A local cleanup runtime: greedy generation of the reply to one system + user message pair, on the CPU.
protocol LocalCleanupEngine: AnyObject, Sendable {
    var name: String { get }
    var isLoaded: Bool { get }
    var usePrefixCache: Bool { get set }
    func load(system: String?) async throws -> LocalCleanupLoadReport
    func unload() async
    func generate(system: String, user: String, maxTokens: Int) async throws -> (text: String, timing: LocalCleanupTiming)
}

/// The chat template both engines render: the mlx-community Gemma 4 template the adapter was trained with, thinking off.
enum LocalCleanupTemplate {
    static func tokenizer() async throws -> any Tokenizers.Tokenizer {
        guard LocalCleanupFiles.exists(LocalCleanupFiles.tokenizer.appending(path: "tokenizer.json")) else {
            throw LocalCleanupFailure.missingFiles("tokenizer/")
        }
        return try await AutoTokenizer.from(modelFolder: LocalCleanupFiles.tokenizer)
    }
    static func ids(_ tokenizer: any Tokenizers.Tokenizer, system: String, user: String) throws -> [Int] {
        try tokenizer.applyChatTemplate(messages: [["role": "system", "content": system], ["role": "user", "content": user]],
                                        tools: nil, additionalContext: ["enable_thinking": false])
    }
    /// The token prefix any two requests with this system text share (the cacheable part).
    static func prefix(_ tokenizer: any Tokenizers.Tokenizer, system: String) throws -> [Int] {
        let a = try ids(tokenizer, system: system, user: "A"), b = try ids(tokenizer, system: system, user: "B")
        return Array(a.prefix(zip(a, b).prefix { $0 == $1 }.count))
    }
    /// Gemma 4's end tokens: `<eos>`, `<turn|>` and `<|tool_response>`.
    static let stops: Set<Int> = [1, 106, 50]
    /// The prompt's token IDs hashed (FNV-1a over the decimal IDs joined by commas), to compare with Python's template.
    static func fnv(_ ids: [Int]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in ids.map(String.init).joined(separator: ",").utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    /// User plus system CPU time of the process, in seconds.
    static func cpuTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
    /// Runs `body` on `queue` (never the cooperative pool: a generation blocks its thread for seconds).
    static func run<T: Sendable>(on queue: DispatchQueue, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// MLX on the CPU: one serial thread does all MLX work, with the CPU as MLX's default device and compile off (iOS has
/// no JIT for fused CPU kernels), on a float32 copy of the bfloat16 quantization scales and biases.
final class LocalCleanupModel: LocalCleanupEngine, @unchecked Sendable {
    static let shared = LocalCleanupModel()
    let name = "mlx"

    private let queue = DispatchQueue(label: "de.gruenwald.legato.local-cleanup.mlx", qos: .userInitiated)
    // Touched only on `queue`.
    private var context: ModelContext?
    private var tokenizer: (any Tokenizers.Tokenizer)?
    private var prefix: (system: String, ids: [Int], cache: [any KVCache])?
    private static let cpu = Device(.cpu)
    nonisolated(unsafe) private static var prepared = false

    var usePrefixCache = true
    private let loaded = Mutex(false)
    var isLoaded: Bool { loaded.withLock { $0 } }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await LocalCleanupTemplate.run(on: queue) {
            try Device.withDefaultDevice(Self.cpu) { try MLX.withError { try body() } }
        }
    }

    /// Process-wide MLX setup before the first MLX array: CPU as the global default, compile off, a small buffer cache.
    private static func prepareMLX() {
        guard !prepared else { return }
        prepared = true
        Device.setDefault(device: Device(.cpu))
        MLX.compile(enable: false)
        Memory.cacheLimit = 64 << 20
    }

    func load(system: String?) async throws -> LocalCleanupLoadReport {
        guard LocalCleanupFiles.exists(LocalCleanupFiles.model.appending(path: "model.safetensors")),
              LocalCleanupFiles.exists(LocalCleanupFiles.adapter.appending(path: "adapters.safetensors")) else {
            throw LocalCleanupFailure.missingFiles("model/ or adapter/")
        }
        let tokenizer = try await LocalCleanupTemplate.tokenizer()
        return try await onQueue { [self] in
            Self.prepareMLX()
            let started = Date()
            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var outcome: Result<ModelContext, any Error>?
            Task.detached {
                do {
                    let context = try await Device.withDefaultDevice(Self.cpu) {
                        try await LLMModelFactory.shared.load(from: LocalCleanupFiles.model, using: LocalTokenizerLoader())
                    }
                    outcome = .success(context)
                } catch { outcome = .failure(error) }
                semaphore.signal()
            }
            semaphore.wait()
            let context = try outcome!.get()
            eval(context.model)
            let loadMs = Date().timeIntervalSince(started) * 1000

            let adapterStarted = Date()
            let lora = try LoRAContainer.from(directory: LocalCleanupFiles.adapter)
            try lora.load(into: context.model)
            eval(context.model)
            let adapterMs = Date().timeIntervalSince(adapterStarted) * 1000

            // MLX's CPU quantized matmul has no SIMD path for bfloat16 scales and biases: cast them to float32 once.
            let castStarted = Date()
            let cast = context.model.parameters().mapValues { $0.dtype == .bfloat16 ? $0.asType(.float32) : $0 }
            context.model.update(parameters: cast)
            eval(context.model)
            let castMs = Date().timeIntervalSince(castStarted) * 1000

            self.context = context
            self.tokenizer = tokenizer
            self.prefix = nil
            loaded.withLock { $0 = true }
            var report = LocalCleanupLoadReport(loadMs: loadMs, adapterMs: adapterMs, castMs: castMs,
                                                notes: "MLX CPU, compile off, bf16 scales cast to f32")
            if let system, usePrefixCache {
                let prefixStarted = Date()
                report.prefixTokens = try buildPrefix(system: system, context: context, tokenizer: tokenizer)
                report.prefixMs = Date().timeIntervalSince(prefixStarted) * 1000
            }
            return report
        }
    }

    func unload() async {
        _ = try? await onQueue { [self] in
            context = nil
            tokenizer = nil
            prefix = nil
            loaded.withLock { $0 = false }
            Memory.clearCache()
        }
    }

    private func buildPrefix(system: String, context: ModelContext, tokenizer: any Tokenizers.Tokenizer) throws -> Int {
        let ids = try LocalCleanupTemplate.prefix(tokenizer, system: system)
        let cache = try context.model.newCache(parameters: nil)
        try prefill(ids, cache: cache, model: context.model)
        prefix = (system, ids, cache)
        return ids.count
    }

    private func prefill(_ ids: [Int], cache: [any KVCache], model: any LanguageModel) throws {
        var start = 0
        while start < ids.count {
            let end = min(ids.count, start + 256)
            _ = model(MLXArray(ids[start..<end].map(Int32.init))[.newAxis], cache: cache)
            eval(cache)
            start = end
        }
    }

    func generate(system: String, user: String, maxTokens: Int) async throws -> (text: String, timing: LocalCleanupTiming) {
        try await onQueue { [self] in
            guard let context, let tokenizer else { throw LocalCleanupFailure.notLoaded }
            let cpuStart = LocalCleanupTemplate.cpuTime()
            let started = Date()
            let ids = try LocalCleanupTemplate.ids(tokenizer, system: system, user: user)
            let templateMs = Date().timeIntervalSince(started) * 1000
            let prefillStarted = Date()
            if usePrefixCache, prefix?.system != system { _ = try buildPrefix(system: system, context: context, tokenizer: tokenizer) }
            var cache: [any KVCache]
            var cached = 0
            if usePrefixCache, let prefix, prefix.system == system, ids.starts(with: prefix.ids), ids.count > prefix.ids.count {
                cache = prefix.cache.map { $0.copy() }
                cached = prefix.ids.count
            } else {
                cache = try context.model.newCache(parameters: nil)
            }
            // Prefill all but the last prompt token, then the last one gives the first output token.
            let rest = Array(ids[cached...])
            try prefill(Array(rest.dropLast()), cache: cache, model: context.model)
            var logits = context.model(MLXArray([Int32(rest.last!)])[.newAxis], cache: cache)
            var next = argMax(logits[0, -1], axis: -1).item(Int.self)
            let prefillMs = Date().timeIntervalSince(prefillStarted) * 1000
            let decodeStarted = Date()
            var out: [Int] = []
            var stopped = "max"
            while out.count < maxTokens {
                if LocalCleanupTemplate.stops.contains(next) { stopped = "eos"; break }
                out.append(next)
                logits = context.model(MLXArray([Int32(next)])[.newAxis], cache: cache)
                next = argMax(logits[0, -1], axis: -1).item(Int.self)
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

/// The process's jetsam-accounted memory.
enum ProcessMemory {
    static func snapshot() -> [String: Any] {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return ["error": Int(result)] }
        let mib = { (bytes: UInt64) in Double(bytes) / 1_048_576 }
        return ["footprintMiB": mib(info.phys_footprint), "peakMiB": mib(UInt64(max(0, info.ledger_phys_footprint_peak))),
                "availableMiB": mib(UInt64(os_proc_available_memory())),
                "limitMiB": mib(info.phys_footprint + UInt64(os_proc_available_memory()))]
    }
}

/// swift-transformers' tokenizer behind MLX's protocol (what the MLXHuggingFace macro would generate).
struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        LocalTokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

struct LocalTokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
        try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
#endif

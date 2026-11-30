#if DEBUG && canImport(llama)
// Opt-in Debug pilot (scripts/dev/local-llama.md): the pilot LoRA cleanup model (Gemma 4 E2B GGUF + the n1000 adapter)
// through llama.cpp, shared by the iPhone (CPU) and the Mac (Metal) apps. The files are put in place by hand
// (`LocalCleanupHost.filesRoot`); nothing here downloads.
import Darwin
import Foundation
import Synchronization

/// What differs per app: where the settings, the model files and the logs live. Everything else is shared.
enum LocalCleanupHost {
    #if os(iOS)
    /// The App Group, beside the cleanup model setting the keyboard reads too.
    static var defaults: UserDefaults { AppGroup.defaults }
    /// `Library/LocalCleanup/` in the app's data container.
    static var filesRoot: URL { URL.libraryDirectory.appending(path: "LocalCleanup", directoryHint: .isDirectory) }
    /// llama.cpp's own log: the app's `Library/Caches/`.
    static var engineLogDirectory: URL { URL.cachesDirectory }
    /// The call log: `Library/Caches/` in the App Group.
    static var callLogDirectory: URL? { AppGroup.containerURL?.appending(path: "Library/Caches", directoryHint: .isDirectory) }
    #else
    /// The Mac app's standard defaults, where `DictationSendSetting` keeps the cleanup model.
    static var defaults: UserDefaults { .standard }
    /// `~/Library/Application Support/Legato/LocalCleanup/`, beside the app's other data. `LEGATO_LOCAL_CLEANUP_ROOT` moves
    /// the files and the logs elsewhere (a headless harness that must not touch the app's data).
    static var filesRoot: URL {
        override ?? URL.applicationSupportDirectory.appending(path: "Legato/LocalCleanup", directoryHint: .isDirectory)
    }
    /// `~/Library/Caches/Legato/` (the app is not sandboxed: the bare caches directory is shared by every app).
    static var engineLogDirectory: URL {
        override?.appending(path: "logs", directoryHint: .isDirectory)
            ?? URL.cachesDirectory.appending(path: "Legato", directoryHint: .isDirectory)
    }
    private static var override: URL? {
        ProcessInfo.processInfo.environment["LEGATO_LOCAL_CLEANUP_ROOT"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0, directoryHint: .isDirectory) : nil }
    }
    static var callLogDirectory: URL? { engineLogDirectory }
    #endif
}

/// The two GGUF bases to switch between (Settings → Dictation, below the cleanup model).
enum LocalCleanupQuant: String, CaseIterable, Sendable {
    case q6k, q5km
    /// iPhone (CPU): Q6_K keeps the adapter's quality gain best but its takes run past the take timeout; Q5_K_M stays
    /// within about 1.5 points of it (Mac term recall) at about 200 MB less and faster takes. Q4_K_M and Q4_0 were quicker
    /// still but lost 4–5 points on takes. Mac (Metal): Q6_K, as fast as Q5_K_M per section and 1.2 points more term recall
    /// for about 280 MB more resident memory (docs/research/local-cleanup.md).
    #if os(iOS)
    static let `default` = LocalCleanupQuant.q5km
    #else
    static let `default` = LocalCleanupQuant.q6k
    #endif
    var fileName: String {
        switch self { case .q6k: "model-q6k.gguf"; case .q5km: "model-q5km.gguf" }
    }
    var label: String {
        switch self { case .q6k: "Q6_K"; case .q5km: "Q5_K_M" }
    }
}

/// Where the hand-copied files live (`LocalCleanupHost.filesRoot`): `gguf/` holds the bases and `lora.gguf`. Nothing else
/// is kept there.
enum LocalCleanupFiles {
    static var root: URL { LocalCleanupHost.filesRoot }
    static func gguf(_ quant: LocalCleanupQuant) -> URL { root.appending(path: "gguf/\(quant.fileName)") }
    static var lora: URL { root.appending(path: "gguf/lora.gguf") }
    /// Paths relative to `root` that are kept: the bases and the adapter. `local-cleanup-files prune` deletes everything else
    /// (older bases, earlier experiments' files).
    static var kept: Set<String> { Set(LocalCleanupQuant.allCases.map { "gguf/\($0.fileName)" } + ["gguf/lora.gguf"]) }
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

/// One generation's numbers (never text).
struct LocalCleanupTiming: Sendable {
    var quant: String
    var promptTokens: Int
    var cachedTokens: Int
    var waitMs: Double
    var prefillMs: Double
    var firstTokenMs: Double
    var decodeTokens: Int
    var decodeMs: Double
    var totalMs: Double
    var stopped: String
    var tokenHash: String
    /// Decode steps (model calls after the prefill) and, with prompt lookup, draft tokens offered and kept.
    var steps = 0, drafted = 0, accepted = 0
    /// Process CPU time over wall time during the call: about 6 when all six threads run, less when the system holds them back.
    var cores = 0.0

    var fields: [String: Any] {
        ["quant": quant, "promptTokens": promptTokens, "cachedTokens": cachedTokens, "waitMs": waitMs, "prefillMs": prefillMs,
         "firstTokenMs": firstTokenMs, "decodeTokens": decodeTokens, "decodeMs": decodeMs, "totalMs": totalMs,
         "decodeTokPerS": Double(decodeTokens) / max(decodeMs, 1) * 1000, "stopped": stopped, "tokenHash": tokenHash,
         "steps": steps, "drafted": drafted, "accepted": accepted, "cores": cores]
    }
}

struct LocalCleanupLoadReport: Sendable {
    var quant: String
    var loadMs = 0.0, adapterMs = 0.0, prefixMs = 0.0
    var prefixTokens = 0
    var fields: [String: Any] {
        ["quant": quant, "loadMs": loadMs, "adapterMs": adapterMs, "prefixMs": prefixMs, "prefixTokens": prefixTokens]
    }
}

enum LocalCleanupFailure: Error, CustomStringConvertible {
    case missingFiles(String), notLoaded, promptTooLong(Int), engine(String)
    var description: String {
        switch self {
        case .missingFiles(let what): "missing \(what) in \(LocalCleanupFiles.root.lastPathComponent)"
        case .notLoaded: "not loaded"
        case .promptTooLong(let tokens): "prompt of \(tokens) tokens does not fit"
        case .engine(let message): message
        }
    }
}

/// Gemma 4's chat template (the mlx-community template the adapter was trained with), system + user, thinking off:
/// the Jinja template trims both messages. Tokenized by llama.cpp with special tokens parsed, this gives the same IDs as
/// the Hugging Face tokenizer (checked on the eval fixtures and edge cases).
enum GemmaChat {
    static func render(system: String, user: String) -> String {
        "<bos><|turn>system\n\(system.trimmingCharacters(in: .whitespacesAndNewlines))<turn|>\n<|turn>user\n"
            + "\(user.trimmingCharacters(in: .whitespacesAndNewlines))<turn|>\n<|turn>model\n"
    }
    /// Gemma 4's end tokens: `<eos>`, `<turn|>` and `<|tool_response>`.
    static let stops: Set<Int32> = [1, 106, 50]
    /// The prompt's token IDs hashed (FNV-1a over the decimal IDs joined by commas), comparable with phase 1's bench.
    static func fnv(_ ids: [Int32]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in ids.map(String.init).joined(separator: ",").utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}

/// Waits for `body` (run detached) but returns as soon as the waiting task is cancelled, so a timed-out cleanup call
/// never holds its caller's task group while the engine is still busy. `onCancel` also runs (it stops the engine's work).
func awaitCancellable<T: Sendable>(onCancel: @escaping @Sendable () -> Void = {},
                                   _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = ResumeOnce<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            once.install(continuation)
            Task.detached(priority: .userInitiated) {
                do { once.resume(.success(try await body())) } catch { once.resume(.failure(error)) }
            }
        }
    } onCancel: {
        onCancel()
        once.resume(.failure(CancellationError()))
    }
}

final class ResumeOnce<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, any Error>?
        var early: Result<T, any Error>?
        var done = false
    }
    private let state = Mutex(State())
    func install(_ continuation: CheckedContinuation<T, any Error>) {
        let early: Result<T, any Error>? = state.withLock { state in
            if let early = state.early { state.done = true; return early }
            state.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }
    func resume(_ result: Result<T, any Error>) {
        let continuation: CheckedContinuation<T, any Error>? = state.withLock { state in
            guard !state.done else { return nil }
            guard let continuation = state.continuation else {
                if state.early == nil { state.early = result }
                return nil
            }
            state.done = true
            state.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}

/// Set when the caller gave up; the engine checks it between tokens and before each prefill chunk.
final class LocalCleanupCancel: Sendable {
    private let flag = Atomic(false)
    var isCancelled: Bool { flag.load(ordering: .relaxed) }
    func cancel() { flag.store(true, ordering: .relaxed) }
}

/// User plus system CPU time of the whole process, in seconds.
enum ProcessCPU {
    static func seconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

/// The process's footprint (what jetsam counts on the iPhone) and, on the Mac, its resident size.
enum ProcessMemory {
    static func snapshot() -> [String: Any] {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return ["error": Int(result)] }
        let mib = { (bytes: UInt64) in Double(bytes) / 1_048_576 }
        #if os(iOS)
        return ["footprintMiB": mib(info.phys_footprint), "peakMiB": mib(UInt64(max(0, info.ledger_phys_footprint_peak))),
                "availableMiB": mib(UInt64(os_proc_available_memory()))]
        #else
        return ["footprintMiB": mib(info.phys_footprint), "peakMiB": mib(UInt64(max(0, info.ledger_phys_footprint_peak))),
                "residentMiB": mib(info.resident_size)]
        #endif
    }
}
#endif

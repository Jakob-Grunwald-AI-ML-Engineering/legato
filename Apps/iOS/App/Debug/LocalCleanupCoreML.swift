#if DEBUG && canImport(llama)
// Spike (ane-gemma4), for the dev/phone-local-cleanup composition only (never merged): the same Gemma 4 E2B + n1000
// cleanup model as the llama.cpp pilot, fused and converted to Core ML, on the Neural Engine (engine:
// Gemma4CoreMLEngine.swift, registered beside `LocalCleanupBench` in DebugBridge.swift).
//
// Files (copied by hand, nothing downloads): the bundle from spikes/ane-gemma4/tools/build_bundle.py in
// `Library/LocalCleanup/coreml/<variant>/` of the app's data container. Tokenization uses llama.cpp's vocabulary of the
// pilot's GGUF (`vocab_only`, no weights), which gives the Hugging Face token IDs (checked by the pilot).
//
// Bridge commands (results in the App Group's Library/Caches/ane-cleanup-bench.jsonl, numbers and fixture outputs only):
// - `ane-cleanup-load [variant] [T] [ane|cpu|gpu|all]` (the last: chunk_3's units): load (first time: on-device ANE compile) and prefill the system prefix. Run it with
//   Legato in the FOREGROUND. Returns at once; `control.done` follows.
// - `ane-cleanup-bench [label] [limit] [repeat=N] [gap=ms]`: the engine alone over `local-cleanup-fixtures.jsonl` (the pilot's
//   fixtures), each call logged with app state, thermal state and memory. Never loads: a bench without a loaded model
//   fails (cold background loads are out of scope). Returns at once; `control.done` follows.
// - `ane-cleanup-unload`, `ane-cleanup-state`.
import CoreML
import Foundation
import LegatoAgent
import LegatoAppServices
import LegatoCore
import LegatoDevHarness
import llama
import UIKit

final class CoreMLCleanupEngine: @unchecked Sendable {
    static let shared = CoreMLCleanupEngine()
    private let queue = DispatchQueue(label: "ane-cleanup", qos: .userInitiated)
    private let engine = Gemma4CoreMLEngine()
    private var vocabModel: OpaquePointer?
    private var vocab: OpaquePointer?
    private(set) var variant: String?
    private(set) var report: Gemma4CoreMLEngine.LoadReport?

    static func directory(_ variant: String) -> URL { LocalCleanupFiles.root.appending(path: "coreml/\(variant)", directoryHint: .isDirectory) }

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    var isLoaded: Bool { queue.sync { engine.isLoaded } }

    func load(variant: String, prefillT: Int, headUnits: MLComputeUnits?, system: String) async throws -> [String: Any] {
        let directory = Self.directory(variant)
        let loaded = try await run { [self] in
            engine.unload()
            if vocab == nil {
                // Any pilot GGUF carries the same vocabulary; vocab_only reads no weights.
                guard let gguf = LocalCleanupQuant.allCases.map({ LocalCleanupFiles.gguf($0) }).first(where: LocalCleanupFiles.exists) else {
                    throw LocalCleanupFailure.missingFiles("a gguf for the tokenizer")
                }
                var params = llama_model_default_params()
                params.vocab_only = true
                guard let model = llama_model_load_from_file(gguf.path, params) else { throw LocalCleanupFailure.engine("vocab load failed") }
                vocabModel = model
                vocab = llama_model_get_vocab(model)
            }
            var report = try engine.load(directory: directory, units: .cpuAndNeuralEngine, headUnits: headUnits, prefillT: prefillT)
            let prefix = sharedPrefix(GemmaChat.render(system: system, user: "A"), GemmaChat.render(system: system, user: "B"))
            let primed = try engine.prime(prefix: prefix)
            report.prefixTokens = primed.tokens
            report.prefixMs = primed.ms
            self.report = report
            self.variant = variant
            return report
        }
        var fields = loaded.fields
        fields["plannedOps"] = await Gemma4CoreMLEngine.plannedOps(directory: directory)
        return fields
    }

    func unload() {
        queue.async { [self] in engine.unload(); variant = nil; report = nil }
    }

    func generate(system: String, user: String, maxTokens: Int) async throws -> (String, Gemma4CoreMLEngine.Timing) {
        try await run { [self] in
            guard engine.isLoaded, vocab != nil else { throw LocalCleanupFailure.notLoaded }
            let ids = tokenize(GemmaChat.render(system: system, user: user))
            let (tokens, timing) = try engine.generate(ids: ids, maxNewTokens: maxTokens, stops: GemmaChat.stops)
            let bytes = tokens.filter { !GemmaChat.stops.contains($0) }.flatMap(piece)
            return (String(decoding: bytes, as: UTF8.self), timing)
        }
    }

    private func tokenize(_ text: String) -> [Int32] {
        let utf8 = Array(text.utf8CString)
        var tokens = [llama_token](repeating: 0, count: utf8.count + 8)
        let count = llama_tokenize(vocab, utf8, Int32(utf8.count - 1), &tokens, Int32(tokens.count), false, true)
        return count >= 0 ? Array(tokens.prefix(Int(count))) : []
    }

    private func sharedPrefix(_ a: String, _ b: String) -> [Int32] {
        let a = tokenize(a), b = tokenize(b)
        return Array(a.prefix(zip(a, b).prefix { $0 == $1 }.count))
    }

    private func piece(_ token: Int32) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        if count < 0 {
            buffer = [CChar](repeating: 0, count: Int(-count))
            count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        }
        return buffer.prefix(Int(max(0, count))).map { UInt8(bitPattern: $0) }
    }
}

@MainActor enum LocalCleanupCoreML {
    static let defaultVariant = "gemma4-e2b-n1000-lut8u"
    static let log = "ane-cleanup-bench.jsonl"

    static func register(_ harness: DevHarness) {
        harness.register("ane-cleanup-state") { _ in
            var row = context()
            row["loaded"] = CoreMLCleanupEngine.shared.isLoaded
            row["variant"] = CoreMLCleanupEngine.shared.variant ?? "none"
            if let report = CoreMLCleanupEngine.shared.report { row["load"] = report.fields }
            return row
        }
        harness.register("ane-cleanup-unload") { _ in
            CoreMLCleanupEngine.shared.unload()
            return ["unloaded": true]
        }
        harness.register("ane-cleanup-load") { command in
            let variant = command.args.first ?? defaultVariant
            let prefillT = command.args.count >= 2 ? Int(command.args[1]) ?? 8 : 8
            // Third argument: chunk_3's units, `ane` (default, with the CPU), `cpu` or `gpu` (with the CPU).
            let head: MLComputeUnits? = switch command.args.count >= 3 ? command.args[2] : "ane" {
            case "cpu": .cpuOnly
            case "gpu": .cpuAndGPU
            case "all": .all
            default: nil
            }
            return try harness.acceptOperation(command, reserve: {
                guard !harness.pendingOperationCommands.contains("ane-cleanup-load"),
                      !harness.pendingOperationCommands.contains("ane-cleanup-bench") else { throw DebugBridge.Usage.busy }
            }) {
                try await load(variant: variant, prefillT: prefillT, headUnits: head)
            }
        }
        harness.register("ane-cleanup-bench") { command in
            let label = command.args.first ?? "bench"
            let limit = command.args.count >= 2 ? Int(command.args[1]) : nil
            let repeats = command.args.first { $0.hasPrefix("repeat=") }.flatMap { Int($0.dropFirst(7)) } ?? 1
            let gap = command.args.first { $0.hasPrefix("gap=") }.flatMap { Int($0.dropFirst(4)) } ?? 0
            return try harness.acceptOperation(command, reserve: {
                guard !harness.pendingOperationCommands.contains("ane-cleanup-load"),
                      !harness.pendingOperationCommands.contains("ane-cleanup-bench") else { throw DebugBridge.Usage.busy }
            }) {
                try await bench(label: label, limit: limit, repeats: max(1, repeats), gapMs: gap)
            }
        }
    }

    /// The compact system text the fixtures use (vocabulary changes only the user JSON).
    private static func system() throws -> String {
        let input = SentenceCleanupInput(sentenceID: "prefix", sequence: 0, text: "x", vocabulary: [], dictation: .init(style: .line))
        return try DictationCleanupPrompt.line(input, context: .init(vocabulary: []), variant: .compact).textReply(.compact).system
    }

    static func load(variant: String, prefillT: Int, headUnits: MLComputeUnits?) async throws -> [String: Any] {
        var row: [String: Any] = ["event": "load", "variant": variant, "prefillTWanted": prefillT,
                                  "headUnits": headUnits.map { ["cpu", "gpu", "all", "ane"][min(3, $0.rawValue)] } ?? "ane"]
        row.merge(context()) { a, _ in a }
        let started = Date()
        do {
            let fields = try await CoreMLCleanupEngine.shared.load(variant: variant, prefillT: prefillT, headUnits: headUnits, system: try system())
            row.merge(fields) { _, b in b }
            row["wallMs"] = Date().timeIntervalSince(started) * 1000
        } catch {
            row["error"] = String(describing: error)
        }
        row["after"] = context()
        append(row)
        if let error = row["error"] { throw LocalCleanupFailure.engine("\(error)") }
        return row
    }

    static func bench(label: String, limit: Int?, repeats: Int, gapMs: Int = 0) async throws -> [String: Any] {
        guard CoreMLCleanupEngine.shared.isLoaded else { throw LocalCleanupFailure.notLoaded }
        let data = try Data(contentsOf: DebugBridge.root.appending(path: "local-cleanup-fixtures.jsonl"))
        var fixtures = try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode(LocalCleanupBench.Fixture.self, from: Data($0.utf8))
        }
        if let limit { fixtures = Array(fixtures.prefix(limit)) }
        var lines: [Double] = [], takes: [Double] = [], rates: [Double] = [], prefill: [Double] = []
        var states: [String: Int] = [:]
        for round in 0..<repeats {
            for (index, fixture) in fixtures.enumerated() {
                // The speaker's pause before the next call, as `local-cleanup-run gap=ms`.
                if gapMs > 0, round > 0 || index > 0 { try? await Task.sleep(for: .milliseconds(gapMs)) }
                let prompt: DictationCleanupPrompt
                if fixture.mode == "take" {
                    let input = DictationTakeInput(takeID: "ane-\(fixture.name)", text: fixture.input, vocabulary: fixture.vocabulary)
                    prompt = try DictationCleanupPrompt.take(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
                } else {
                    let input = SentenceCleanupInput(sentenceID: "ane-\(fixture.name)", sequence: index, text: fixture.input,
                                                     vocabulary: fixture.vocabulary, dictation: .init(style: .line))
                    prompt = try DictationCleanupPrompt.line(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
                }
                var row: [String: Any] = ["event": "call", "label": label, "round": round, "fixture": fixture.name, "mode": fixture.mode]
                let before = context()
                row["before"] = before
                states[before["appState"] as? String ?? "?", default: 0] += 1
                do {
                    let (text, timing) = try await CoreMLCleanupEngine.shared.generate(
                        system: prompt.system, user: prompt.user, maxTokens: DictationTakeLimits.maxTokens(characters: fixture.input.count))
                    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    row.merge(timing.fields) { _, b in b }
                    row["output"] = cleaned
                    row["guardAccepted"] = fixture.mode == "take" ? DictationTakeGuard.accepts(raw: fixture.input, cleaned: cleaned)
                        : DictationCleanupGuard.accepts(raw: fixture.input, cleaned: cleaned, style: .line)
                    if fixture.mode == "take" { takes.append(timing.totalMs) } else { lines.append(timing.totalMs) }
                    if let rate = timing.decodeTokPerS { rates.append(rate) }
                    prefill.append(timing.prefillMs)
                } catch {
                    row["error"] = String(describing: error)
                }
                row["after"] = context()
                append(row)
            }
        }
        var summary: [String: Any] = ["event": "summary", "label": label, "variant": CoreMLCleanupEngine.shared.variant ?? "none",
                                      "lineMs": stats(lines), "takeMs": stats(takes), "prefillMs": stats(prefill),
                                      "decodeTokPerS": stats(rates), "appStateAtCall": states]
        summary.merge(context()) { a, _ in a }
        append(summary)
        return summary
    }

    private static func stats(_ values: [Double]) -> [String: Any] {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return [:] }
        return ["n": sorted.count, "p50": sorted[(sorted.count - 1) / 2], "max": sorted.last!]
    }

    private static func context() -> [String: Any] {
        let state = switch UIApplication.shared.applicationState { case .active: "active"; case .inactive: "inactive"; case .background: "background"; @unknown default: "unknown" }
        let thermal = switch ProcessInfo.processInfo.thermalState { case .nominal: "nominal"; case .fair: "fair"; case .serious: "serious"; case .critical: "critical"; @unknown default: "unknown" }
        var row: [String: Any] = ["t": ISO8601DateFormatter().string(from: Date()), "appState": state, "thermal": thermal,
                                  "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
                                  "mic": String(describing: AppController.shared.microphone.status)]
        row.merge(ProcessMemory.snapshot()) { a, _ in a }
        return row
    }

    private static func append(_ row: [String: Any]) {
        guard let url = AppGroup.containerURL?.appending(path: "Library/Caches/\(log)"),
              let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data + Data("\n".utf8)); try? handle.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: url)
        }
    }
}
#endif

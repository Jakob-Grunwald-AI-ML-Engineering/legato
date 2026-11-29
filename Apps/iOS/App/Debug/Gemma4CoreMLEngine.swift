// Spike (ane-gemma4): Gemma 4 E2B cleanup on Core ML (stateful 3-chunk bundle from CoreML-LLM's converter, built by
// spikes/ane-gemma4/tools/build_bundle.py). Platform-neutral: Foundation + Core ML only, token IDs in and out, so the
// same file runs in the Mac CLI (spikes/ane-gemma4/mac-cli) and the iOS Debug bench (LocalCleanupCoreML.swift). The iOS
// app compiles it only in the pilot's Debug device builds (dev/phone-local-cleanup, never merged).
//
// Contract (CoreML-LLM Gemma4StatefulEngine I/O): chunk_1 and chunk_2 own MLState KV caches, chunk_3 is stateless and
// returns the argmax `token_id`. Each chunk carries an `infer` (T=1) and a `prefill_b<T>` function sharing weights.
// Two changes for cleanup: the system-prompt prefix is prefilled once and its KV states are copied into fresh states per
// request (prefix snapshot), and prefill windows start at multiples of T so no window wraps the sliding ring.
#if os(macOS) || (DEBUG && canImport(llama))
import CoreML
import Foundation

@available(iOS 18.0, macOS 15.0, *)
public final class Gemma4CoreMLEngine {
    public struct Timing: Sendable {
        public var promptTokens = 0, cachedTokens = 0, prefilledTokens = 0, outputTokens = 0
        public var restoreMs = 0.0, prefillMs = 0.0, firstTokenMs = 0.0, decodeMs = 0.0, totalMs = 0.0
        public var stoppedOnEOS = false
        public var decodeTokPerS: Double? { outputTokens > 1 && decodeMs > 0 ? Double(outputTokens - 1) / decodeMs * 1000 : nil }
        public var fields: [String: Any] {
            var row: [String: Any] = ["promptTokens": promptTokens, "cachedTokens": cachedTokens,
                                      "prefilledTokens": prefilledTokens, "decodeTokens": outputTokens,
                                      "restoreMs": restoreMs, "prefillMs": prefillMs, "firstTokenMs": firstTokenMs,
                                      "decodeMs": decodeMs, "totalMs": totalMs, "stopped": stoppedOnEOS ? "eos" : "length"]
            if let rate = decodeTokPerS { row["decodeTokPerS"] = rate }
            return row
        }
    }

    public struct LoadReport: Sendable {
        public var loadMs = 0.0, prefixMs = 0.0, prefixTokens = 0, prefillT = 1
        /// MLComputePlan's preferred device per compute op, summed over the three `infer` functions: an estimate of
        /// placement, not observed dispatch.
        public var plannedOps: [String: Int] = [:]
        /// Per chunk and function: load milliseconds, or the error (a refused `prefill_b<T>` shows why here).
        public var steps: [String: String] = [:]
        public var fields: [String: Any] {
            ["loadMs": loadMs, "prefixMs": prefixMs, "prefixTokens": prefixTokens, "prefillT": prefillT,
             "plannedOps": plannedOps, "steps": steps]
        }
    }

    public enum Failure: Error, CustomStringConvertible {
        case missing(String), shape(String), notLoaded, tooLong(Int), load(String)
        public var description: String {
            switch self {
            case .missing(let what): "missing \(what)"
            case .shape(let what): "unexpected shape: \(what)"
            case .notLoaded: "not loaded"
            case .tooLong(let n): "\(n) tokens do not fit the context"
            case .load(let what): "load failed: \(what)"
            }
        }
    }

    struct Config: Decodable {
        let context_length: Int, sliding_window: Int, hidden_size: Int, num_layers: Int, per_layer_dim: Int
        let vocab_size: Int, embed_scale: Double, per_layer_embed_scale: Double
    }

    private var cfg: Config!
    private var infer: [MLModel] = []
    private var prefill: [MLModel] = []
    private(set) public var prefillT = 1
    private var embQ: Data!, embS: Data!, pleQ: Data!, pleS: Data!
    private var cosS: Data!, sinS: Data!, cosF: Data!, sinF: Data!
    private var snapshotIDs: [Int32] = []
    private var snapshot: [[String: Data]] = []
    public static let stateNames = ["kv_cache_sliding", "kv_cache_full"]

    public init() {}

    public var isLoaded: Bool { !infer.isEmpty }

    // MARK: Load

    /// Loads the three chunks (both functions) with `units`. Call in the foreground: the first load on a device
    /// compiles for the Neural Engine and can take minutes.
    /// `headUnits` overrides the units of chunk_3 (the stateless head with the LM head).
    public func load(directory: URL, units: MLComputeUnits = .cpuAndNeuralEngine, headUnits: MLComputeUnits? = nil,
                     prefillT wanted: Int = 8) throws -> LoadReport {
        let started = Date()
        let data = try Data(contentsOf: directory.appending(path: "model_config.json"))
        cfg = try JSONDecoder().decode(Config.self, from: data)
        var report = LoadReport()
        func model(_ i: Int, _ function: String) throws -> MLModel {
            let url = directory.appending(path: "chunk_\(i).mlmodelc")
            guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missing(url.lastPathComponent) }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = i == 3 ? headUnits ?? units : units
            configuration.functionName = function
            let key = "chunk_\(i)/\(function)", t0 = Date()
            do {
                let loaded = try MLModel(contentsOf: url, configuration: configuration)
                report.steps[key] = "ok \(Int(Date().timeIntervalSince(t0) * 1000)) ms"
                return loaded
            } catch {
                report.steps[key] = "\(Int(Date().timeIntervalSince(t0) * 1000)) ms: \(error.localizedDescription)"
                // iOS 26 refused chunk_3's `infer` by name ("functionName must be nil unless ML Program"); `infer` is
                // the default function, so load it unnamed.
                guard function == "infer" else { throw Failure.load("\(key): \(error.localizedDescription)") }
                configuration.functionName = nil
                let t1 = Date()
                do {
                    let loaded = try MLModel(contentsOf: url, configuration: configuration)
                    report.steps[key + "(default)"] = "ok \(Int(Date().timeIntervalSince(t1) * 1000)) ms"
                    return loaded
                } catch {
                    report.steps[key + "(default)"] = "\(Int(Date().timeIntervalSince(t1) * 1000)) ms: \(error.localizedDescription)"
                    throw Failure.load("\(key): \(error.localizedDescription)")
                }
            }
        }
        infer = try (1...3).map { try model($0, "infer") }
        prefill = []
        prefillT = 1
        // chunk_3 holds no state: prefill needs only chunks 1–2 (chunk_3 runs for the last prompt token, at T = 1).
        if wanted > 1, let models = try? (1...2).map({ try model($0, "prefill_b\(wanted)") }) {
            prefill = models
            prefillT = wanted
        }
        func mapped(_ name: String) throws -> Data {
            let url = directory.appending(path: name)
            guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missing(name) }
            return try Data(contentsOf: url, options: .alwaysMapped)
        }
        embQ = try mapped("embed_tokens_q8.bin"); embS = try mapped("embed_tokens_scales.bin")
        pleQ = try mapped("embed_tokens_per_layer_q8.bin"); pleS = try mapped("embed_tokens_per_layer_scales.bin")
        cosS = try mapped("cos_sliding.npy"); sinS = try mapped("sin_sliding.npy")
        cosF = try mapped("cos_full.npy"); sinF = try mapped("sin_full.npy")
        snapshotIDs = []; snapshot = []
        report.loadMs = Date().timeIntervalSince(started) * 1000
        report.prefillT = prefillT
        return report
    }

    public func unload() {
        infer = []; prefill = []; snapshotIDs = []; snapshot = []
        embQ = nil; embS = nil; pleQ = nil; pleS = nil; cosS = nil; sinS = nil; cosF = nil; sinF = nil
    }

    /// MLComputePlan's preferred device per op of each chunk's `infer` function (an estimate, not observed dispatch).
    public static func plannedOps(directory: URL, units: MLComputeUnits = .cpuAndNeuralEngine) async -> [String: Int] {
        var counts: [String: Int] = [:]
        for i in 1...3 {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            configuration.functionName = "infer"
            let url = directory.appending(path: "chunk_\(i).mlmodelc")
            guard let plan = try? await MLComputePlan.load(contentsOf: url, configuration: configuration),
                  case .program(let program) = plan.modelStructure,
                  let main = program.functions["infer"] ?? program.functions.values.first
            else { counts["unavailable", default: 0] += 1; continue }
            func walk(_ block: MLModelStructure.Program.Block) {
                for op in block.operations {
                    if let usage = plan.deviceUsage(for: op) {
                        let device: String
                        switch usage.preferred {
                        case .cpu: device = "cpu"
                        case .gpu: device = "gpu"
                        case .neuralEngine: device = "neuralEngine"
                        @unknown default: device = "other"
                        }
                        counts[device, default: 0] += 1
                    }
                    for nested in op.blocks { walk(nested) }
                }
            }
            walk(main.block)
        }
        return counts
    }

    // MARK: Prefix snapshot

    /// Prefills `prefix` (aligned down to T) into fresh states and keeps a copy of both KV states.
    @discardableResult
    public func prime(prefix: [Int32]) throws -> (tokens: Int, ms: Double) {
        guard isLoaded else { throw Failure.notLoaded }
        let started = Date()
        let aligned = Array(prefix.prefix((prefix.count / prefillT) * prefillT))
        let states = newStates()
        _ = try run(aligned, from: 0, states: states, head: false)
        snapshot = states.map { state in
            var saved: [String: Data] = [:]
            for name in Self.stateNames {
                state.withMultiArray(for: name) { array in
                    saved[name] = Data(bytes: array.dataPointer, count: array.count * MemoryLayout<UInt16>.stride)
                }
            }
            return saved
        }
        snapshotIDs = aligned
        return (aligned.count, Date().timeIntervalSince(started) * 1000)
    }

    public var primedTokens: [Int32] { snapshotIDs }

    private func newStates() -> [MLState] { [infer[0].makeState(), infer[1].makeState()] }

    private func restore(for ids: [Int32]) -> ([MLState], Int) {
        let states = newStates()
        guard !snapshotIDs.isEmpty, snapshotIDs.count < ids.count, Array(ids.prefix(snapshotIDs.count)) == snapshotIDs else {
            return (states, 0)
        }
        for (state, saved) in zip(states, snapshot) {
            for name in Self.stateNames {
                guard let bytes = saved[name] else { continue }
                state.withMultiArray(for: name) { array in
                    bytes.withUnsafeBytes { raw in
                        array.dataPointer.copyMemory(from: raw.baseAddress!, byteCount: min(raw.count, array.count * 2))
                    }
                }
            }
        }
        return (states, snapshotIDs.count)
    }

    // MARK: Generate

    /// Greedy generation. `stops` end the reply (the stop token is returned last, as the model produced it).
    /// `shouldStop` is checked before each model call.
    public func generate(ids: [Int32], maxNewTokens: Int, stops: Set<Int32>,
                         shouldStop: () -> Bool = { false }) throws -> ([Int32], Timing) {
        guard isLoaded else { throw Failure.notLoaded }
        guard ids.count < cfg.context_length else { throw Failure.tooLong(ids.count) }
        var timing = Timing()
        let t0 = Date()
        let (states, start) = restore(for: ids)
        let tRestore = Date()
        var token = try run(ids, from: start, states: states, shouldStop: shouldStop)
        let tPrefill = Date()
        var out: [Int32] = [token]
        var position = ids.count
        while out.count < maxNewTokens, !stops.contains(token), position < cfg.context_length, !shouldStop() {
            token = try step([token], at: position, states: states)
            out.append(token)
            position += 1
        }
        let tEnd = Date()
        timing.promptTokens = ids.count
        timing.cachedTokens = start
        timing.prefilledTokens = ids.count - start
        timing.outputTokens = out.count
        timing.restoreMs = tRestore.timeIntervalSince(t0) * 1000
        timing.prefillMs = tPrefill.timeIntervalSince(tRestore) * 1000
        timing.firstTokenMs = tPrefill.timeIntervalSince(t0) * 1000
        timing.decodeMs = tEnd.timeIntervalSince(tPrefill) * 1000
        timing.totalMs = tEnd.timeIntervalSince(t0) * 1000
        timing.stoppedOnEOS = stops.contains(out.last ?? -1)
        return (out, timing)
    }

    /// Prefills ids[from...] at positions from...; returns the prediction after the last token.
    /// Windows of T stop before the last token, which always runs at T = 1 with chunk_3 (`head`); earlier positions only
    /// fill the KV states (chunks 1–2).
    private func run(_ ids: [Int32], from: Int, states: [MLState], head: Bool = true,
                     shouldStop: () -> Bool = { false }) throws -> Int32 {
        var position = from
        var predicted: Int32 = 0
        while prefillT > 1, position % prefillT == 0, position + prefillT < ids.count + (head ? 0 : 1) {
            if shouldStop() { throw CancellationError() }
            _ = try step(Array(ids[position..<(position + prefillT)]), at: position, states: states, head: false)
            position += prefillT
        }
        while position < ids.count {
            if shouldStop() { throw CancellationError() }
            predicted = try step([ids[position]], at: position, states: states, head: head && position == ids.count - 1)
            position += 1
        }
        return predicted
    }

    // MARK: One forward pass (T = 1 or prefillT)

    private func step(_ tokens: [Int32], at start: Int, states: [MLState], head: Bool = true) throws -> Int32 {
        let T = tokens.count
        let models = T == 1 ? infer : prefill
        let H = cfg.hidden_size, PL = cfg.num_layers * cfg.per_layer_dim, ctx = cfg.context_length, W = cfg.sliding_window
        let hidden = try MLMultiArray(shape: [1, T as NSNumber, H as NSNumber], dataType: .float16)
        let perLayer = try MLMultiArray(shape: [1, T as NSNumber, PL as NSNumber], dataType: .float16)
        for (t, token) in tokens.enumerated() {
            lookup(Int(token), q: embQ, s: embS, dim: H, scale: Float(cfg.embed_scale), into: hidden, offset: t * H)
            lookup(Int(token), q: pleQ, s: pleS, dim: PL, scale: Float(cfg.per_layer_embed_scale), into: perLayer, offset: t * PL)
        }
        let maskFull = try MLMultiArray(shape: [1, 1, T as NSNumber, ctx as NSNumber], dataType: .float16)
        let maskSliding = try MLMultiArray(shape: [1, 1, T as NSNumber, W as NSNumber], dataType: .float16)
        let neg = Float16(-65504)
        let mf = maskFull.dataPointer.bindMemory(to: Float16.self, capacity: T * ctx)
        let ms = maskSliding.dataPointer.bindMemory(to: Float16.self, capacity: T * W)
        for t in 0..<T {
            let p = start + t
            for i in 0..<ctx { mf[t * ctx + i] = i <= min(p, ctx - 1) ? 0 : neg }
            let valid = min(p + 1, W)
            for i in 0..<W { ms[t * W + i] = i < valid ? 0 : neg }
        }
        let rope = try [("cos_s", cosS!, 256), ("sin_s", sinS!, 256), ("cos_f", cosF!, 512), ("sin_f", sinF!, 512)].map { name, table, dim in
            (name, try ropeRows(table, start: start, count: T, dim: dim))
        }
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        position[0] = NSNumber(value: start)
        let ring = try MLMultiArray(shape: [1], dataType: .int32)
        ring[0] = NSNumber(value: start % W)

        var common: [String: MLFeatureValue] = ["causal_mask_full": .init(multiArray: maskFull),
                                                "causal_mask_sliding": .init(multiArray: maskSliding)]
        for (name, array) in rope { common[name] = .init(multiArray: array) }
        var in1 = common
        in1["hidden_states"] = .init(multiArray: hidden)
        in1["per_layer_raw"] = .init(multiArray: perLayer)
        in1["current_pos"] = .init(multiArray: position)
        in1["ring_pos"] = .init(multiArray: ring)
        let out1 = try models[0].prediction(from: MLDictionaryFeatureProvider(dictionary: in1), using: states[0])
        guard let h1 = out1.featureValue(for: "hidden_states_out"), let plc = out1.featureValue(for: "per_layer_combined_out")
        else { throw Failure.shape("chunk_1 outputs") }
        var in2 = common
        in2["hidden_states"] = h1
        in2["per_layer_combined"] = plc
        in2["current_pos"] = .init(multiArray: position)
        in2["ring_pos"] = .init(multiArray: ring)
        let out2 = try models[1].prediction(from: MLDictionaryFeatureProvider(dictionary: in2), using: states[1])
        guard head else { return 0 }
        var in3 = common
        in3["hidden_states"] = out2.featureValue(for: "hidden_states_out")
        in3["per_layer_combined"] = plc
        for name in ["kv13_k", "kv13_v", "kv14_k", "kv14_v"] { in3[name] = out2.featureValue(for: name) }
        let out3 = try infer[2].prediction(from: MLDictionaryFeatureProvider(dictionary: in3))
        guard let id = out3.featureValue(for: "token_id")?.multiArrayValue else { throw Failure.shape("token_id") }
        return id[0].int32Value
    }

    /// CoreML-LLM's int8 sidecar: value = q * (scale_fp16 / 127) * embedScale.
    private func lookup(_ token: Int, q: Data, s: Data, dim: Int, scale: Float, into array: MLMultiArray, offset: Int) {
        let dst = array.dataPointer.bindMemory(to: Float16.self, capacity: offset + dim).advanced(by: offset)
        q.withUnsafeBytes { qRaw in
            s.withUnsafeBytes { sRaw in
                let rowScale = Float(sRaw.bindMemory(to: Float16.self)[token]) / 127 * scale
                let row = qRaw.bindMemory(to: Int8.self).baseAddress!.advanced(by: token * dim)
                for i in 0..<dim { dst[i] = Float16(Float(row[i]) * rowScale) }
            }
        }
    }

    /// Rows `start..<start+count` of an .npy fp16 table (header length from bytes 8–9).
    private func ropeRows(_ table: Data, start: Int, count: Int, dim: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, 1, count as NSNumber, dim as NSNumber], dataType: .float16)
        let header = 10 + (Int(table[table.startIndex + 8]) | (Int(table[table.startIndex + 9]) << 8))
        let rowBytes = dim * 2
        guard header + (start + count) * rowBytes <= table.count else { throw Failure.tooLong(start + count) }
        table.withUnsafeBytes { raw in
            array.dataPointer.copyMemory(from: raw.baseAddress!.advanced(by: header + start * rowBytes), byteCount: count * rowBytes)
        }
        return array
    }
}
#endif

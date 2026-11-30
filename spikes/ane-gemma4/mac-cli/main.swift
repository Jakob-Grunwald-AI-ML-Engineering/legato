// Mac CLI for the engine (Gemma4CoreMLEngine.swift beside it, the Swift code path the phone bench ran), headless.
//
//   ane-gemma4-bench BUNDLE REQUESTS.jsonl OUT.jsonl [ane|cpu|gpu] [T]
//
// REQUESTS.jsonl rows: {"case": "...", "ids": [Int32], "prefix": Int, "maxNew": Int} (token IDs from
// tools/make_requests.py). OUT.jsonl gets one row per request with the generated IDs and timings, then a summary.
import CoreML
import Darwin
import Foundation

struct Request: Decodable { var `case`: String; var ids: [Int32]; var prefix: Int; var maxNew: Int }

func footprint() -> [String: Double] {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard ok == KERN_SUCCESS else { return [:] }
    return ["footprintMiB": Double(info.phys_footprint) / 1_048_576,
            "peakMiB": Double(max(0, info.ledger_phys_footprint_peak)) / 1_048_576]
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    let s = values.sorted()
    return s.isEmpty ? .nan : s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    FileHandle.standardError.write(Data("usage: ane-gemma4-bench BUNDLE REQUESTS.jsonl OUT.jsonl [ane|cpu|gpu] [T]\n".utf8))
    exit(2)
}
let units: MLComputeUnits = switch args.count > 4 ? args[4] : "ane" {
case "cpu": .cpuOnly
case "gpu": .cpuAndGPU
default: .cpuAndNeuralEngine
}
let wantedT = args.count > 5 ? Int(args[5]) ?? 8 : 8
let requests = try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n").map {
    try JSONDecoder().decode(Request.self, from: Data($0.utf8))
}
FileManager.default.createFile(atPath: args[3], contents: nil)
let out = FileHandle(forWritingAtPath: args[3])!
func emit(_ row: [String: Any]) {
    out.write(try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data("\n".utf8))
}

let engine = Gemma4CoreMLEngine()
let bundle = URL(fileURLWithPath: args[1])
var load = try engine.load(directory: bundle, units: units, prefillT: wantedT)
load.plannedOps = await Gemma4CoreMLEngine.plannedOps(directory: bundle, units: units)
emit(["event": "load", "units": args.count > 4 ? args[4] : "ane"].merging(load.fields) { a, _ in a }.merging(footprint()) { a, _ in a })
print("load \(Int(load.loadMs)) ms, T=\(engine.prefillT), planned \(load.plannedOps)")

let stops: Set<Int32> = [1, 106, 50]
var byMode: [String: [Double]] = [:]
var rates: [Double] = []
for request in requests {
    let prefix = Array(request.ids.prefix(request.prefix))
    var row: [String: Any] = ["event": "call", "case": request.case]
    if request.prefix > 0, !engine.primedTokens.isEmpty || true {
        let aligned = Array(prefix.prefix((prefix.count / engine.prefillT) * engine.prefillT))
        if engine.primedTokens != aligned {
            let primed = try engine.prime(prefix: prefix)
            row["primedTokens"] = primed.tokens
            row["primeMs"] = primed.ms
        }
    }
    let (tokens, timing) = try engine.generate(ids: request.ids, maxNewTokens: request.maxNew, stops: stops)
    row.merge(timing.fields) { a, _ in a }
    row["tokens"] = tokens.map(Int.init)
    row.merge(footprint()) { a, _ in a }
    emit(row)
    let mode = request.case.hasSuffix(":take") ? "take" : "line"
    byMode[mode, default: []].append(timing.totalMs)
    if let rate = timing.decodeTokPerS { rates.append(rate) }
    print(String(format: "%@ prompt=%d cached=%d prefill=%.0fms decode=%d tok %.0fms total=%.0fms",
                 request.case, timing.promptTokens, timing.cachedTokens, timing.prefillMs, timing.outputTokens,
                 timing.decodeMs, timing.totalMs))
}
var summary: [String: Any] = ["event": "summary", "decodeTokPerSp50": percentile(rates, 0.5)]
for (mode, values) in byMode {
    summary["\(mode)Ms"] = ["n": values.count, "p50": percentile(values, 0.5), "max": values.max() ?? .nan]
}
summary.merge(footprint()) { a, _ in a }
emit(summary)
print(summary)

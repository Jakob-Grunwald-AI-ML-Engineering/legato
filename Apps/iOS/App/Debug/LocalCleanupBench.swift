#if DEBUG
// dev/phone-local-cleanup only (never merged): measures the pilot local cleanup model on the phone.
import Foundation
import LegatoAgent
import LegatoCore
import LegatoDevHarness
import UIKit

/// Bridge commands:
/// - `local-cleanup-bench <mlx|llama> [label] [prefix|noprefix] [limit] [threads] [gguf-file]`: loads the engine if needed (a cold
///   load is timed), then cleans the synthetic fixtures in `Library/LocalCleanup/bench.jsonl` (app data container) one
///   by one with the compact prompt, and appends one JSON line per step to `Library/Caches/local-cleanup-bench.jsonl`
///   in the App Group. `threads` (llama.cpp only) applies at load. Returns at once; `control.done` follows.
/// - `local-cleanup-unload <mlx|llama>`: drops the engine (the next bench pays a cold load again).
@MainActor enum LocalCleanupBench {
    struct Fixture: Decodable { var name: String; var language: String; var input: String; var vocabulary: [String]; var mode: String }

    static func engine(_ name: String) throws -> any LocalCleanupEngine {
        switch name {
        case "mlx": LocalCleanupModel.shared
        case "llama": LocalCleanupLlama.shared
        default: throw DebugBridge.Usage.invalid
        }
    }

    static func register(_ harness: DevHarness) {
        harness.register("local-cleanup-bench") { command in
            guard let first = command.args.first else { throw DebugBridge.Usage.invalid }
            let engine = try engine(first)
            let label = command.args.count >= 2 ? command.args[1] : "run"
            let prefix = command.args.count < 3 || command.args[2] != "noprefix"
            let limit = command.args.count >= 4 ? Int(command.args[3]) : nil
            if command.args.count >= 5, let threads = Int32(command.args[4]), !engine.isLoaded { LocalCleanupLlama.shared.threads = threads }
            if command.args.count >= 6, !engine.isLoaded { LocalCleanupFiles.ggufName = command.args[5] }
            return try harness.acceptOperation(command, reserve: {
                guard harness.pendingOperationCommands.contains("local-cleanup-bench") == false else { throw DebugBridge.Usage.busy }
            }) {
                try await run(engine: engine, label: label, prefix: prefix, limit: limit)
            }
        }
        harness.register("local-cleanup-unload") { command in
            try await engine(command.args.first ?? "").unload()
            return ProcessMemory.snapshot()
        }
    }

    static var output: URL? {
        AppGroup.containerURL?.appending(path: "Library/Caches/local-cleanup-bench.jsonl")
    }

    private static func append(_ row: [String: Any]) {
        guard let url = output, let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data + Data("\n".utf8)); try? handle.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: url)
        }
    }

    private static func context() -> [String: Any] {
        let app = UIApplication.shared
        let state = switch app.applicationState { case .active: "active"; case .inactive: "inactive"; case .background: "background"; @unknown default: "unknown" }
        let thermal = switch ProcessInfo.processInfo.thermalState { case .nominal: "nominal"; case .fair: "fair"; case .serious: "serious"; case .critical: "critical"; @unknown default: "unknown" }
        var row: [String: Any] = ["t": ISO8601DateFormatter().string(from: Date()), "appState": state, "thermal": thermal,
                                  "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
                                  "mic": String(describing: AppController.shared.microphone.status)]
        let remaining = app.backgroundTimeRemaining
        row["backgroundTimeRemainingS"] = remaining > 1e6 ? -1 : remaining
        row.merge(ProcessMemory.snapshot()) { a, _ in a }
        return row
    }

    static func run(engine model: any LocalCleanupEngine, label: String, prefix: Bool, limit: Int?) async throws -> [String: Any] {
        let data = try Data(contentsOf: LocalCleanupFiles.root.appending(path: "bench.jsonl"))
        var fixtures = try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode(Fixture.self, from: Data($0.utf8))
        }
        if let limit { fixtures = Array(fixtures.prefix(limit)) }
        model.usePrefixCache = prefix
        // A foreground run must not end in auto-lock half way; a background run is unaffected.
        let idle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = idle }
        // The compact system text (identical for lines and takes without personalization).
        let system = try DictationCleanupPrompt.take(.init(takeID: "warm", text: "warm"), context: .init(vocabulary: []), variant: .compact).system
        var load: [String: Any] = ["event": "load", "label": label, "engine": model.name]
        if !model.isLoaded {
            load.merge(context()) { a, _ in a }
            let report = try await model.load(system: prefix ? system : nil)
            load.merge(["cold": true, "loadMs": report.loadMs, "adapterMs": report.adapterMs, "castMs": report.castMs,
                        "prefixMs": report.prefixMs, "prefixTokens": report.prefixTokens, "notes": report.notes]) { _, b in b }
            load.merge(ProcessMemory.snapshot().mapKeys { "after." + $0 }) { _, b in b }
        } else {
            load["cold"] = false
        }
        append(load)
        var lines: [Double] = [], takes: [Double] = []
        for (index, fixture) in fixtures.enumerated() {
            let prompt: DictationCleanupPrompt
            let maxTokens: Int
            if fixture.mode == "take" {
                let input = DictationTakeInput(takeID: "eval-\(fixture.name)", text: fixture.input, vocabulary: fixture.vocabulary)
                prompt = try DictationCleanupPrompt.take(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
                maxTokens = DictationTakeLimits.maxTokens(characters: input.text.count)
            } else {
                let input = SentenceCleanupInput(sentenceID: "eval-\(fixture.name)", sequence: index, text: fixture.input,
                                                 vocabulary: fixture.vocabulary, dictation: .init(style: .line))
                prompt = try DictationCleanupPrompt.line(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
                maxTokens = DictationTakeLimits.maxTokens(characters: input.text.count)
            }
            var row: [String: Any] = ["event": "call", "label": label, "fixture": fixture.name, "language": fixture.language,
                                      "mode": fixture.mode, "prefix": prefix, "engine": model.name]
            row.merge(context()) { a, _ in a }
            do {
                let (text, timing) = try await model.generate(system: prompt.system, user: prompt.user, maxTokens: maxTokens)
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let accepted = fixture.mode == "take" ? DictationTakeGuard.accepts(raw: fixture.input, cleaned: cleaned)
                    : DictationCleanupGuard.accepts(raw: fixture.input, cleaned: cleaned, style: .line)
                let prefilled = timing.promptTokens - timing.cachedTokens
                row.merge([
                    "promptTokens": timing.promptTokens, "cachedTokens": timing.cachedTokens, "templateMs": timing.templateMs, "prefillMs": timing.prefillMs,
                    "prefillTokPerS": Double(prefilled) / max(timing.prefillMs, 1) * 1000,
                    "decodeTokens": timing.decodeTokens, "decodeMs": timing.decodeMs,
                    "decodeTokPerS": Double(timing.decodeTokens) / max(timing.decodeMs, 1) * 1000,
                    "totalMs": timing.totalMs, "cpuMs": timing.cpuMs, "cores": timing.cpuMs / max(timing.totalMs, 1),
                    "stopped": timing.stopped, "tokenHash": timing.tokenHash, "user": prompt.user, "output": cleaned, "guardAccepted": accepted,
                    "languageKept": DictationCleanupGuard.keepsLanguage(raw: fixture.input, cleaned: cleaned),
                ]) { _, b in b }
                if fixture.mode == "take" { takes.append(timing.totalMs) } else { lines.append(timing.totalMs) }
            } catch {
                row["error"] = String(describing: error)
            }
            row.merge(ProcessMemory.snapshot().mapKeys { "after." + $0 }) { _, b in b }
            append(row)
        }
        func stats(_ values: [Double]) -> [String: Any] {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return [:] }
            return ["n": sorted.count, "p50": sorted[(sorted.count - 1) / 2], "max": sorted.last!]
        }
        var summary: [String: Any] = ["event": "summary", "label": label, "engine": model.name, "lineMs": stats(lines), "takeMs": stats(takes)]
        summary.merge(context()) { a, _ in a }
        append(summary)
        return summary
    }
}

private extension Dictionary where Key == String {
    func mapKeys(_ transform: (String) -> String) -> [String: Value] {
        Dictionary(uniqueKeysWithValues: map { (transform($0.key), $0.value) })
    }
}
#endif

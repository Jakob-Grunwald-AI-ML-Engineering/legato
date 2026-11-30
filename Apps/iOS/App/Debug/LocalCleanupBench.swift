#if DEBUG && canImport(llama)
// Opt-in Debug pilot (scripts/dev/local-llama.md): drives and measures the "Local (pilot)" cleanup engine on the phone.
import Foundation
import LegatoAgent
import LegatoAppServices
import LegatoCore
import LegatoDevHarness
import UIKit

/// Bridge commands. Fixtures are synthetic JSON lines (`name`, `language`, `input`, `vocabulary`, `mode` line|take) in
/// the bridge directory as `local-cleanup-fixtures.jsonl` (`ctl.sh put`). Results go to `Library/Caches/` in the App Group.
/// - `local-cleanup-state`: selection, loaded base, memory and the last events.
/// - `local-cleanup-select <haiku|sonnet|local> [q5km|q6k]`: the Settings pickers, as if tapped (loads or unloads).
/// - `local-cleanup-unload`: drops the model now (the next call pays a cold load).
/// - `local-cleanup-files [prune]`: lists `Library/LocalCleanup/`; `prune` deletes all but the two bases and the adapter.
/// - `local-cleanup-bench [label] [limit]`: the engine alone with phase 1's prompts (token hashes comparable), one JSON line
///   per fixture in `local-cleanup-bench.jsonl`. Returns at once; `control.done` follows.
/// - `local-cleanup-run [label] [limit] [cold] [gap=ms]`: each fixture through the real path, the pipeline's own router: a line
///   through `DictationCleanupPipeline` (send style, as the iPhone's live units), a take through `DictationTakeCleaner`
///   (streaming), guards included. With Local selected both are cleaned in sections, each with its own timeout and none on
///   the whole. Logs status, latency (`firstDeltaMs`: the first streamed section of a take), each section's time and
///   status, and the main thread's longest stall to `local-cleanup-run.jsonl`. `cold` unloads first. Returns at once;
///   `control.done` follows.
@MainActor enum LocalCleanupBench {
    struct Fixture: Decodable { var name: String; var language: String; var input: String; var vocabulary: [String]; var mode: String }

    static func register(_ harness: DevHarness) {
        harness.register("local-cleanup-state") { _ in LocalPilot.shared.state }
        harness.register("local-cleanup-select") { command in
            guard let engine = command.args.first, ["haiku", "sonnet", LocalPilotSetting.engineValue].contains(engine) else {
                throw DebugBridge.Usage.invalid
            }
            AppGroup.defaults.set(engine, forKey: DictationSendSetting.cleanupModelKey)
            if command.args.count >= 2 {
                guard let quant = LocalCleanupQuant(rawValue: command.args[1]) else { throw DebugBridge.Usage.invalid }
                AppGroup.defaults.set(quant.rawValue, forKey: LocalPilotSetting.quantKey)
            }
            LocalPilot.shared.settingsChanged()
            return LocalPilot.shared.state
        }
        // `threads=N flash=-1|0|1 draft=N linedraft=N ubatch=N context=0|1` (App Group defaults); a load setting
        // reloads when selected.
        harness.register("local-cleanup-config") { command in
            for argument in command.args {
                let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, let value = Int(parts[1]) else { throw DebugBridge.Usage.invalid }
                switch parts[0] {
                case "threads": AppGroup.defaults.set(value, forKey: LocalPilotSetting.threadsKey)
                case "flash": AppGroup.defaults.set(max(-1, min(1, value)), forKey: LocalPilotSetting.flashKey)
                case "draft": AppGroup.defaults.set(value, forKey: LocalPilotSetting.draftKey)
                case "linedraft": AppGroup.defaults.set(value, forKey: LocalPilotSetting.lineDraftKey)
                case "ubatch": AppGroup.defaults.set(max(32, min(512, value)), forKey: LocalPilotSetting.ubatchKey)
                case "context": AppGroup.defaults.set(value == 0 ? 0 : 1, forKey: LocalPilotSetting.contextKey)
                default: throw DebugBridge.Usage.invalid
                }
            }
            LocalPilot.shared.settingsChanged()
            return LocalPilot.shared.state
        }
        harness.register("local-cleanup-unload") { _ in
            LocalPilot.shared.unload(reason: "bridge")
            return LocalPilot.shared.state
        }
        harness.register("local-cleanup-files") { command in
            try files(prune: command.args.first == "prune")
        }
        harness.register("local-cleanup-bench") { command in
            let label = command.args.first ?? "bench"
            let limit = command.args.count >= 2 ? Int(command.args[1]) : nil
            return try harness.acceptOperation(command, reserve: {
                guard !harness.pendingOperationCommands.contains("local-cleanup-bench"),
                      !harness.pendingOperationCommands.contains("local-cleanup-run") else { throw DebugBridge.Usage.busy }
            }) {
                try await bench(label: label, limit: limit)
            }
        }
        harness.register("local-cleanup-run") { command in
            let label = command.args.first ?? "run"
            let limit = command.args.count >= 2 ? Int(command.args[1]) : nil
            let cold = command.args.contains("cold")
            let gap = command.args.first { $0.hasPrefix("gap=") }.flatMap { Int($0.dropFirst(4)) } ?? 0
            return try harness.acceptOperation(command, reserve: {
                guard !harness.pendingOperationCommands.contains("local-cleanup-bench"),
                      !harness.pendingOperationCommands.contains("local-cleanup-run") else { throw DebugBridge.Usage.busy }
            }) {
                try await run(label: label, limit: limit, cold: cold, gapMs: gap)
            }
        }
    }

    // MARK: Files

    private static func files(prune: Bool) throws -> [String: Any] {
        let root = LocalCleanupFiles.root.standardizedFileURL
        let manager = FileManager.default
        var kept: [[String: Any]] = [], removed: [[String: Any]] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: keys) else { return ["root": "missing"] }
        var directories: [URL] = []
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            let relative = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            if values.isDirectory == true { directories.append(url); continue }
            let row: [String: Any] = ["path": relative, "MB": Double(values.fileSize ?? 0) / 1_000_000]
            if LocalCleanupFiles.kept.contains(relative) { kept.append(row) } else { removed.append(row) }
        }
        if prune {
            for row in removed { try manager.removeItem(at: root.appending(path: row["path"] as! String)) }
            // Directories left empty go too (deepest first).
            for directory in directories.sorted(by: { $0.path.count > $1.path.count })
            where (try? manager.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
                try manager.removeItem(at: directory)
            }
        }
        return ["kept": kept, prune ? "removed" : "removable": removed]
    }

    // MARK: Logging

    private static func append(_ row: [String: Any], to name: String) {
        guard let url = AppGroup.containerURL?.appending(path: "Library/Caches/\(name)"),
              let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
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
        row.merge(ProcessMemory.snapshot()) { a, _ in a }
        return row
    }

    private static func fixtures(limit: Int?) throws -> [Fixture] {
        let data = try Data(contentsOf: DebugBridge.root.appending(path: "local-cleanup-fixtures.jsonl"))
        let all = try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try JSONDecoder().decode(Fixture.self, from: Data($0.utf8))
        }
        return limit.map { Array(all.prefix($0)) } ?? all
    }

    private static func stats(_ values: [Double]) -> [String: Any] {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return [:] }
        return ["n": sorted.count, "p50": sorted[(sorted.count - 1) / 2], "max": sorted.last!]
    }

    // MARK: Engine bench (phase 1's prompts)

    static func bench(label: String, limit: Int?) async throws -> [String: Any] {
        let fixtures = try fixtures(limit: limit)
        let coldStart = Date()
        let wasLoaded = LocalCleanupLlama.shared.loadedConfig == LocalPilotSetting.loadConfig
        try await LocalPilot.shared.ensureLoaded()
        append(["event": "load", "label": label, "cold": !wasLoaded, "waitMs": Date().timeIntervalSince(coldStart) * 1000]
            .merging(context()) { a, _ in a }, to: "local-cleanup-bench.jsonl")
        var lines: [Double] = [], takes: [Double] = []
        for (index, fixture) in fixtures.enumerated() {
            let prompt: DictationCleanupPrompt
            if fixture.mode == "take" {
                let input = DictationTakeInput(takeID: "eval-\(fixture.name)", text: fixture.input, vocabulary: fixture.vocabulary)
                prompt = try DictationCleanupPrompt.take(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
            } else {
                let input = SentenceCleanupInput(sentenceID: "eval-\(fixture.name)", sequence: index, text: fixture.input,
                                                 vocabulary: fixture.vocabulary, dictation: .init(style: .line))
                prompt = try DictationCleanupPrompt.line(input, context: .init(vocabulary: input.vocabulary), variant: .compact).textReply(.compact)
            }
            var row: [String: Any] = ["event": "call", "label": label, "fixture": fixture.name, "mode": fixture.mode]
            row.merge(context()) { a, _ in a }
            do {
                let (text, timing) = try await LocalCleanupLlama.shared.generate(
                    system: prompt.system, user: prompt.user, maxTokens: DictationTakeLimits.maxTokens(characters: fixture.input.count),
                    options: LocalPilotSetting.decodeConfig(take: fixture.mode == "take"))
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                row.merge(timing.fields) { _, b in b }
                row["output"] = cleaned
                row["guardAccepted"] = fixture.mode == "take" ? DictationTakeGuard.accepts(raw: fixture.input, cleaned: cleaned)
                    : DictationCleanupGuard.accepts(raw: fixture.input, cleaned: cleaned, style: .line)
                if fixture.mode == "take" { takes.append(timing.totalMs) } else { lines.append(timing.totalMs) }
            } catch {
                row["error"] = String(describing: error)
            }
            append(row, to: "local-cleanup-bench.jsonl")
        }
        var summary: [String: Any] = ["event": "summary", "label": label, "config": LocalPilotSetting.loadConfig.label,
                                      "draft": LocalPilotSetting.draft, "lineDraft": LocalPilotSetting.lineDraft, "lineMs": stats(lines), "takeMs": stats(takes)]
        summary.merge(context()) { a, _ in a }
        append(summary, to: "local-cleanup-bench.jsonl")
        return summary
    }

    // MARK: Real path

    /// The main thread's punctuality while work runs elsewhere: a 16 ms tick, and how late each one fired.
    @MainActor private final class MainStallProbe {
        private(set) var maxLateMs = 0.0
        private(set) var ticks = 0
        private var task: Task<Void, Never>?
        func start() {
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    let due = Date().addingTimeInterval(0.016)
                    try? await Task.sleep(for: .milliseconds(16))
                    guard let self else { return }
                    self.ticks += 1
                    self.maxLateMs = max(self.maxLateMs, Date().timeIntervalSince(due) * 1000)
                }
            }
        }
        func stop() { task?.cancel() }
    }

    private final class FirstTime: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Date?
        var at: Date? { lock.withLock { first } }
        func mark() { lock.withLock { if first == nil { first = Date() } } }
    }

    /// Routes the shared pipeline's deliveries to the line waiting now.
    private final class LineSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Delivered?
        func set(_ delivered: Delivered) { lock.withLock { current = delivered } }
        func deliver(_ line: DictationCleanedLine) { lock.withLock { current }?.deliver(line) }
    }

    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var line: DictationCleanedLine?
        private var continuation: CheckedContinuation<DictationCleanedLine, Never>?
        func deliver(_ line: DictationCleanedLine) {
            let waiting: CheckedContinuation<DictationCleanedLine, Never>? = lock.withLock {
                if let continuation { self.continuation = nil; return continuation }
                self.line = line; return nil
            }
            waiting?.resume(returning: line)
        }
        func wait() async -> DictationCleanedLine {
            await withCheckedContinuation { continuation in
                let ready: DictationCleanedLine? = lock.withLock {
                    if let line { return line }
                    self.continuation = continuation; return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }
    }

    /// Lines go through one pipeline in order, `gapMs` apart after each delivery (the speaker's next sentence); takes
    /// through the take cleaner with its shipping timeout, which a self-bounding cleaner (Local) does not get.
    static func run(label: String, limit: Int?, cold: Bool, gapMs: Int) async throws -> [String: Any] {
        guard let router = LocalPilot.shared.router else { throw DebugBridge.Usage.invalid }
        let fixtures = try fixtures(limit: limit)
        if cold { LocalPilot.shared.unload(reason: "bridge-cold") }
        let probe = MainStallProbe()
        probe.start()
        defer { probe.stop() }
        append(["event": "start", "label": label, "cold": cold, "selected": LocalPilotSetting.isSelected, "config": LocalPilotSetting.loadConfig.label, "draft": LocalPilotSetting.draft, "lineDraft": LocalPilotSetting.lineDraft, "flow": "sections", "gapMs": gapMs,
                "loaded": LocalCleanupLlama.shared.loadedConfig?.label ?? "none"].merging(context()) { a, _ in a }, to: "local-cleanup-run.jsonl")
        var lines: [Double] = [], takes: [Double] = [], firstSections: [Double] = [], statuses: [String: Int] = [:]
        var sectionMs: [Double] = [], sectionFallbacks: [String: Int] = [:]
        let lineSlot = LineSlot()
        let pipeline = DictationCleanupPipeline(cleaner: router, vocabulary: fixtures.first { $0.mode != "take" }?.vocabulary ?? [],
                                                style: .send, timeout: .seconds(6)) { lineSlot.deliver($0) }
        var lineSequence = 0
        for (index, fixture) in fixtures.enumerated() {
            if gapMs > 0, index > 0 { try? await Task.sleep(for: .milliseconds(gapMs)) }
            let callsBefore = LocalPilotLog.count
            let started = Date()
            var row: [String: Any] = ["event": "item", "label": label, "fixture": fixture.name, "mode": fixture.mode]
            row.merge(context()) { a, _ in a }
            if fixture.mode == "take" {
                let firstDelta = FirstTime()
                let input = DictationTakeInput(takeID: "run-\(label)-\(index)", text: fixture.input, vocabulary: fixture.vocabulary)
                let (result, rejected) = await DictationTakeCleaner(cleaner: router).cleanStreaming(input) { _ in firstDelta.mark() }
                let status: String
                switch result {
                case .cleaned(let text): status = rejected ? "rejected" : "cleaned"; row["output"] = text
                case .failed(let reason): status = "raw:\(reason)"
                case .unavailable: status = "raw:unavailable"
                }
                row["status"] = status
                row["firstDeltaMs"] = firstDelta.at.map { $0.timeIntervalSince(started) * 1000 } ?? -1
                row["latencyMs"] = Date().timeIntervalSince(started) * 1000
                takes.append(row["latencyMs"] as! Double)
                if let first = firstDelta.at { firstSections.append(first.timeIntervalSince(started) * 1000) }
            } else {
                let delivered = Delivered()
                lineSlot.set(delivered)
                await pipeline.submit(sequence: lineSequence, lineID: "run-\(label)-\(index)", raw: fixture.input, textBefore: "")
                lineSequence += 1
                let line = await delivered.wait()
                row["status"] = line.status == .cleaned ? "cleaned" : "raw:\(line.reason ?? "?")"
                if let detail = line.detail { row["detail"] = detail }
                row["output"] = line.text
                row["latencyMs"] = Date().timeIntervalSince(started) * 1000
                lines.append(row["latencyMs"] as! Double)
            }
            statuses[row["status"] as! String, default: 0] += 1
            let engine = LocalPilotLog.rows(after: callsBefore)
            row["engine"] = engine.filter { ["call", "callFailed", "cancelled", "memo"].contains($0["event"] as? String ?? "") }
            let sections = engine.filter { $0["event"] as? String == "section" }
            row["sections"] = sections
            sectionMs += sections.compactMap { $0["ms"] as? Int }.map(Double.init)
            for section in sections where section["status"] as? String != "cleaned" { sectionFallbacks[section["status"] as? String ?? "?", default: 0] += 1 }
            row["mainMaxLateMs"] = probe.maxLateMs
            append(row, to: "local-cleanup-run.jsonl")
        }
        var summary: [String: Any] = ["event": "summary", "label": label, "cold": cold, "config": LocalPilotSetting.loadConfig.label, "draft": LocalPilotSetting.draft, "lineDraft": LocalPilotSetting.lineDraft, "flow": "sections", "gapMs": gapMs,
                                      "lineMs": stats(lines), "takeMs": stats(takes), "takeFirstSectionMs": stats(firstSections),
                                      "sectionMs": stats(sectionMs), "sectionFallbacks": sectionFallbacks, "statuses": statuses,
                                      "mainMaxLateMs": probe.maxLateMs, "mainTicks": probe.ticks]
        summary.merge(context()) { a, _ in a }
        append(summary, to: "local-cleanup-run.jsonl")
        return summary
    }
}
#endif

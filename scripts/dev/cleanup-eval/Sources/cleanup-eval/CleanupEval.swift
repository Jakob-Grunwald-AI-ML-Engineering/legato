import Foundation
import LegatoAgent
import LegatoClaude
import LegatoOnDevice
import LegatoRoom

/// `cleanup-eval run` sends every fixture through a cleaner (Claude through the app's real client, Apple's on-device
/// model, or any OpenAI-compatible chat-completions endpoint) and reports quality and latency per engine;
/// `cleanup-eval prompt-size` measures the on-device prompt against the model's context window. Results and method:
/// docs/research/local-cleanup.md.
@main
struct CleanupEval {
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains(where: { ["--help", "-h", "help"].contains($0) }) {
            print(usage)
            exit(0)
        }
        let command = arguments.isEmpty ? "help" : arguments.removeFirst()
        do {
            let options = try Options(arguments)
            switch command {
            case "run": try await run(options)
            case "prompt-size": try await promptSize(options)
            case "prompts": try prompts(options)
            default: print(usage)
            }
        } catch {
            FileHandle.standardError.write(Data("cleanup-eval: \(error)\n".utf8))
            exit(1)
        }
    }

    static let usage = """
    cleanup-eval run [--engines haiku,sonnet,on-device,chat] [--splits dev,heldout,send] [--modes line,take]
                     [--prompt full|compact] [--env-file PATH] [--out DIR] [--limit N] [--fixtures-dir DIR]
                     [--chat-url URL --chat-model ID [--name LABEL] [--chat-extra JSON] [--temperature T|none] [--parallel N]]
                     [--sections [--section-context]]
    cleanup-eval prompt-size [--prompt full|compact] [--out DIR]
    cleanup-eval prompts --splits S --fixtures-dir DIR [--modes line,take] [--prompt full|compact] --out FILE.jsonl

    --prompt: the system text of lines and takes (`DictationCleanupPrompt.Variant`; Claude always reads the shipped
    full prompt). `chat` posts to an OpenAI-compatible chat-completions URL (serve-local.sh, bedrock-bridge.py);
    --chat-extra is merged into each request body, e.g. '{"chat_template_kwargs":{"enable_thinking":false}}'.
    --fixtures-dir reads a split from DIR/<split>.jsonl when it is there (private sets; a fixture with `mode` runs in that
    mode only). --parallel N keeps N chat calls in flight after the cold first call (teacher labelling: latency then
    is not single-call latency). `prompts` writes the chat arm's exact system and user messages per fixture and mode.
    --sections runs the iPhone local pilot's flow (`DictationSections`): lines and takes cut into sections of whole
    sentences up to about 25 words, each cleaned alone with the line prompt; the engine label gets `+sections`.
    --section-context gives each section the pilot's short continuous context (`DictationSections.Context`), the sections
    before it in the same text chained in; the label gets `+context` and the report the prompt tokens and time per call.
    """

    struct Options {
        var engines = ["haiku", "sonnet", "on-device"]
        var splits = ["dev", "heldout", "send"]
        var modes = ["line", "take"]
        var envFile: String?
        var out = "results"
        var limit: Int?
        var prompt = DictationCleanupPrompt.Variant.full
        var chatURL: URL?
        var chatModel: String?
        var name: String?
        var chatExtra: [String: JSONValue] = [:]
        var temperature: Double? = 0
        var fixturesDir: URL?
        var parallel = 1
        var sections = false
        var sectionContext = false
        init(_ arguments: [String]) throws {
            var rest = arguments[...]
            func list(_ value: String) -> [String] { value.split(separator: ",").map(String.init) }
            while let flag = rest.popFirst() {
                if flag == "--sections" { sections = true; continue }
                if flag == "--section-context" { sections = true; sectionContext = true; continue }
                guard let value = rest.popFirst() else { throw EvalError("\(flag) needs a value") }
                switch flag {
                case "--engines": engines = list(value)
                case "--splits": splits = list(value)
                case "--modes": modes = list(value)
                case "--env-file": envFile = value
                case "--out": out = value
                case "--limit":
                    guard let n = Int(value), n > 0 else { throw EvalError("--limit needs a positive whole number, got \"\(value)\"") }
                    limit = n
                case "--prompt":
                    guard let variant = DictationCleanupPrompt.Variant(rawValue: value) else { throw EvalError("--prompt is full or compact") }
                    prompt = variant
                case "--chat-url":
                    guard let url = URL(string: value), url.scheme != nil, url.host != nil else { throw EvalError("--chat-url needs a full URL, got \"\(value)\"") }
                    chatURL = url
                case "--chat-model": chatModel = value
                case "--name": name = value
                case "--chat-extra":
                    guard case .object(let fields) = try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) else {
                        throw EvalError("--chat-extra must be a JSON object")
                    }
                    chatExtra = fields
                case "--temperature":
                    if value == "none" { temperature = nil } else {
                        guard let t = Double(value), t.isFinite, t >= 0 else { throw EvalError("--temperature needs a number >= 0 or none, got \"\(value)\"") }
                        temperature = t
                    }
                case "--fixtures-dir": fixturesDir = URL(fileURLWithPath: value, isDirectory: true)
                case "--parallel":
                    guard let n = Int(value), n > 0 else { throw EvalError("--parallel needs a positive whole number, got \"\(value)\"") }
                    parallel = n
                default: throw EvalError("unknown option \(flag)")
                }
            }
        }
    }

    // MARK: Engines

    /// The Anthropic key, from the environment or the env file (never printed). `LEGATO_ANTHROPIC_API_KEY` is the
    /// dev-secrets name: an exported `ANTHROPIC_API_KEY` would switch any `claude` started in the checkout to API
    /// billing (jakob-claude #444). The plain name still works for an explicit run.
    static let anthropicKeyNames = ["LEGATO_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY"]

    static func anthropicKey(_ options: Options) throws -> String {
        let env = ProcessInfo.processInfo.environment
        for name in anthropicKeyNames { if let key = env[name], !key.isEmpty { return key } }
        guard let path = options.envFile else { throw EvalError("set LEGATO_ANTHROPIC_API_KEY or pass --env-file") }
        var found: [String: String] = [:]
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            if anthropicKeyNames.contains(name) {
                found[name] = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        for name in anthropicKeyNames { if let key = found[name], !key.isEmpty { return key } }
        throw EvalError("no LEGATO_ANTHROPIC_API_KEY in \(path)")
    }

    /// The engine's name in results and reports: the arm, with the prompt variant when it is not the shipped one.
    static func label(_ engine: String, options: Options) -> String {
        let base = engine == "chat" ? options.name ?? options.chatModel ?? "chat" : engine
        let label = options.prompt == .full || engine == "haiku" || engine == "sonnet" ? base : "\(base)+\(options.prompt.rawValue)"
        return options.sections ? label + "+sections" + (options.sectionContext ? "+context" : "") : label
    }

    static func cleaner(_ engine: String, options: Options, sizes: SizeLog, usage: UsageLog) throws -> any SentenceCleaning {
        switch engine {
        case "haiku", "sonnet":
            let key = try anthropicKey(options)
            let model: ModelChoice = engine == "haiku" ? .haiku : .sonnet
            return SentenceCleanupClient(client: MessagesStream(keyStore: InMemoryAPIKeyStore(apiKey: key)), model: { model })
        case "on-device":
            let model = SystemOnDeviceModel()
            if case .unavailable(let reason) = model.availability { throw EvalError("on-device unavailable: \(reason.text)") }
            // The model's own text is scored; the guard decides what lands.
            return OnDeviceSentenceCleaner(model: model, variant: options.prompt, onPromptSize: { await sizes.add($0) })
        case "chat":
            guard let url = options.chatURL, let model = options.chatModel else { throw EvalError("chat needs --chat-url and --chat-model") }
            return ChatCompletionsCleaner(endpoint: .init(url: url, model: model, temperature: options.temperature, extra: options.chatExtra),
                                          variant: options.prompt, usage: usage)
        default: throw EvalError("unknown engine \(engine)")
        }
    }

    // MARK: Run

    struct RunRecord: Codable {
        var engine: String, mode: String, split: String
        /// The system text the arm read (`full` or `compact`).
        var prompt: String?
        var results: [CleanupCaseResult]
    }

    static func run(_ options: Options) async throws {
        let out = URL(fileURLWithPath: options.out, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var fixtures: [String: [CleanupFixture]] = [:]
        for split in options.splits {
            let all = try CleanupFixtures.load(split, directory: options.fixturesDir)
            fixtures[split] = options.limit.map { Array(all.prefix($0)) } ?? all
        }
        var records: [RunRecord] = []
        let sizes = SizeLog(), usage = UsageLog()
        // On-device latency depends on what else runs (the model shares the GPU and Neural Engine): record the load.
        let loadBefore = loadAverage()
        for engine in options.engines {
            let arm = try cleaner(engine, options: options, sizes: sizes, usage: usage)
            let cleaner: any SentenceCleaning = options.sections ? SectionedCleaner(inner: arm, context: options.sectionContext, usage: usage) : arm
            let name = label(engine, options: options)
            var cold = true
            for split in options.splits {
                // The `send` split is the iPhone's staged send (#316); the others run the Mac's line and take cleanup.
                let modes = split == "send" ? ["send"] : options.modes
                for mode in modes {
                    // The index is the fixture's place in its split, whatever runs in this mode (`prompts` uses the same).
                    let cases = Array((fixtures[split] ?? []).enumerated().filter { $0.element.mode == nil || $0.element.mode == mode })
                    guard !cases.isEmpty else { continue }
                    var slots = [CleanupCaseResult?](repeating: nil, count: cases.count)
                    var next = 0
                    if cold {
                        slots[0] = await finish(await clean(cases[0].element, index: cases[0].offset, mode: mode, with: cleaner, cold: true),
                                                name: name, mode: mode, split: split, usage: usage)
                        cold = false
                        // The app warms at the start of a take; the rest of the run is warm.
                        await cleaner.warmDictation(.line); await cleaner.warmDictation(.send); await cleaner.warmDictationTake()
                        next = 1
                    }
                    // Sequential by default (latency is single-call latency); --parallel N keeps N chat calls in flight.
                    let width = engine == "chat" ? options.parallel : 1
                    await withTaskGroup(of: (Int, CleanupCaseResult).self) { group in
                        func launch() {
                            guard next < cases.count else { return }
                            let slot = next, item = cases[slot]
                            next += 1
                            group.addTask { (slot, await clean(item.element, index: item.offset, mode: mode, with: cleaner, cold: false)) }
                        }
                        for _ in 0..<width { launch() }
                        while let (slot, result) = await group.next() {
                            slots[slot] = await finish(result, name: name, mode: mode, split: split, usage: usage)
                            launch()
                        }
                    }
                    let results = slots.compactMap { $0 }
                    let prompt = engine == "haiku" || engine == "sonnet" ? "full" : options.prompt.rawValue
                    records.append(.init(engine: name, mode: mode, split: split, prompt: prompt, results: results))
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(records).write(to: out.appending(path: "results.json"))
        try guardCheck(records).write(to: out.appending(path: "guard-check.json"))
        let report = markdown(records, sizes: await sizes.all)
            + (options.sections ? "\n" + (await SectionLog.shared.summary) + "\n" : "")
            + "\nLoad average (1 min) at start \(loadBefore), at end \(loadAverage()).\n"
        try Data(report.utf8).write(to: out.appending(path: "report.md"))
        print("\n" + report)
    }

    static func clean(_ fixture: CleanupFixture, index: Int, mode: String, with cleaner: any SentenceCleaning, cold: Bool) async -> CleanupCaseResult {
        let started = ContinuousClock.now
        var output: String?, failure: String?
        // A take waits `DictationTakeLimits.timeout`; the Mac's live sentences and the iPhone's staged send wait 6 s
        // (`DictationPipeline.liveTimeout`) before the raw text stands.
        let timeout = mode == "take" ? DictationTakeLimits.timeout(characters: fixture.input.count) : .seconds(6)
        do {
            switch mode {
            case "take": output = try await cleaner.cleanTake(takeInput(fixture))
            default: output = try await cleaner.clean(lineInput(fixture, index: index, style: mode == "send" ? .send : .line)).text
            }
        } catch {
            failure = describe(error)
        }
        let parts = started.duration(to: .now).components
        let ms = Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
        var accepted = false
        if let output {
            switch mode {
            case "take": accepted = DictationTakeGuard.accepts(raw: fixture.input, cleaned: output)
            case "send": accepted = DictationCleanupGuard.accepts(raw: fixture.input, cleaned: output, style: .send)
            default: accepted = DictationCleanupGuard.accepts(raw: fixture.input, cleaned: output, style: .line)
            }
        }
        let landed = accepted ? output ?? fixture.input : fixture.input
        let languageKept = output.map { DictationCleanupGuard.keepsLanguage(raw: fixture.input, cleaned: $0) }
        let prefaced = output.map { DictationCleanupGuard.addsPreface(raw: fixture.input, cleaned: $0) }
        let timeoutMs = Int(timeout.components.seconds * 1000)
        return .init(fixture: fixture.name, language: fixture.language, input: fixture.input, output: output, landed: landed,
                     guardAccepted: accepted, languageKept: languageKept, prefaced: prefaced, failure: failure,
                     latencyMs: ms, cold: cold, overTimeout: ms > timeoutMs, score: CleanupScorer.score(output: landed, fixture: fixture))
    }

    /// A finished call: its token counts attached and one progress line (fixture names only, never text).
    static func finish(_ result: CleanupCaseResult, name: String, mode: String, split: String, usage: UsageLog) async -> CleanupCaseResult {
        var result = result
        result.usage = await usage.take("eval-\(result.fixture)")
        let mark = result.failure.map { "FAILED(\($0))" } ?? (result.guardAccepted ? "ok" : "REJECTED")
        print("\(name) \(mode) \(split) \(result.fixture): \(result.latencyMs) ms \(mark)")
        return result
    }

    /// What every engine is asked for a fixture, in line (or send) and take mode.
    static func lineInput(_ fixture: CleanupFixture, index: Int, style: DictationCleanupStyle) -> SentenceCleanupInput {
        .init(sentenceID: "eval-\(fixture.name)", sequence: index, text: fixture.input, vocabulary: fixture.vocabulary, dictation: .init(style: style))
    }
    static func takeInput(_ fixture: CleanupFixture) -> DictationTakeInput {
        .init(takeID: "eval-\(fixture.name)", text: fixture.input, vocabulary: fixture.vocabulary)
    }

    // MARK: Prompts

    /// One JSON line per fixture and mode: the system and user messages the chat arm sends (`ChatCompletionsCleaner`),
    /// for fine-tuning data that matches inference exactly (`scripts/dev/cleanup-train`).
    static func prompts(_ options: Options) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lines: [String] = []
        for split in options.splits {
            for (index, fixture) in try CleanupFixtures.load(split, directory: options.fixturesDir).enumerated() {
                for mode in options.modes where fixture.mode == nil || fixture.mode == mode {
                    let prompt = mode == "take" ? try ChatCompletionsCleaner.prompt(take: takeInput(fixture), variant: options.prompt)
                        : try ChatCompletionsCleaner.prompt(line: lineInput(fixture, index: index, style: .line), variant: options.prompt)
                    let row = ["split": split, "fixture": fixture.name, "mode": mode, "prompt": options.prompt.rawValue,
                               "system": prompt.system, "user": prompt.user]
                    lines.append(String(decoding: try encoder.encode(row), as: UTF8.self))
                }
            }
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: options.out))
        print("\(lines.count) prompts (\(options.prompt.rawValue)) written")
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? OnDeviceCleanupError { return "onDevice.\(error.code)" }
        if let error = error as? SentenceCleanupError { return "\(error)" }
        if let error = error as? ChatCompletionsError { return "\(error)" }
        if let error = error as? URLError { return "url\(error.code.rawValue)" }
        if let error = error as? MessagesStreamError {
            if case .http(let status, _) = error { return "http\(status)" }
            return "\(error)".prefix(40).description
        }
        return String(describing: type(of: error))
    }

    /// The shape `cleanupEvalOutputsPassTheGuard` (LegatoAgentTests) reads with `LEGATO_CLEANUP_EVAL_RESULTS`.
    static func guardCheck(_ records: [RunRecord]) throws -> Data {
        var samples: [String: [String: Any]] = [:]
        for record in records {
            for result in record.results {
                guard let output = result.output else { continue }
                var entry = samples[result.fixture] ?? ["sample": ["text": result.input], "outputs": [String: Any]()]
                var outputs = entry["outputs"] as? [String: Any] ?? [:]
                outputs["\(record.mode):\(record.engine)"] = ["text": output]
                entry["outputs"] = outputs
                samples[result.fixture] = entry
            }
        }
        return try JSONSerialization.data(withJSONObject: ["samples": samples], options: [.prettyPrinted, .sortedKeys])
    }

    static func markdown(_ records: [RunRecord], sizes: [OnDevicePromptSize]) -> String {
        func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0 * 100) } ?? "–" }
        var lines = [
            "| engine | mode | split | n | pass | must-contain | violations | guard rejected | failed | language kept | lead-ins | WER | cased WER | p50 ms | p95 ms | cold ms | over timeout |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
        ]
        for record in records {
            let s = CleanupSummary(record.results)
            lines.append("| \(record.engine) | \(record.mode) | \(record.split) | \(s.fixtures) | \(s.passed) | \(percent(s.mustContainRecall)) "
                + "| \(s.violations) | \(s.guardRejections) | \(s.failures) | \(percent(s.languageKept)) | \(s.prefaced) "
                + "| \(percent(s.wer)) | \(percent(s.casedWer)) | \(s.p50Ms) | \(s.p95Ms) | \(s.coldMs.map(String.init) ?? "–") | \(s.overTimeout) |")
        }
        // Per engine and speaker language over every mode and split: the German result the keyboard spike flagged.
        lines += ["", "| engine | language | calls | pass | must-contain | language kept | lead-ins | guard rejected | failed |",
                  "|---|---|---|---|---|---|---|---|---|"]
        var engines: [String] = []
        for record in records where !engines.contains(record.engine) { engines.append(record.engine) }
        for engine in engines {
            let all = records.filter { $0.engine == engine }.flatMap(\.results)
            for language in ["de", "en", "mixed", "-"] {
                let rows = all.filter { $0.language == language }
                guard !rows.isEmpty else { continue }
                let s = CleanupSummary(rows)
                lines.append("| \(engine) | \(language) | \(s.fixtures) | \(s.passed) | \(percent(s.mustContainRecall)) | \(percent(s.languageKept)) "
                    + "| \(s.prefaced) | \(s.guardRejections) | \(s.failures) |")
            }
        }
        // Failed cases: the required terms missed and the forbidden terms present, per engine (fixture terms).
        var failedLines: [String] = []
        for engine in engines {
            for record in records where record.engine == engine {
                for result in record.results where !result.score.passed {
                    let missed = result.score.missed ?? [], hit = result.score.violations
                    guard !missed.isEmpty || !hit.isEmpty else { continue }
                    var parts: [String] = []
                    if !missed.isEmpty { parts.append("missed " + missed.map { "`\($0)`" }.joined(separator: ", ")) }
                    if !hit.isEmpty { parts.append("violated " + hit.map { "`\($0)`" }.joined(separator: ", ")) }
                    failedLines.append("- \(engine) \(record.split)/\(record.mode) `\(result.fixture)`: " + parts.joined(separator: "; "))
                }
            }
        }
        if !failedLines.isEmpty { lines += ["", "Failed terms (missed must-contain, violated must-not):"] + failedLines }
        // Chat-completions arms: the server's token counts (Bedrock bills these; prices are in the research doc).
        let counted = records.filter { $0.results.contains { $0.usage != nil } }
        if !counted.isEmpty {
            lines += ["", "| engine | mode | split | calls with usage | prompt tokens | cached prompt tokens | completion tokens | thinking dropped | cut at max_tokens |",
                      "|---|---|---|---|---|---|---|---|---|"]
            for record in counted {
                let used = record.results.compactMap(\.usage)
                func sum(_ key: KeyPath<CallUsage, Int?>) -> Int { used.compactMap { $0[keyPath: key] }.reduce(0, +) }
                let cached = used.contains { $0.cachedTokens != nil } ? String(sum(\.cachedTokens)) : "–"
                lines.append("| \(record.engine) | \(record.mode) | \(record.split) | \(used.count) | \(sum(\.promptTokens)) | \(cached) "
                    + "| \(sum(\.completionTokens)) | \(used.filter(\.thought).count) | \(used.filter { $0.finishReason == "length" }.count) |")
            }
        }
        if !sizes.isEmpty {
            lines.append("")
            lines.append("On-device prompt sizes (instructions + prompt + schema; reply reserved separately), tokens:")
            for kind in Set(sizes.map(\.kind)).sorted() {
                let rows = sizes.filter { $0.kind == kind }
                let prompt = rows.map(\.promptTokens).sorted(), total = rows.map { $0.promptTokens + $0.replyTokens }.sorted()
                lines.append("- \(kind): prompt p50 \(CleanupSummary.percentile(prompt, 0.5)), max \(prompt.last ?? 0); prompt + reply max \(total.last ?? 0) of \(rows.first?.contextSize ?? 0); "
                    + "\(rows.filter(\.droppedContext).count) dropped context, \(rows.filter { !$0.fits }.count) did not fit; "
                    + (rows.allSatisfy(\.measured) ? "counted by the model" : "estimated"))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Prompt size

    /// The on-device prompt at its fullest as the app builds it: five recent takes, 600 characters of field text,
    /// 40 vocabulary terms and three reviewed examples; lines with two previous lines. Counted by the model.
    static func promptSize(_ options: Options) async throws {
        let model = SystemOnDeviceModel()
        let onDevice = OnDeviceSentenceCleaner(model: model, variant: options.prompt)
        let vocabulary = (1...40).map { "Term\($0)" }
        let examples = (1...3).map { CleanupPersonalization.Example(before: "legato app number \($0) is ready", after: "Legato app #\($0) is ready.") }
        let context = CleanupPersonalization(vocabulary: vocabulary, examples: examples)
        let field = String(String(repeating: "Wir haben das gestern besprochen und die Punkte notiert. ", count: 12).suffix(600))
        let take = "also ich wollte noch sagen dass wir das release auf donnerstag verschieben und die tests vorher laufen lassen"
        let recent = (1...5).map { _ in RecentTake(raw: take, cleaned: "Also, ich wollte noch sagen, dass wir das Release auf Donnerstag verschieben.", wasCleaned: true, date: .now) }
        var rows: [String] = ["context window: \(model.contextSize) tokens",
                              "Prompt tokens as the on-device model reads them (instructions with its final rules, prompt, schema; the reply is reserved on top):"]
        for (name, style) in [("line", DictationCleanupStyle.line), ("send", .send)] {
            let empty = onDevice.adapted(try DictationCleanupPrompt.line(
                .init(sentenceID: "s", sequence: 0, text: take, vocabulary: [], dictation: .init(style: style)), context: .init(), variant: options.prompt))
            let full = onDevice.adapted(try DictationCleanupPrompt.line(.init(sentenceID: "s", sequence: 0, text: take, vocabulary: vocabulary,
                dictation: .init(previousLines: [take, take], textBeforeCursor: field, style: style)), context: context, variant: options.prompt))
            let a = await model.lineTokens(instructions: empty.system, prompt: empty.user)
            let b = await model.lineTokens(instructions: full.system, prompt: full.user)
            rows.append("\(name): bare \(a.tokens), two previous lines + field + personalization \(b.tokens) (\(b.measured ? "counted" : "estimated"))")
        }
        let bare = onDevice.adapted(try DictationCleanupPrompt.take(.init(takeID: "t", text: take), context: .init(), variant: options.prompt))
        let full = onDevice.adapted(try DictationCleanupPrompt.take(
            .init(takeID: "t", text: take, vocabulary: vocabulary, recentTakes: recent, textBeforeCursor: field), context: context, variant: options.prompt))
        let a = await model.takeTokens(instructions: bare.system, prompt: bare.user)
        let b = await model.takeTokens(instructions: full.system, prompt: full.user)
        rows.append("take: bare \(a.tokens), five recent takes + field + personalization \(b.tokens) (\(b.measured ? "counted" : "estimated"))")

        // How long a take may be: the app's own fitting (`OnDeviceSentenceCleaner`) over growing German takes with the
        // full rolling context and personalization; the model only counts, it generates nothing.
        rows.append("Take length sweep (full context + personalization; the app's fitting decides):")
        let counter = CountingOnlyModel(model)
        let sentence = "also wir haben heute im team besprochen dass das release auf donnerstag verschoben wird und die tests vorher laufen. "
        for characters in stride(from: 500, through: 8000, by: 500) {
            let text = String(String(repeating: sentence, count: characters / sentence.count + 1).prefix(characters))
            let sizes = SizeLog()
            let cleaner = OnDeviceSentenceCleaner(model: counter, personalization: { _ in context }, variant: options.prompt,
                                                  onPromptSize: { await sizes.add($0) })
            var outcome: String
            do {
                _ = try await cleaner.cleanTake(.init(takeID: "t", text: text, vocabulary: vocabulary, recentTakes: recent, textBeforeCursor: field))
                let last = await sizes.all.last
                outcome = last?.droppedContext == true ? "fits without rolling context" : "fits"
                if let last { outcome += " (prompt \(last.promptTokens) + reply \(last.replyTokens) of \(last.contextSize), \(last.measured ? "counted" : "estimated"))" }
            } catch OnDeviceCleanupError.contextTooLarge {
                outcome = "too large: raw transcript"
            }
            rows.append("- \(characters) characters: \(outcome)")
        }
        let report = rows.joined(separator: "\n") + "\n"
        print(report)
        let out = URL(fileURLWithPath: options.out, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data(report.utf8).write(to: out.appending(path: "prompt-size.txt"))
    }
}

func loadAverage() -> String {
    var loads = [Double](repeating: 0, count: 3)
    return getloadavg(&loads, 3) > 0 ? String(format: "%.1f", loads[0]) : "?"
}

/// Apple's model for counting only: availability, window and token counts are the system's; a request returns its
/// input unchanged without generating (the prompt-size sweep exercises the cleaner's fitting, not the model).
struct CountingOnlyModel: OnDeviceLanguageModel {
    let base: SystemOnDeviceModel
    init(_ base: SystemOnDeviceModel) { self.base = base }
    var availability: OnDeviceCleanupAvailability { base.availability }
    var contextSize: Int { base.contextSize }
    func lineTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount { await base.lineTokens(instructions: instructions, prompt: prompt) }
    func takeTokens(instructions: String, prompt: String) async -> OnDeviceTokenCount { await base.takeTokens(instructions: instructions, prompt: prompt) }
    func cleanLine(instructions: String, prompt: String, maximumResponseTokens: Int) async throws -> String { "counted" }
    func streamTake(instructions: String, prompt: String, maximumResponseTokens: Int) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { $0.yield("counted"); $0.finish() }
    }
    func prewarm(instructions: String) {}
}

actor SizeLog {
    private(set) var all: [OnDevicePromptSize] = []
    func add(_ size: OnDevicePromptSize) { all.append(size) }
}

struct EvalError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

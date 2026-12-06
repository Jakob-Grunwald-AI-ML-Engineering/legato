// swift-tools-version: 6.2
// The dictation cleanup eval (#228): fixed fixtures through Claude Haiku and Sonnet (the app's real
// `SentenceCleanupClient`), Apple's on-device model (`LegatoOnDevice`, kept here as an eval arm only: it does not ship)
// and any OpenAI-compatible chat-completions endpoint (local MLX models via `serve-local.sh`, Bedrock-hosted open-weight
// teachers via `bedrock-bridge.py`). A package of its own so neither CI nor the root build compiles it. From this
// directory:
//
//   swift build -c release
//   .build/release/cleanup-eval run [--engines haiku,sonnet,on-device,chat] [--splits dev,heldout,send] [--modes line,take]
//                                   [--prompt full|compact] [--env-file PATH-TO/.env] [--out DIR] [--limit N]
//                                   [--chat-url URL --chat-model ID --name LABEL --chat-extra JSON --temperature T|none]
//                                   [--fixtures-dir DIR] [--parallel N]
//   .build/release/cleanup-eval prompt-size [--prompt full|compact] [--out DIR]
//   .build/release/cleanup-eval prompts --splits S --fixtures-dir DIR [--prompt full|compact] --out FILE.jsonl
//
// `--fixtures-dir` reads private splits (`<split>.jsonl`) such as the fine-tuning pilot's eval sets
// (scripts/dev/cleanup-train); `prompts` exports the chat arm's exact messages as training prompts.
//
// Claude engines read LEGATO_ANTHROPIC_API_KEY, else ANTHROPIC_API_KEY (environment or --env-file; live calls on that key, a few cents per run).
// `dev` and `heldout` are the 48 fixtures with must/must-not terms and a reference; `send` is #316's 30 synthetic
// samples (`samples.json`) through the staged-send prompt. Writes results.json, report.md and guard-check.json (read by
// `cleanupEvalOutputsPassTheGuard` with LEGATO_CLEANUP_EVAL_RESULTS). Results and method: docs/research/local-cleanup.md.
import PackageDescription

let package = Package(
    name: "CleanupEval",
    platforms: [.macOS(.v26)],
    dependencies: [.package(name: "LegatoKit", path: "../../..")],
    targets: [
        .target(name: "LegatoOnDevice", dependencies: [.product(name: "LegatoAgent", package: "LegatoKit")]),
        .executableTarget(name: "cleanup-eval", dependencies: [
            "LegatoOnDevice",
            .product(name: "LegatoAgent", package: "LegatoKit"),
            .product(name: "LegatoClaude", package: "LegatoKit"),
            .product(name: "LegatoRoom", package: "LegatoKit"),
        ]),
        .testTarget(name: "CleanupEvalTests", dependencies: ["cleanup-eval", .product(name: "LegatoAgent", package: "LegatoKit")]),
        .testTarget(name: "LegatoOnDeviceTests", dependencies: ["LegatoOnDevice", .product(name: "LegatoAgent", package: "LegatoKit")]),
    ],
    swiftLanguageModes: [.v6]
)

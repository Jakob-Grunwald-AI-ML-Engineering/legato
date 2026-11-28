// swift-tools-version: 6.2
// The dictation cleanup eval (#228): the app's real cleaners (Claude Haiku and Sonnet through `SentenceCleanupClient`,
// Apple's on-device model through `OnDeviceSentenceCleaner`) over fixed fixtures. A package of its own so neither CI nor
// the root build compiles it. Run it from this directory:
//
//   swift build -c release
//   .build/release/cleanup-eval run [--engines haiku,sonnet,on-device] [--splits dev,heldout,send] [--modes line,take]
//                                   [--env-file PATH-TO/.env] [--out DIR] [--limit N]
//   .build/release/cleanup-eval prompt-size [--out DIR]
//
// Claude engines read ANTHROPIC_API_KEY (environment or --env-file; live calls on that key, a few cents per run).
// `dev` and `heldout` are the 48 fixtures with must/must-not terms and a reference; `send` is #316's 30 synthetic
// samples (`samples.json`) through the staged-send prompt. Writes results.json, report.md and guard-check.json (read by
// `cleanupEvalOutputsPassTheGuard` with LEGATO_CLEANUP_EVAL_RESULTS). Results and method: docs/research/local-cleanup.md.
import PackageDescription

let package = Package(
    name: "CleanupEval",
    platforms: [.macOS(.v26)],
    dependencies: [.package(name: "LegatoKit", path: "../../..")],
    targets: [
        .executableTarget(name: "cleanup-eval", dependencies: [
            .product(name: "LegatoAgent", package: "LegatoKit"),
            .product(name: "LegatoClaude", package: "LegatoKit"),
            .product(name: "LegatoOnDevice", package: "LegatoKit"),
        ], path: "Sources"),
        .testTarget(name: "CleanupEvalTests", dependencies: ["cleanup-eval", .product(name: "LegatoAgent", package: "LegatoKit")], path: "Tests"),
    ],
    swiftLanguageModes: [.v6]
)

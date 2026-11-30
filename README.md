# Legato

Open-source, on-device dictation and meeting notes for iOS and macOS.

- Streaming transcription, fully offline (Apple SpeechTranscriber, FluidAudio: Parakeet / Nemotron)
- Mixed German/English in one utterance
- Background audio keeps playing while you dictate
- iOS: Action Button / Control Center trigger, dictation and Magic in the custom keyboard; companion tabs for History, Meetings and Settings
- macOS: menu-bar app, [near-caret dictation and Magic](docs/mac-field-magic.md), global shortcuts, meeting notes (Soniox transcript with speakers from system audio + mic, Claude summary) in a Meetings window with client/project filing
- Summaries: Apple Foundation Models, local MLX, or Claude (opt-in)

On Mac, dictation stays in a floating draft until you insert it. See [Dictation, Magic and the iOS companion](docs/composer.md) for current runtime ownership and historical-session recovery.

Licensed under Apache-2.0.

## Third-party models

- **Voice model** (Reduce background voices, meeting speakers): ReDimNet2-B3 multilingual from [PalabraAI/redimnet2](https://github.com/PalabraAI/redimnet2), converted to Core ML by `scripts/dev/voice-model-convert.py` and downloaded on first setup. The weights are MIT-licensed; their training data includes VoxBlink2 (CC BY-NC-SA 4.0), so treat the model as for non-commercial use.

## Validation and merging

Run `scripts/ci/test.sh` locally on the final candidate before enqueueing a PR. It runs the shell checks, full Swift package tests, and unsigned iOS and macOS app builds. Record the revision, toolchain and result; revalidate affected work if the candidate changes.

`main` remains protected by the merge queue. The required Ubuntu `gate` check on PRs and merge groups reports this local-validation policy; it does not execute or verify the tests and builds. Wait for the queue to finish and confirm the PR is merged. Release and shipping workflows on `live` are separate.

## Build caches

`scripts/e2e/ios-sim.sh` keeps its builds under `~/Library/Caches/legato` (`LEGATO_CACHE_DIR`): SwiftPM clones shared by every worktree, one fixed DerivedData per build target (`derived/{gate,mac,ios-sim,ios-device}`) reused by every worktree, and sweeps stale `legato-e2e.*` temp dirs of killed runs. `scripts/dev/prune-build-caches.sh` lists (dry run) or, with `--delete`, removes all other Legato build output.

## Cleanup eval

`scripts/dev/cleanup-eval/` is a Swift package of its own (neither CI nor the root build compiles it) that sends fixtures through a dictation-cleanup engine (Claude Haiku/Sonnet, Apple's on-device model, local or Bedrock models) and reports quality and latency. Usage, a cheap first run and warnings: [scripts/dev/cleanup-eval/README.md](scripts/dev/cleanup-eval/README.md). Results: [docs/research/local-cleanup.md](docs/research/local-cleanup.md).

## Local cleanup pilot (optional)

Debug iPhone builds can carry a third cleanup engine, "Local (pilot)": a fine-tuned Gemma 4 E2B through llama.cpp on the phone's CPU. It is opt-in through a git-ignored `Apps/iOS/Config/LocalLlama.xcconfig`; without it the app builds as usual. Setup (llama.cpp build, model conversion, copying the files to the phone): [scripts/dev/local-llama.md](scripts/dev/local-llama.md).

## Device debugging

`scripts/device/ctl.sh` drives a Debug build on a physical iPhone without taps (run it without arguments for the usage). A bridge in the app (`Apps/iOS/App/Debug/DebugBridge.swift`, `LEGATO_INTERNAL` builds; Debug starts it at launch, TestFlight-internal builds with `-LegatoDebugBridge YES`) polls `Library/Caches/debug-bridge/inbox/` every 0.5 s while the process lives, runs each `{id, command, args}` file on the main actor and appends `{ts, id, event, ...}` lines to `Library/Caches/debug-bridge/log.jsonl`.

```sh
scripts/device/ctl.sh build && scripts/device/ctl.sh install
scripts/device/ctl.sh launch -LegatoFakeEngine "hello world"   # the e2e launch flags work unchanged
id=$(scripts/device/ctl.sh send state) && scripts/device/ctl.sh wait "$id"
scripts/device/ctl.sh background; scripts/device/ctl.sh send toggle
```

Commands: `ping`, `commands`, `state`, `set-setting <key> <value>` (the app's own settings keys only; values are never logged), and in Debug builds every simulator e2e command (`E2E.commands`), routed through the same `runE2E`. Other code adds commands with `DebugBridge.register(_:handler:)`. Limits: the phone must be unlocked for launch and file copies; the real keyboard extension and locking the phone cannot be driven.

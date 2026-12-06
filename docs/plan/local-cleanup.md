# On-device dictation cleanup (#228)

## Revision, 2026-11-28: benchmark and fine-tuning pilot, no shipping

Apple's model measured far below Haiku (21.7% vs 72.9% must-contain on lines, p50 11.7 s on the M1 Pro), so on-device cleanup does not ship. This bundle now:

1. Removes on-device cleanup from the apps, Settings and the router. `LegatoOnDevice` survives only as a cleanup-eval arm. The groundwork stays: shared prompt assembly, the language and lead-in guards, the iPhone Magic-key fix, the Swift eval, and the research notes.
2. Adds a chat-completions arm to the eval for local models (`mlx_lm.server`, pinned, run via `uv`) and for Bedrock-hosted teachers, plus a compact-prompt variant owned next to the shipping prompts.
3. Benchmarks the eight shortlisted small models from `docs/research/local-models-landscape.md`, each with the full and the compact prompt, plus Apple's model on the compact prompt. Disk is tight (~19 GB free), so each model is downloaded, run and deleted in turn.
4. Benchmarks large open-weight teachers on Jakob's personal AWS Bedrock (`eu-central-1`) against Haiku. Claude and OpenAI outputs are never used as training data (see the licence notes in `local-fine-tuning.md`).
5. Runs a LoRA pilot: about 500 synthetic DE/EN/mixed inputs, cleaned by the best teacher and filtered by the guards, with no eval fixture leaking into training. MLX-LM LoRA on the best ~2B model, then the eval re-runs base against tuned, the teacher and Haiku.
6. Records results and a recommendation in `docs/research/local-cleanup.md` and `docs/research/local-fine-tuning.md`.

Everything runs headless on the Mac; there is no interactive testing on the real Mac. The sections below are the original plan, superseded where they conflict with this revision.

Dictation cleanup gains an opt-in on-device engine, Apple's on-device language model (Foundation Models), next to Claude Haiku and Sonnet on the Mac and the iPhone. Cloud cleanup stays the default; on-device is never a silent replacement.

## Goal and scope

- One cleanup-engine setting, shared by Mac and iPhone: `haiku` (default), `sonnet`, `on-device`.
- An on-device `SentenceCleaning` conformer for line and take cleanup, built on the same prompt assembly and output guards as the Claude path.
- A cleanup-model picker on the Mac (none exists today) and an on-device option on the iPhone, each showing when on-device is unavailable and why.
- A Swift cleanup eval that runs the real cleanup code over fixed fixtures against Haiku, Sonnet and on-device, measuring quality and latency. It replaces `scripts/dev/cleanup-eval/eval.py`.
- A measured go/no-go on calling the on-device model from the iPhone keyboard extension.

Done when on-device cleanup works end to end in the Mac and iPhone apps, the eval reports measured numbers for all three engines, and `docs/research/local-cleanup.md` records results and the keyboard verdict.

Out of scope: local speech recognition, on-device Magic and spoken instructions (`InstructionRunner`), MLX or Core ML (ANEMLL) runtimes in the apps, and the Metal background guard (no Metal runs in-process). MLX Qwen3-1.7B may be measured as an eval arm outside the app build; shipping it is a later decision with its own CI-budget plan.

## Decisions and constraints

- Runtime: Foundation Models (`SystemLanguageModel.default`). No package dependencies, no added build time. Measured available on the M1 Pro, macOS 26.6.2, with `de` and `en` among supported languages.
- Unavailable or failed on-device cleanup inserts the raw transcript and shows a notice. It never falls back to a cloud call.
- Stored setting values `haiku` and `sonnet` keep their meaning; existing users see no change.
- `ModelChoice` stays the Claude model enum (it carries thinking parameters). The cleanup-engine choice is its own owner that wraps it.
- The 10-minute CI budget is unchanged; nothing added here compiles third-party code.

## Owners and measurements

- Setting: `DictationSendSetting.cleanupModel*` (`Sources/LegatoAppServices/DictationSendSetting.swift`) becomes the cleanup-engine owner; Mac and iPhone Settings and the pipeline read only it.
- Prompt text: `PromptLayers` and `Sources/LegatoAgent/Prompts/*.md`. The user/system message assembly inside `SentenceCleanupClient.request` is extracted first so both engines share it; Claude's request bytes stay identical (unit-tested).
- Output validation: the existing identity/text validation in `SentenceCleanupClient` plus `DictationCleanupGuard` / `DictationTakeGuard`; the on-device engine reuses them, no second copy.
- Seam: `SentenceCleaning`. Engine routing happens once, where the pipeline builds its cleaner.
- Magic-model keys: iPhone Settings writes `microphone.liveModel` / `microphone.personalPrompt` while `ComposerWritingSettings` reads `composer.*`; Settings moves onto the owner's constants.
- Measure, on the M1 Pro and the paired iPhone 17: prompt size versus the on-device context window (with five rolling-context takes and personalization), cold and warm latency per engine, eval quality per engine, the keyboard extension's footprint at rest and while calling the model. Haiku's baseline is measured first. Anything not measured is labelled an estimate.

## Implementation tasks

1. Cleanup-engine setting (owner, stored values, availability state) and the iPhone Magic key fix. Files: `Sources/LegatoAppServices/DictationSendSetting.swift`, `Sources/LegatoAgent/ModelChoice.swift`, iPhone `SettingsView.swift`.
2. Extract cleanup prompt assembly from `SentenceCleanupClient`. Files: `Sources/LegatoAgent/`.
3. On-device cleaner target (Foundation Models): line cleanup via guided generation, take cleanup with streaming, warm-up, context-window check, typed errors mapped to the raw-transcript notice. Routing in `DictationPipeline` / app wiring. Depends on 1–2.
4. Settings UI: Mac cleanup-model picker, iPhone on-device option, unavailable reason. Follows `ui:collaborative-ui-design`. Depends on 1.
5. Swift cleanup eval with fixtures and scorer from `backup/main-before-slimming-2026-10-30` (`Tests/LegatoPostProcessingTests/Fixtures/cleanup`, `Eval/CleanupScorer.swift`), running the real cleaners; retire `eval.py`. Depends on 2–3.
6. Keyboard extension spike on the iPhone 17 (independent): footprint at rest and during an on-device call; verdict. Spike code stays out of the shipping targets.
7. `docs/research/local-cleanup.md`, docs touched by the setting, `docs/implementation/selected-model-resources.md` corrected.

## Checks and environment

- Small unit tests: setting parse and defaults, Claude request bytes unchanged after extraction, on-device error mapping. Full `scripts/ci/test.sh` once on the final candidate.
- Live Haiku/Sonnet eval calls run on Jakob's keys (standing approval); keys come from dev-secrets (set `legato/default`, loaded by the tracked `.envrc`).
- No interactive or live testing on Jakob's real Mac. The on-device path is proven headless (eval, gated tests); Mac UI checks run in a Tart macOS VM, where Apple Intelligence is likely unavailable (the unavailable path). iPhone work follows the repo's device handback rules.
- Evidence stays labelled: simulator, signed build, Mac live, physical phone.

## What to tell the UAT agent

Dictation cleanup can now run on-device with Apple's model. Choose it in Settings on the Mac (new cleanup-model picker) or the iPhone, then dictate German, English and mixed text and compare with Haiku. With Apple Intelligence unavailable, on-device cleanup shows why and inserts the raw transcript instead. Live Soniox and Claude calls are permitted; return observed behaviour, latency felt, friction and screenshots, labelled by surface.

## Landing

Agent UAT, fixes, one PR to `main` through the merge queue, verify `MERGED`, update #228 and its board status. Then promote `main` to `live` with Jakob's short human checklist (approved for after this bundle), and wrap up.

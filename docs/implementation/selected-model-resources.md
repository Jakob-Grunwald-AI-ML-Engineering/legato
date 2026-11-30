# Model resources

What Legato loads, where it runs and when it warms up. Corrected for #228 (2026-11-28); the earlier version of this page described the pre-slimming app (downloadable Core ML and MLX cleanup models, Apple Speech, FluidAudio recognizers, a resource-retention owner). None of that ships any more; it stays readable on `backup/main-before-slimming-2026-10-30`.

## Speech

Soniox transcribes in the cloud (`LegatoSoniox`); no speech model runs on the device. The connection is held warm while the app runs and a key exists.

## Dictation cleanup

Claude cleans dictation (`SentenceCleanupClient`): Haiku 5.5 or Sonnet 5.5 over the Messages API with the user's key. `DictationSendSetting.cleanupModel` (`dictation.cleanupModel`: `haiku` by default, `sonnet`) chooses the model; iPhone Settings writes it ("Dictation cleanup model", App Group), and the pipeline reads it per request, so a change applies to the next sentence. On the Mac, Magic cleans the draft with the writing model. Warm-up writes the dictation prompt into Anthropic's prompt cache (1-hour TTL) at the start of a take.

The prompt assembly (`DictationCleanupPrompt`, the prompts in `Sources/LegatoAgent/Prompts/`) and the output checks (`DictationCleanupValidation`, then `DictationCleanupGuard` / `DictationTakeGuard`, which also reject a changed language or a lead-in) are shared with the cleanup eval's other arms. No local model cleans in the apps: Apple's on-device model was measured too slow and too weak on the M1 Pro and survives only as an eval arm (`scripts/dev/cleanup-eval`, target `LegatoOnDevice`), next to small open-weight models served through MLX. Results: [docs/research/local-cleanup.md](../research/local-cleanup.md).

## Voice identity

"Reduce background voices" downloads one Core ML speaker-embedding model (ReDimNet2-B3 multilingual, front end included, from the `voice-model-redimnet2-b3-v1` release of this repository; `Sources/LegatoVoiceIdentity/ModelAssets.json`: exact file list, release asset and SHA-256 per file) on first setup, verifies it and keeps it on the device. It runs on the CPU. Only the voice profile is stored, not the recording. A voice saved with the earlier CAM++ model is updated from Settings ("Update voice"), which rebuilds it from kept recordings. Licence: [Third-party models](../../README.md#third-party-models).

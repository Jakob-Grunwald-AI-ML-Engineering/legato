# Model resources

What Legato loads, where it runs and when it warms up. Corrected for #228 (2026-11-28); the earlier version of this page described the pre-slimming app (downloadable Core ML and MLX cleanup models, Apple Speech, FluidAudio recognizers, a resource-retention owner). None of that ships any more; it stays readable on `backup/main-before-slimming-2026-10-30`.

## Speech

Soniox transcribes in the cloud (`LegatoSoniox`); no speech model runs on the device. The connection is held warm while the app runs and a key exists.

## Dictation cleanup

One setting chooses the engine: `DictationSendSetting.cleanupEngine` (`dictation.cleanupModel`: `haiku` by default, `sonnet`, `on-device`; the Mac's standard defaults, the iPhone's App Group). Mac Settings (Writing, "Magic cleanup": Claude with the writing model, or on-device) and iPhone Settings (Dictation, "Dictation cleanup model": Haiku, Sonnet or on-device) write it; `DictationCleanupRouter` reads it per request, so a change applies to the next sentence. On the Mac, dictation lands in the composer and is cleaned when Magic cleans the draft: with on-device chosen that plain cleanup runs on-device, while drafting from spoken instructions and the composer's copyedit always use Claude.

- **Claude** (`SentenceCleanupClient`): Haiku 5.5 or Sonnet 5.5 over the Messages API with the user's key. Warm-up writes the dictation prompt into Anthropic's prompt cache (1-hour TTL) at the start of a take.
- **On-device** (`OnDeviceSentenceCleaner`, target `LegatoOnDevice`): Apple's system language model through Foundation Models (`SystemLanguageModel.default`), a system framework: nothing is downloaded or bundled by Legato, and the model's residency belongs to the OS. It needs Apple Intelligence on an eligible device; Settings shows why it is unavailable (turned off, device not eligible, model still downloading). Each request uses a fresh session; warm-up (`prewarm`) at the start of a take loads the model and the instructions into one session that the next request with those instructions takes. Lines and takes use guided generation (the model fills only a text field, so it cannot wrap the text in a lead-in; identity stays with the caller); a take streams that field as it grows. The instructions end with an explicit rule to keep the speaker's language and return bare text, and the shared guards reject a changed language or a lead-in, so the raw transcript lands instead. Prompt and reply must fit the 4096-token context window: the rolling context goes first, and a prompt that still does not fit is not sent.
- **When on-device cannot clean** (unavailable, guardrail, context too large, unsupported language, rate limited, assets gone, any other failure): the raw transcript lands and a notice says why (the Mac's dictation pill, the iPhone keyboard's word row). It is not retried and never falls back to Claude.

Both engines share the prompt assembly (`DictationCleanupPrompt`, the prompts in `Sources/LegatoAgent/Prompts/`) and the output checks (`DictationCleanupValidation`, then `DictationCleanupGuard` / `DictationTakeGuard`). Measured quality, latency and prompt size: [docs/research/local-cleanup.md](../research/local-cleanup.md).

The keyboard extension does not link `LegatoOnDevice`; the iPhone app process cleans and the keyboard talks to it over the App Group. Whether the extension could call the model itself: [docs/research/keyboard-local-model.md](../research/keyboard-local-model.md).

## Voice identity

"Reduce background voices" downloads one Core ML speaker-embedding model (CAM++, `Sources/LegatoVoiceIdentity/ModelAssets.json`: pinned revision, exact file list, SHA-256 per file) on first setup, verifies it and keeps it on the device. Only the voice profile is stored, not the recording.

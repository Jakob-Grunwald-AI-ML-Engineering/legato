# Gemma 4 E2B cleanup on the Neural Engine (spike)

Question: can the fine-tuned cleanup model (Gemma 4 E2B + the private n1000 LoRA) run through Core ML on the iPhone's
Neural Engine, and is it faster than llama.cpp on the CPU? Findings: [docs/research/ane-cleanup.md](../../docs/research/ane-cleanup.md#gemma-4-e2b-on-core-ml-2026-11-29).

Nothing here holds weights, adapters, converted models or dictation text. Work files live in
`~/Library/Caches/legato/spikes/ane-gemma4/` (`venv/`, `src/`, `bundles/`, `logs/`, `work/`).

## Converter

[CoreML-LLM](https://github.com/john-rocky/CoreML-LLM) (MIT) converts Gemma 4 E2B: per-layer embeddings as int8
sidecars read in Swift, KV sharing (layers 15–34 read layers 13/14), sliding and full attention, MLState KV caches.
ANEMLL has no Gemma 4 (or 3n) converter on any branch. Pinned source: tarball of `6273b0988` in `src/coreml-llm`
(`gh api repos/john-rocky/CoreML-LLM/tarball/6273b0988`), Python env from its `uv.lock`
(`UV_PROJECT_ENVIRONMENT=…/venv uv sync --frozen --python 3.12`: torch 2.11.0, transformers 5.5.0, coremltools 9.0).

`tools/build_bundle.py` wraps its stateful 3-chunk builder:

- streams weights tensor by tensor and never allocates the 262144 × 8960 per-layer embedding (peak about 9 GiB instead
  of over 18);
- `--adapter` fuses a PEFT LoRA in fp32 (`W + alpha/r · B·A`) before the fp16 cast, no fused checkpoint on disk;
- `--quant lut8u` (uniform 8-bit palettization, 32-row groups), `lut4` (CoreML-LLM's k-means 4-bit), `w8` (linear int8
  per channel), `fp16`;
- writes the full-attention RoPE table as transformers does (partial rotary 0.25: 64 of 256 pairs rotate). CoreML-LLM
  rotates all 256 ([CoreML-LLM#173](https://github.com/john-rocky/CoreML-LLM/issues/173)).

`tools/build_all.sh OUT QUANT [flags]` builds chunk by chunk, deletes intermediates and temporaries as it goes, and stops
below 10 GiB free disk. Runs use `taskpolicy -b nice -n 19` and a 12 GiB RSS cap (`tools/capped.py`).

```bash
S=~/Library/Caches/legato/spikes/ane-gemma4
BASE=$HF_HOME/hub/models--google--gemma-4-E2B-it/snapshots/4adf15748de9e1a0097b6274cee9c15836c41c37
BASE=$BASE tools/build_all.sh $S/bundles/gemma4-e2b-n1000-lut8u lut8u \
  --adapter ~/Library/Caches/legato/training/adapters/n1000-peft --ctx 1024 --prefill-batches 8
```

On the M1 Pro, the Neural Engine compiler rejects int8-linear and fp16 chunks (`ANECCompile() FAILED`, load error -14)
and accepts palettized (LUT) ones, so the Mac numbers use `lut8u`.

## Mac checks (headless)

- Parity: `tools/hf_reference.py` (transformers bf16 + the adapter as unfused fp32 hooks: an independent reference)
  records greedy continuations; `tools/coreml_runner.py parity` compares teacher-forced top-1 and greedy exact match.
- Quality: `tools/coreml_runner.py serve --bundle B --log L` is an OpenAI-compatible endpoint; run cleanup-eval's `chat`
  engine against it with `--prompt compact`.
- Latency through the phone's Swift code: `mac-cli/main.swift` + `Apps/iOS/App/Debug/Gemma4CoreMLEngine.swift`
  (`xcrun swiftc -O -o $S/bin/ane-gemma4-bench ../../Apps/iOS/App/Debug/Gemma4CoreMLEngine.swift mac-cli/main.swift`),
  fed by `tools/make_requests.py`.

## Phone measurement

`Apps/iOS/App/Debug/Gemma4CoreMLEngine.swift` (the engine) and `LocalCleanupCoreML.swift` (bridge commands, registered
beside `LocalCleanupBench` in `DebugBridge.swift`) compile into the `dev/phone-local-cleanup` Debug device build only
(`DEBUG && canImport(llama)`). Tokenization uses the pilot GGUF's vocabulary (`vocab_only`).

1. Copy the bundle to the app's data container (about 5 GB):
   `xcrun devicectl device copy to --device <udid> --domain-type appDataContainer --domain-identifier de.gruenwald.legato --source $S/bundles/gemma4-e2b-n1000-lut8u --destination Library/LocalCleanup/coreml/gemma4-e2b-n1000-lut8u`.
   The bundle's sidecars are symlinks only if built with `SIDECARS`; copy a resolved tree (`rsync -aL`). Copying entry
   by entry (chunks, then sidecars) lets a dropped copy retry one entry; `hf_model/` is not needed on the phone.
2. Foreground load: with Legato in front, `id=$(ctl.sh send ane-cleanup-load gemma4-e2b-n1000-lut8u 8 cpu)`,
   `ctl.sh wait $id 900` (first load compiles for the ANE; logs `loadMs`, per-chunk `steps`, prefix prime,
   `plannedOps`, memory). The last argument puts chunk_3 on the CPU: the A19 ANE refuses it. Unload the llama.cpp
   model first (`local-cleanup-unload`): the two do not fit in the app at once.
3. Keyboard condition (the one that counts): arm the microphone (`ctl.sh send microphone-arm`), open a text field in
   Safari, switch to the Legato keyboard (`native-control.sh keyboard`), so Legato is in the background and its keyboard
   in a foreground host. Then `ctl.sh send ane-cleanup-bench keyboard 12 gap=1500` and `ctl.sh wait <id> 600`. Every row records
   `before.appState` / `after.appState` (expect `background`), thermal state, footprint and peak.
4. Secondary: Legato alone in the background (Home screen, microphone armed): `ane-cleanup-bench app-bg 10`.
5. Pull `Library/Caches/ane-cleanup-bench.jsonl` from the App Group (`ctl.sh pull --group Library/Caches/ane-cleanup-bench.jsonl`).
   Each call: cached/prefilled/decoded tokens, prefill, first token, decode tok/s, total; the summary has line/take p50
   and max. Observed compute unit: only `plannedOps` (MLComputePlan) is available in-process; actual dispatch needs
   an Instruments Neural Engine trace (see `spikes/ane-cleanup/README.md` for its open finalization problem).
6. Hand the phone back (stop the test take, release the microphone, Home).

# Local cleanup pilot on the iPhone and the Mac (opt-in)

"Local (pilot)" is a third dictation cleanup engine beside Haiku and Sonnet in the dictation settings: a fine-tuned
Gemma 4 E2B (GGUF base + LoRA adapter) through llama.cpp, on the phone's CPU and on the Mac's GPU (Metal). It exists
only in Debug builds that opt in (iPhone: device builds); one copy of its engine and router
(`Apps/Shared/LocalCleanup/`) compiles into both apps under `DEBUG && canImport(llama)`, with a thin start-up per app
(`Apps/iOS/App/Debug/LocalPilot+iOS.swift`, `Apps/macOS/App/Debug/LocalPilot+Mac.swift`). A checkout without the opt-in
builds as if it did not exist, and the simulator and Release never link llama. Results:
[docs/research/local-cleanup.md](../../docs/research/local-cleanup.md#iphone-pilot-llamacpp-on-the-cpu-2026-11-30).

The model files are private (the adapter is trained on personal dictation): keep them outside the repo and never commit
them.

## 1. Build llama.cpp

```bash
scripts/dev/build-llama-xcframework.sh   # about 15 min; run it with nice -n 10 while you work
```

It clones b12843 into `~/Library/Caches/legato/vendor/llama-b12843-src` (once), patches a copy of upstream's
`build-xcframework.sh` and writes `~/Library/Caches/legato/vendor/llama-b12843-apple/llama.xcframework` with two
slices: `ios-arm64` with the A19's dot-product and int8 matrix-multiply kernels (`armv8.6-a+dotprod+i8mm`), and
`macos-arm64` with Metal and the CPU kernels every Apple silicon Mac has (`armv8.4-a+dotprod`). The script builds with
`GGML_NATIVE=OFF`, so without these flags the CPU backend targets baseline arm64. The pilot's code targets b12843's C API
(it churns between releases).

## 2. Opt in

```bash
cp Apps/iOS/Config/LocalLlama.example.xcconfig Apps/iOS/Config/LocalLlama.xcconfig
# set LEGATO_LLAMA_SLICE to the absolute path of llama.xcframework/ios-arm64, then:
cd Apps/iOS && xcodegen generate
```

`Config/App-Debug.xcconfig` includes `LocalLlama.xcconfig` when it exists (git-ignored, one per worktree). It adds the
framework search path and `-framework llama` for `iphoneos` Debug builds; the app target's "Embed llama" phase copies
and signs the framework and does nothing when `LEGATO_LLAMA_SLICE` is unset. Build as usual (`scripts/device/ctl.sh
build`, or `xcodebuild … -configuration Debug -destination 'generic/platform=iOS'`).

The Mac works the same way with its own files:

```bash
cp Apps/macOS/Config/LocalLlama.example.xcconfig Apps/macOS/Config/LocalLlama.xcconfig
# set LEGATO_LLAMA_SLICE to the absolute path of llama.xcframework/macos-arm64, then:
cd Apps/macOS && xcodegen generate
```

It links llama into `macosx` Debug builds (arm64 only, as the slice) and embeds it in `Contents/Frameworks`; Release and
`scripts/ci/test.sh` (no xcconfig) are unchanged. Build as usual (`scripts/device/ctl.sh --target mac build`).

## 3. Convert the model

From the Hugging Face base (`google/gemma-4-E2B-it`) and a PEFT LoRA adapter (training: [local-fine-tuning.md](../../docs/research/local-fine-tuning.md)),
with llama.cpp's Python converters and a host build of `llama-quantize` (`cmake -B build && cmake --build build --target llama-quantize`):

```bash
python convert_hf_to_gguf.py <base dir> --outtype f16 --outfile base-f16.gguf
build/bin/llama-quantize base-f16.gguf model-q5km.gguf Q5_K_M
build/bin/llama-quantize base-f16.gguf model-q6k.gguf Q6_K
python convert_lora_to_gguf.py <adapter dir> --base <base dir> --outtype f32 --outfile lora.gguf
```

## 4a. Put the files on the phone

The app reads `Library/LocalCleanup/gguf/{model-q5km,model-q6k,lora}.gguf` in its data container; nothing downloads.
With the Debug build installed:

```bash
for f in model-q5km.gguf model-q6k.gguf lora.gguf; do
  xcrun devicectl device copy to --device <udid> --domain-type appDataContainer \
    --domain-identifier de.gruenwald.legato --source "$f" --destination "Library/LocalCleanup/gguf/$f"
done
```

Then pick Settings → Dictation → "Local (pilot)" (only Q5_K_M is needed; the Local model picker lists the bases present).
Bridge commands for state, selection, benches and the real cleanup path are listed in
`Apps/iOS/App/Debug/LocalCleanupBench.swift` (`local-cleanup-*`); they log numbers only, never text.

## 4b. Put the files on the Mac

The Mac app reads `~/Library/Application Support/Legato/LocalCleanup/gguf/{model-q5km,model-q6k,lora}.gguf`; nothing
downloads. Symlinks to the files in `$MODELS_DIR` are fine:

```bash
dir="$HOME/Library/Application Support/Legato/LocalCleanup/gguf"; mkdir -p "$dir"
ln -sf "$MODELS_DIR/gguf/gemma-4-e2b-it/gemma-4-e2b-it-Q5_K_M.gguf" "$dir/model-q5km.gguf"
ln -sf "$MODELS_DIR/gguf/gemma-4-e2b-it/gemma-4-e2b-it-Q6_K.gguf" "$dir/model-q6k.gguf"
ln -sf <path to the adapter GGUF> "$dir/lora.gguf"
```

Then pick "Local (pilot)" in the Mac's dictation settings; Q6_K is the Mac's default base (Q5_K_M on the iPhone). The settings live in the Mac app's standard defaults
(`dictation.cleanupModel = local`, `dictation.localCleanupQuant`, the `dictation.localCleanup.*` switches; for example
`defaults write de.gruenwald.legato.mac dictation.localCleanup.gpuLayers -int 0` runs on the CPU only). Every layer runs on
Metal by default; the model loads when dictation warms up or a call needs it, unloads 5 minutes after the last call or
under memory pressure. Logs (numbers only): `~/Library/Caches/Legato/local-cleanup-calls.jsonl` and `llama.log`.
`LEGATO_LOCAL_CLEANUP_ROOT=/abs/dir` (environment) makes a headless process read `gguf/` there and log to its `logs/`,
leaving the app's data alone.

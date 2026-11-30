# Local cleanup pilot on the iPhone (opt-in)

"Local (pilot)" is a third dictation cleanup engine beside Haiku and Sonnet in Settings → Dictation: a fine-tuned
Gemma 4 E2B (GGUF base + LoRA adapter) through llama.cpp on the phone's CPU. It exists only in Debug device builds that
opt in; its code (`Apps/iOS/App/Debug/LocalCleanup*.swift`) compiles under `DEBUG && canImport(llama)`. A checkout
without the opt-in builds as if it did not exist, and the simulator and Release never link llama. Results:
[docs/research/local-cleanup.md](../../docs/research/local-cleanup.md#iphone-pilot-llamacpp-on-the-cpu-2026-11-30).

The model files are private (the adapter is trained on personal dictation): keep them outside the repo and never commit
them.

## 1. Build llama.cpp for the A19

```bash
git clone --depth 1 --branch b12843 https://github.com/ggml-org/llama.cpp ~/Library/Caches/legato/vendor/llama-b12843-src
cd ~/Library/Caches/legato/vendor/llama-b12843-src
# Add to the cmake call in build_ios_device(): -DGGML_CPU_ARM_ARCH=armv8.6-a+dotprod+i8mm
./build-xcframework.sh ios-device
mkdir -p ../llama-b12843-a19 && cp -R build-apple/llama.xcframework ../llama-b12843-a19/
```

The arch flag enables the dot-product and int8 matrix-multiply kernels the A19 has; the script builds with
`GGML_NATIVE=OFF`, so without it the CPU backend targets baseline arm64. The pilot's code targets b12843's C API (it
churns between releases).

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

## 3. Convert the model

From the Hugging Face base (`google/gemma-4-E2B-it`) and a PEFT LoRA adapter (training: [local-fine-tuning.md](../../docs/research/local-fine-tuning.md)),
with llama.cpp's Python converters and a host build of `llama-quantize` (`cmake -B build && cmake --build build --target llama-quantize`):

```bash
python convert_hf_to_gguf.py <base dir> --outtype f16 --outfile base-f16.gguf
build/bin/llama-quantize base-f16.gguf model-q5km.gguf Q5_K_M
build/bin/llama-quantize base-f16.gguf model-q6k.gguf Q6_K
python convert_lora_to_gguf.py <adapter dir> --base <base dir> --outtype f32 --outfile lora.gguf
```

## 4. Put the files on the phone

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

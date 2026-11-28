# Local cleanup models: landscape, late 2026

Research date: 2026-11-28. Desk research only: no model was run. Dates are publication or release dates, and vendor numbers are labelled as vendor numbers. Unmeasured figures are marked **estimate**, and claims with one weak source are marked **unverified**. This builds on [local-cleanup.md](local-cleanup.md) (Apple model measured on M1 Pro), [local-fine-tuning.md](local-fine-tuning.md), [ios-background-cleanup.md](ios-background-cleanup.md) and [ane-cleanup.md](ane-cleanup.md).

## Bottom line

1. **Benchmark Qwen3.5 (2B, 4B) and Gemma 4 (E2B, E4B) first.** Both families are Apache-2.0, ship as MLX 4-bit and GGUF, and are supported in the pinned runtime family (mlx-swift-lm). They are also the families Apple's Core AI recipes export to iOS. *High confidence.*
2. **On iPhone, prompt prefill is the bottleneck, not decode.** A ~2k-token prompt at 4B costs on the order of 10 s on an A19 (**estimate**). Cache the static prompt prefix, or move the instructions into the weights. *Medium.*
3. **Apple's adapter toolkit is finished.** Version 26.0.0 is the last release and does not work with OS 27. Do not build on it. *High.*
4. **Training on Claude outputs needs Anthropic's prior authorization** under the Usage Policy effective 2026-11-12. Use human-approved pairs or an Apache-licensed open teacher instead. *High.*
5. **OS 27 changes the options.** It brings a new system model (re-measure it), Core AI, and Foundation Models providers for MLX and Core AI. Legato targets OS 26, so all three are future paths. *High.*

## 1. Candidates (ranked shortlist)

| # | Model (release) | Params | Licence | Context | German evidence | MLX 4-bit / GGUF | Target | Why benchmark it |
|---|---|---|---|---|---|---|---|---|
| 1 | Qwen3.5-4B (2026-03-02) | 4B, hybrid Gated DeltaNet | Apache-2.0 | 262K | Vendor: MMMLU 76.1, MMLU-ProX (29 langs) 71.5, WMT24++ 66.6 | `mlx-community/Qwen3.5-4B-4bit` / unsloth, lmstudio | Mac; iPhone stretch (~3 GB) | Strongest documented all-rounder; Core AI iOS recipe exists. **Thinks by default**: disable it, and the card warns that switching it off "can be inconsistent". |
| 2 | Gemma 4 E4B (2026-04-02) | 4.5B effective, 8B with per-layer embeddings | Apache-2.0 | 128K | Vendor MMMLU 76.6. The independent German index ranks Gemma 4 12B above Qwen3.5-9B (Elo 1299 vs 1060) | `mlx-community/gemma-4-e4b-it-4bit` / Google QAT q4_0 | Mac; iPhone stretch (~4.5 GB) | Best independent German signal of any family |
| 3 | Qwen3.5-2B (2026-03-02) | 2B | Apache-2.0 | 262K | Vendor MMMLU 56.9 vs Qwen3-1.7B 46.7 | yes / yes | iPhone | Successor to the Qwen3-1.7B that passed 3/3 in the October spike; fastest measured decode on iPhone 17 Pro |
| 4 | Gemma 4 E2B (2026-04-02) | 2.3B effective, 5.1B total | Apache-2.0 | 128K | Vendor MMMLU 67.4 | yes / yes | iPhone (~2.9 GB) | Multilingual phone pick; a mobile QAT variant exists. Gemma 3 1B's 1/3 was an older generation. |
| 5 | Ministral 3 8B Instruct 2512 (2025-12-02) | 8B + 0.4B vision | Apache-2.0 | 256K | German listed; no independent small-model score found | yes / official | Mac | European vendor; non-reasoning instruct model; temperature below 0.1 recommended, which suits deterministic cleanup |
| 6 | Qwen3.5-9B (2026-03-02) | 9B | Apache-2.0 | 262K | Independent: MMLU-ProX-DE 73.4, INCLUDE-DE 64.7 | yes / yes | Mac ceiling (~6 GB) | Shows whether size or training is the gap |
| 7 | LFM3-1.7B (2026-10-27) | 1.7B | LFM Open v1.0: free commercial use under US$10M annual revenue | 256K | German listed; vendor only | official MLX / GGUF | iPhone | Speed candidate: vendor claims at least 2.5× faster prefill than Qwen3.5-4B on iPhone 17 Pro; one month old |
| 8 | Ministral 3 3B Instruct 2512 (2025-12-02) | 3.4B + 0.4B vision | Apache-2.0 | 256K | German listed | yes / yes | iPhone | Third family, so the ranking is not just Qwen against Gemma |

Wildcard: EuroLLM-9B-Instruct-2512 (Apache-2.0, 35 languages including German). It is European-trained but untested on this task.

**Lower priority:**
- Llama 3.2 1B/3B: released 2024-09 under the Llama licence; no newer small Llama exists.
- Phi-4-mini: released 2025-02 under MIT; no successor, and no Core AI iOS recipe.
- SmolLM3-3B: released 2025-07; German is missing from its card's language tags.
- Granite 4.1 3B/8B: released 2026-04-29 under Apache-2.0 with German listed, but there is no German evidence.
- LFM2.5: superseded by LFM3.
- Qwen3.5-0.8B: Qwen3-0.6B failed the October spike.
- Qwen3.6 and Qwen3.8: open weights only at 27B and above (Qwen3.8-27B, 2026-08). They are useful as teachers, not as the shipped model.

Sources:
- Qwen: [Qwen3.5-4B card](https://huggingface.co/Qwen/Qwen3.5-4B), [Qwen3.5-2B card](https://huggingface.co/Qwen/Qwen3.5-2B), [Artificial Analysis, 2026-03-05](https://artificialanalysis.ai/articles/qwen3-5-small-models).
- Gemma: [Gemma 4 blog, 2026-04-02](https://blog.google/innovation-and-ai/technology/developers-tools/gemma-4/), [E2B card](https://huggingface.co/google/gemma-4-E2B-it).
- Mistral: [Mistral 3, 2025-12-02](https://mistral.ai/news/mistral-3), [Ministral 3B card](https://huggingface.co/mistralai/Ministral-3-3B-Instruct-2512).
- Liquid: [LFM3 blog, 2026-10-27](https://www.liquid.ai/blog/lfm3), [LFM3 card and licence](https://huggingface.co/LiquidAI/LFM3-1.7B).
- Granite: [Granite 4.1 card](https://huggingface.co/ibm-granite/granite-4.1-3b).
- German scores: [DACH PeerBench German index, updated 2026-10-16](https://dach.peerbench.ai/). It has no score below 9B.

Hugging Face availability was checked through the API on 2026-11-28.

## 2. Runtimes on Apple platforms

| Path | Status (2026-11-28) | Integration cost | Background on iPhone |
|---|---|---|---|
| MLX Swift (`mlx-swift-lm`) | Legato pins 3.32.3. The latest release is [3.33.0 (2026-11-17)](https://github.com/ml-explore/mlx-swift-lm/releases/tag/3.33.0), which adds LFM3 and Qwen 3.8. It has model classes for Qwen3.5, Gemma 4, Mistral 3, Granite, LFM3 and SmolLM3. | Already integrated. Needs the Metal toolchain and compiles slowly. Loads Python LoRA adapters directly. | GPU only in the foreground. CPU device is possible ([ios-background-cleanup.md](ios-background-cleanup.md)). |
| llama.cpp | Ships a prebuilt `llama-b12827-xcframework.zip` per release (b12827, 2026-11-28). [`mattt/llama.swift`](https://github.com/mattt/llama.swift) wraps it for SwiftPM. | Fast builds, but adds a second weight format (GGUF) and its own adapter conversion. The C API churns: v1.1.0 (2026-11-26) deprecated `llama_batch`. | The CPU backend works. |
| Core AI (new at WWDC26) | Successor to Core ML ([InfoQ, 2026-06-20](https://infoq.com/news/2026/06/apple-core-ai-wwdc)). [`apple/coreai-models`](https://github.com/apple/coreai-models) exports Qwen3.5 2B/4B, Gemma 4 E2B/E4B, Qwen3 0.6–8B and SmolLM3 for iOS. | Requires **iOS/macOS 27.2+** and Xcode 27. The first load triggers per-device specialization; ahead-of-time compilation and Background Assets delivery are available ([session 326](https://developer.apple.com/videos/play/wwdc2026/326/)). | Can use the ANE. Background ANE use needs an entitlement from iOS 27. |
| Core ML / ANEMLL | ANEMLL 0.3.5 beta (2026-02-14). Legato's spike worked with it. | Slow conversion; owned in-house | Can use the ANE |
| Foundation Models providers | From OS 27, `LanguageModelSession(model:)` accepts `MLXLanguageModel(modelID:)` or `CoreAILanguageModel`, alongside Apple's own model and Claude ([session 339](https://developer.apple.com/videos/play/wwdc2026/339/)). | One Swift API for every engine, but OS 27 only | Depends on the provider |

**Background GPU.** Apple DTS says `BGContinuedProcessingTask` GPU access is available only on iPads under iOS 26 ([forum 816774](https://developer.apple.com/forums/thread/816774), [forum 801229](https://developer.apple.com/forums/thread/801229)). On iPhone, background cleanup therefore runs on the CPU, or on the ANE through Core ML or Core AI. *High.*

**Measured speeds.**
- **M1 Pro (16-core GPU), llama.cpp, 7B Q4_0:** prompt processing (pp512) 266 tok/s and decode (tg128) 36 tok/s ([discussion #4167, updated 2026-11-24](https://github.com/ggml-org/llama.cpp/discussions/4167)). Scaled by parameter count, that gives about 450 tok/s at 4B and about 1,000 tok/s at 1.7B (**estimate**). A cold 2k-token prompt then takes roughly 4–5 s at 4B and about 2 s at 1.7B.
- **M1 Pro, MLX (oMLX), Qwen3-4B:** about 277 tok/s prompt processing and 34 tok/s decode at 1k context ([community result, undated](https://omlx.ai/benchmarks/zncqj12e)). That points to about 7 s for a cold 2k-token prompt at 4B (**estimate**). Measured in-house: Qwen3-1.7B-4bit reranked in 0.66 s.
- **iPhone 17 Pro, Qwen3.5-2B at about 4-bit:**

  | Runtime | Decode (tok/s) | Peak memory (GB) |
  |---|---|---|
  | MLX Swift | 61 | 1.28 |
  | llama.cpp | 39 | 1.48 |
  | Core ML/ANE | 28 | 0.24 |

  Source: [MLBoy, 2026-06-02, iOS 26.4.2](https://dev.to/john-rocky/on-device-llm-on-iphone-which-runtime-is-fastest-mlx-vs-llamacpp-vs-litert-lm-vs-coreml-1b42). Prefill was not reported.
- **iPhone 17, Qwen3.5-4B prefill:** 161 tok/s, which means about 12 s for a 2k-token prompt ([llmrun.dev](https://llmrun.dev/device/iphone-17); the site labels this an estimate and does not name the runtime, so it is **unverified**).
- **Newer chips:** A19 and M5 add neural accelerators to every GPU core. In discussion #4167, an M5 with a 10-core GPU reaches a prefill of 723 tok/s, against 440 for a 20-core M4 Pro. llama.cpp enabled the Metal 4 tensor API on M5+/A19+ in [PR #27461 (2026-09-01)](https://github.com/ggml-org/llama.cpp/pull/27461). MLX's accelerator kernels need deployment target 26.2 ([mlx PR #3622](https://github.com/ml-explore/mlx/pull/3622)); whether that limits Legato's 26.0 target on iOS is **unverified**.

**Prefill strategy.** Reuse the KV cache of the static prefix: instructions plus examples. Then only the vocabulary, recent takes and the line pay prefill. Caveat: Qwen3.5 and LFM are hybrid models with recurrent state. Prefix reuse needs a snapshot of that state at the prefix boundary, because a cache cannot be trimmed back. Check this in each runtime (**unverified**).

## 3. Fine-tuning

**(a) MLX-LM LoRA on an M1 Pro with 32 GB: feasible for 1–4B.** Unsloth's memory figures are about 5 GB for a Qwen3.5-2B LoRA and about 10 GB for a bf16 Qwen3.5-4B LoRA. Unsloth also advises against QLoRA for Qwen3.5 ([Unsloth Qwen3.5 guide](https://unsloth.ai/docs/de/modelle/qwen3.5/fine-tune), [Gemma 4 guide](https://unsloth.ai/docs/models/gemma-4/train)). The only throughput reference is a 7–8B LoRA at about 250 tok/s on an M1 Max ([mlx-examples LoRA](https://github.com/ml-explore/mlx-examples/blob/main/lora)). The training-time estimate below follows from that:

| Item | Value |
|---|---|
| Examples | 2,000 |
| Tokens per example | ~500 (short prompt) |
| Epochs | 3 |
| Total tokens | ~3M |
| Time at 4B | 2–3 h (**estimate**) |
| Time at 2B | about 1 h (**estimate**) |

Measure tokens/s and peak memory in a pilot run first. *Medium.*

**(b) Apple Foundation Models adapter toolkit: no.** [Apple's page](https://developer.apple.com/apple-intelligence/foundation-models-adapter/) states that 26.0.0 is "the last release" and is "not compatible with … 27 and later". An Apple engineer wrote in June 2026: "we're no longer supporting adapters as of OS 27" ([forum 831314](https://developer.apple.com/forums/thread/831314)). The former requirements were:
- an Apple-silicon Mac with 32 GB or more, or a Linux GPU machine, and Python 3.11;
- Developer Program membership to download the toolkit;
- the adapter entitlement to deploy, though not to train or test locally;
- one adapter of about 160 MB per system-model version, delivered through Background Assets.

*High.*

**(c) Distilling from Haiku or Sonnet: not without permission.** The [Usage Policy, effective 2026-11-12](https://www.anthropic.com/legal/aup), prohibits: "Use outputs to train an AI model (e.g., 'model scraping' or 'model distillation') without prior authorization from Anthropic". The [Commercial Terms (2025-06-17)](https://www.anthropic.com/legal/commercial-terms), §D.4, also bar training competing models, even though the customer owns its outputs. There are three alternatives:
- ask Anthropic for authorization;
- generate targets with an Apache-licensed open teacher run locally, such as Qwen3.8-27B or Gemma 4 31B;
- use human-approved corrections.

On data volume, Apple's adapter guidance was 100–1,000 examples for basic tasks and 5,000 or more for complex ones. The existing plan of 500–2,000 bilingual pairs ([local-fine-tuning.md](local-fine-tuning.md)) sits in that range. No source gives a requirement specific to cleanup. *High on the licence; low on data volume.*

**(d) Cloud services: not materially easier for 4B and below.**
- [Together](https://docs.together.ai/docs/fine-tuning/supported-models.md) offers LoRA and full fine-tuning for Qwen3.5-4B and 9B, but not for 2B or Gemma 4 (checked 2026-11-28). It has priced per model since September 2026, with a US$4 minimum.
- [Fireworks](https://docs.fireworks.ai/fine-tuning/supervised-fine-tuning.md) offers LoRA for Gemma 3/4 and dense Qwen3. Adapters can be downloaded as Hugging Face PEFT.
- Unsloth provides free notebooks.

These help with hyperparameter sweeps or full fine-tunes. Personal dictations must not leave the device or Mac. *Medium.*

**Is the short-prompt fine-tune the standard pattern? Yes.**
- [S1-mini](https://huggingface.co/superwhisper/s1-mini) (2026) fine-tunes Qwen3-0.6B with a fixed short system prompt plus a control line. It is English only, and the vendor reports 94.8% token accuracy on 7,519 cases.
- Wispr Flow fine-tuned Llama for its cleanup step, with a budget of under 250 ms for 100+ tokens ([Baseten, 2025-09](https://www.baseten.co/resources/customers/wispr-flow/)).
- [arXiv 2610.14576](https://arxiv.org/pdf/2610.14576) (NeurIPS 2026) reports that a LoRA Qwen3-8B reached 0.913 agreement with production decisions at 2.5× lower latency.

Put the instructions and examples into the weights. Keep vocabulary and recent takes in the prompt. *Medium-high.*

## 4. Prior art and datasets

| Item | Date | Use for Legato |
|---|---|---|
| [S1-mini](https://huggingface.co/superwhisper/s1-mini) | 2026 | English comparator; Apache-2.0 plus a naming clause |
| [HyPoradise](https://arxiv.org/abs/2309.15701) | NeurIPS 2023 | 334k pairs of N-best hypotheses and transcripts, English; shows fine-tuned LLMs can beat the n-best oracle |
| [DISCO](https://arxiv.org/pdf/2310.16749) | 2023 | Disfluent-to-fluent pairs in English, German, French and Hindi; the most direct German training source |
| [Nyra disfluency_speech_german](https://huggingface.co/datasets/nyralabs/disfluency_speech_german) | 2026-07 | Under 1,000 verbatim/intended pairs; licence unknown, so evaluation only after checking |
| [KIT lecture corpus](https://preview.aclanthology.org/setup/L14-1277) | LREC 2014 | German lectures with disfluency annotation |
| [fullstop-punctuation-multilang](https://huggingface.co/oliverguhr/fullstop-punctuation-multilang-large) | 2023 | MIT-licensed punctuation baseline for German and English |
| ["Mind the Pause"](https://arxiv.org/pdf/2605.12242) | 2026-05 | Multilingual disfluency correction with a tagger plus a language model |
| [Controllable verbatim ASR](https://arxiv.org/pdf/2607.18934) | 2026-07 | German disfluency F1 rose from 10% to 79% zero-shot |

No published benchmark of small LLMs for German/English dictation cleanup was found, so Legato's own fixtures remain the yardstick. *Medium.*

## Suggested next step

1. Run candidates 1–8 through `cleanup-eval` on the Mac via MLX: non-thinking, temperature 0, and the same prompt, once cold and once with a cached prefix.
2. Re-run Apple's model on macOS 27, since its new system model may change the earlier verdict.
3. Take the best two iPhone-sized models to the device.

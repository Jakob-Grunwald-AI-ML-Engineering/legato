# Local fine-tuning for Legato

Research date: 2026-10-26. Scope: the research portion of [#20](https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/issues/20), with [#19](https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/issues/19) and [#22](https://github.com/Jakob-Grunwald-AI-ML-Engineering/legato/issues/22) as product context. No model conversion, training, inference experiment, or device spike was run. This does not complete #20's experiment criterion. The [LoRA pilot](#lora-pilot-on-real-dictation-228-2026-11-28) below (#228) is the first measured training run; the sections after it are the October desk research.

## LoRA pilot on real dictation (#228, 2026-11-28)

**Verdict: the pipeline works and the student learns the teacher's style, but on this data the curve is flat after 500 examples, and the human-approved corrections set does not move.** LoRA on Gemma 4 E2B trains cleanly with mlx-lm 0.32.2 (no fallback to Qwen3.5-2B was needed). 500 teacher-labelled dictations cut the student's distance to GLM-5 on 200 real held-out dictations from 8.5 % to 5.0 % WER, slightly below Haiku (5.2 %); 1,000 and 2,000 examples stay at 5.0–5.1 %. On the committed fixtures the best adapter (1,000 examples) lifts term recall from 71.4 % / 70.2 % (lines / takes) to 74.2 % / 73.0 % and cuts must-not violations from 120 to 101; 2,000 falls back to the base level. On the corrections set every engine, from the base model to Sonnet, lands at 41–44 % term recall, because 68 of its 121 required terms are not in the raw transcript at all (mostly names and words the user typed in), and without a vocabulary no engine supplies more than 2 of them. The adapter never broke the language or the guards: language kept 99.8–100 %, no lead-ins, 398–400 of 400 outputs accepted.

### Method

| | |
|---|---|
| Student | Gemma 4 E2B, `mlx-community/gemma-4-e2b-it-4bit` (4-bit base, so QLoRA), compact prompt (`--prompt compact`), thinking off, temperature 0 |
| Teacher | GLM-5 (`zai.glm-5`) on Bedrock in **eu-north-1** (Stockholm), through `bedrock-bridge.py` (now threaded for `--parallel 8`), with the **full** shipping prompt plus `textReplyRules`; line mode up to 25 words, take mode above |
| Targets | The teacher's text, kept only when it returned, was accepted by `DictationCleanupGuard` / `DictationTakeGuard` (language and lead-in drift included) and was not cut at `max_tokens`. No Claude or OpenAI output is a target or an input: entries' cleaned `text`, composer entries and the corrections' edited text are never read as training data |
| Prompts | Each training prompt is the chat arm's own request, exported by `cleanup-eval prompts --prompt compact` (the same `DictationCleanupPrompt` assembly and the same `sentenceID` / `sequence` fields). Gemma 4's chat template renders the training prompt and the server's (`enable_thinking=false`) to identical text, and for all 3,150 examples the prompt is a token prefix of the training sequence |
| Training | `scripts/dev/cleanup-train/train.sh` → `mlx_lm.lora` 0.32.2: LoRA rank 16, scale 2 (alpha 32), dropout 0.05 on q/k/v/o and the MLP projections of the last 16 of 35 layers (12.7M trainable parameters, 0.28 %), completion-only loss (`mask_prompt`), batch 2, 2 epochs, cosine decay after a 50-step warm-up, gradient checkpointing, max 2,048 tokens (longest example 1,308; mean 554, of which 38 completion), seed 0. `nice -n 19` + `taskpolicy -b`, MLX memory capped at 12 GiB, one job at a time |
| Tuning | On the 500 set only: learning rate 1e-4 against 2e-4, chosen by validation loss (0.122 against 0.126); 1e-4 for every size |
| Eval | `scripts/dev/cleanup-train/score.sh`: `mlx_lm.server --adapter-path` (prompt cache on; requests name `default_model`, because naming the repo loads the bare base), `cleanup-eval run` through the chat arm, sequential, normal priority. Every quality number scores the text that would land (the raw input when the guard rejects) |
| Privacy | Jakob's own dictation; nothing personal is in the repo. Derived data, teacher text, adapters and per-example results stay in `~/Library/Caches/legato/training` (mode 700). The repo holds the scripts and aggregates only (`scripts/dev/cleanup-train/results/`) |

### Data

Sources: 2,971 Mac and 2,225 iPhone history entries, 272 Mac and 60 iPhone correction records (the iPhone's 123 `Terms/` files are term evidence without a transcript and were not used). `spokenEvidence` semantics give 5,076 spoken inputs (Magic, provisional and composer entries excluded). Then:

| step | removed | left |
|---|---|---|
| fewer than 3 or more than 350 words | 285 | 4,791 |
| dictation linked to a correction (by `dictationID`) | 230 | 4,561 |
| exact duplicates (normalized text) | 95 | 4,466 |
| near duplicates (word-bigram Jaccard ≥ 0.8) | 3 | 4,463 |
| close to a correction input (Jaccard ≥ 0.6) | 3 | 4,460 |
| close to a committed fixture | 0 | 4,460 |
| real held-out set (b) | 200 | **4,260 training pool** |

`prepare.py selfcheck` asserts that the pool, (a), (b) and (c) share no dictation, no normalized text and no near duplicate; it passed after every build.

| set | de line / take | en line / take | mixed line / take | total |
|---|---|---|---|---|
| (a) corrections (human yardstick) | 1 / 0 | 60 / 42 | 1 / 0 | 104 cases, 121 must-contain and 48 must-not terms |
| (b) real held-out, GLM-5 as reference | 10 / 10 | 98 / 68 | 10 / 4 | 200 (small strata get at least 10, at most half of the stratum) |
| (c) committed fixtures (`dev` + `heldout`) | 21 | 20 | 7 | 48 short and long fixtures, each run as a line and as a take (96 calls) |
| training pool | 137 / 17 | 2,400 / 1,686 | 15 / 5 | 4,260 |

Jakob dictates mostly English: 96 % of the pool is English by function words, 4 % German, under 1 % mixed. Language is tagged by German and English function-word counts (both present → mixed), for stratification only; the guards judge drift. A correction case is the raw transcript with the user's replacement spans (1–4 words) as must-contain and the removed spans as must-not, kept only when the user's final text satisfies them. The raw transcript alone already holds 53 of the 121 must-contain terms and 32 of the 48 must-not terms.

GLM-5 labelled the pool and (b): 13 of 4,460 outputs (0.3 %) were rejected by the guards (all English or mixed; none for language), 4,247 were usable. Training subsets are nested and stratified by language and mode (500 ⊂ 1,000 ⊂ 2,000 ⊂ 3,000), with one shared validation split of 150.

### Learning curve

Gemma 4 E2B with the compact prompt; tuned rows are the base plus the unfused adapter. (a) 104 corrections; (b) 200 real held-out dictations, WER against GLM-5's text; (c) the 48 committed fixtures as lines and as takes. Full numbers, including per-mode and per-language rows: [`scripts/dev/cleanup-train/results/learning-curve.md`](../../scripts/dev/cleanup-train/results/learning-curve.md) and `.json`.

| student | train n | val loss | (a) term recall | (a) must-not viol. | (b) WER / cased | (c) term recall line / take | (c) must-not viol. | (c) WER line / take | language kept | guard accepted | p50 ms (c) line / take | p95 ms (c) line / take | load 1 min |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| base | – | 1.697 | 41.3 % | 31 | 8.5 % / 10.1 % | 71.4 % / 70.2 % | 120 | 6.8 % / 6.9 % | 99.5 % | 397/400 | 415 / 430 | 1969 / 2018 | 3.5 → 1.8 |
| tuned | 500 | 0.122 | 42.1 % | 31 | 5.0 % / 6.4 % | 72.2 % / 72.2 % | 103 | 6.3 % / 6.3 % | 100 % | 399/400 | 557 / 563 | 2488 / 3314 | 4.4 → 7.8 |
| tuned | 1,000 | 0.118 | 41.3 % | 31 | 5.1 % / 6.5 % | **74.2 % / 73.0 %** | **101** | **5.5 % / 5.8 %** | 100 % | 399/400 | 565 / 549 | 3567 / 2564 | 3.9 → 4.4 |
| tuned | 2,000 | 0.110 | 43.0 % | 32 | **5.0 % / 6.2 %** | 71.4 % / 70.2 % | 116 | 6.3 % / 6.5 % | 99.8 % | 398/400 | 519 / 548 | 2433 / 2517 | 1.9 → 2.1 |
| 1,000, fused into 4-bit | 1,000 | – | 41.3 % | 32 | 7.9 % / 9.3 % | 71.8 % / 71.4 % | 116 | 6.7 % / 6.7 % | 99.8 % | 398/400 | 422 / 445 | 1985 / 2069 | 2.3 → 2.0 |
| 500 at lr 2e-4 (tuning) | 500 | 0.126 | 43.0 % | 29 | 5.1 % / 6.3 % | 71.0 % / 69.0 % | 113 | 6.6 % / 7.0 % | 100 % | 400/400 | 557 / 569 | 2501 / 2568 | 7.7 → 5.9 |

No run wrote a lead-in. 3,000 was not trained: from 500 to 2,000 the teacher-referenced WER stays at 5.0–5.1 % and the fixtures peak at 1,000, so the curve is not rising (validation loss, which measures imitation of the teacher on the pool's distribution, still falls slowly: 0.122 → 0.118 → 0.110).

What the numbers say:
- **Most of the gain comes from the first 500 examples**, and it is a gain in matching the teacher on Jakob's own dictation: (b) WER 8.5 % → 5.0 %, cased WER 10.1 % → 6.4 %. Haiku sits at 5.2 % / 6.7 % and Sonnet at 4.0 % / 4.9 % on the same set (GLM-5 against its own earlier text: 1.3 %, the run-to-run floor). By language the tuned model improves German (13.3 % → 6.8–8.1 %) and English (7.3 % → 4.2–4.5 %); mixed is noisy at 14 cases (15.7 % → 8.0–13.2 %).
- **On the committed fixtures the gain is small and not monotonic**: +2.8 / +2.8 points of term recall and 19 fewer violations at 1,000, back to the base at 2,000. In round 2 the fixtures' misses were mostly spoken numbers left as words; Jakob's dictation, and so the teacher's targets, rarely shows them, so more of the same data is unlikely to teach them (not measured per term here). German fixture recall stays at 59–62 % in every run; the pool holds only 154 German examples.
- **Fusing into the 4-bit base erases the gain.** `mlx_lm.fuse` re-quantizes the fused weights to 4 bits; (b) WER goes back to 7.9 % and fixture recall to the base level. The unfused adapter costs about 100–150 ms at p50 (415 → 519–565 ms, at a similar load), while the fused model runs at the base's speed.
- **Nothing regressed on safety**: the language was kept in 99.8–100 % of the tuned outputs (base 99.5 %), no lead-ins, and the guards accepted 398–400 of 400.

Each tuned run used 6.6–7.1 GiB of MLX memory while training (12 GiB cap) and 3.25 GiB while serving (base 3.2). Latency is warm with the cached prompt prefix (82.5 % of prompt tokens from the cache for every run, adapter or not), sequential, normal priority; the 1-minute load average is shown because Jakob's Mac was in use (the first base run, at load 14–19, measured 866 / 930 ms).

### Base, tuned, teacher and Claude on the corrections set (a)

"Kept" counts required terms that were already in the raw transcript and are still in the landed text; "fixed" counts required terms that were not in the transcript and appear; "dropped" counts removed terms that were in the transcript and are gone. Claude and GLM-5 read the full prompt (Claude through its `submit_sentence` tool), the students the compact prompt.

| engine | term recall | kept | fixed | dropped | must-not viol. | pass | guard accepted | p50 ms |
|---|---|---|---|---|---|---|---|---|
| raw transcript (no cleanup) | 43.8 % | 53/53 | 0/68 | 0/32 | 32 | – | – | – |
| Gemma 4 E2B base | 41.3 % | 49/53 | 1/68 | 3/32 | 31 | 46/104 | 102/104 | 412 |
| tuned, 1,000 | 41.3 % | 49/53 | 1/68 | 4/32 | 31 | 47/104 | 103/104 | 519 |
| tuned, 2,000 | 43.0 % | 51/53 | 1/68 | 2/32 | 32 | 48/104 | 103/104 | 508 |
| GLM-5 (teacher, eu-north-1) | 43.0 % | 50/53 | 2/68 | 6/32 | 28 | 49/104 | 104/104 | 2719 |
| Haiku | 43.8 % | 52/53 | 1/68 | 2/32 | 33 | 47/104 | 103/104 | 1182 |
| Sonnet | 43.0 % | 50/53 | 2/68 | 4/32 | 31 | 48/104 | 104/104 | 1910 |

The corrections set separates nobody: every engine keeps what the transcript had and supplies at most 2 of the 68 terms that are not in it. Those are mostly names, product terms and words the user typed in afterwards; no prompt here carries the user's vocabulary (the app's would), so the set measures how much a cleanup damages, not how much it fixes. Haiku rejected 9 of its 304 outputs on (a) and (b) at the take guard (none for language or lead-ins); Sonnet and GLM-5 none.

### Cost and time

| item | amount |
|---|---|
| Bedrock, GLM-5 eu-north-1 (all calls: smoke, labelling 4,460 inputs, a re-run of one chunk after the bridge was stopped, GLM-5 on (a) and (b)) | 5,162 calls, 7.40M input and 0.19M output tokens, no cache reads; **about US$9.59** at the public on-demand rate (US$1.20 / 3.84 per million input / output tokens, price list published 2026-11-25). Estimate, not a bill |
| Anthropic API (Haiku and Sonnet on (a) and (b), 304 calls each) | not metered by the eval; outside the Bedrock budget |
| Teacher labelling time | about an hour for the pool at 8 calls in flight (p50 2.4 s per call); the held-out set took 8 minutes before the bridge was threaded |
| Training (background priority, M1 Pro 32 GB in use) | 500: 1.12 h · 1,000: 1.89 h · 2,000: 3.25 h, plus 1.12 h for the 2e-4 tuning run; 6.6–7.1 GiB MLX peak; 5.8–8.1 s per step of two examples on average (faster at night, when the Mac was idle), including three full validation passes per run of 3–4 minutes each |
| Background priority cost | a 10-step probe ran about 45 % slower under `taskpolicy -b` than at `nice` alone (62 s against 90 s wall) |
| Scoring | about 5 minutes per student (400 calls) |

### Recommendation for the full round

- **Data: 1,000 teacher-labelled dictations are enough for the style; spend the next effort on coverage, not volume.** The pool is 96 % English and number-poor. Add German and mixed dictation (oversample the 154 German and 20 mixed examples, or wait for more), and a few hundred synthetic DE/EN/mixed inputs with numbers, dates, times, spoken punctuation and self-corrections, labelled by the same teacher and guards. Put the user's vocabulary into training and eval prompts (as the app sends it): without it the corrections set cannot reward a fix, and the student never sees a non-empty `vocabulary` field.
- **A fairer yardstick.** Keep (a) as a damage check, and add a human-reviewed set of 100–200 real dictations with an approved target text (reviewed by Jakob, not written by Claude), so a result does not rest on the teacher alone.
- **Bigger student: Qwen3.5-4B.** It already matches Haiku's line recall untuned (77.0 % compact) at p50 about 0.7 s and 3.5 GiB. At this pilot's settings a 4B run should take roughly twice the 2B time, about 4 h for 1,000 examples at background priority (**estimate**), and needs the training memory cap raised if peak passes 12 GiB (not measured). Run 500 and 1,000 only; this pilot says the curve flattens early.
- **How a tuned model would ship.** Keep the adapter separate from the 4-bit base: fusing and re-quantizing to 4 bits lost the gain. Options, in order: (1) the base plus the LoRA adapter at runtime: mlx-swift-lm (pinned 3.32.3) loads Python `adapters.safetensors` through `LoRAContainer`, but whether its Gemma 4 model conforms to `LoRAModel` is **unverified**; (2) fuse into an 8-bit or bf16 base and re-measure quality and memory (not tried); (3) Core AI export of a fused model on OS 27 (future). The adapter costs about 100–150 ms at p50 on the Mac; on an iPhone, prefill of the compact prompt still needs the cached prefix.
- **Licence.** Google's `google/gemma-4-E2B-it` card says Apache-2.0; the `mlx-community/gemma-4-e2b-it-4bit` conversion's card metadata says `license: gemma`. Convert from Google's weights with `mlx_lm.convert` ourselves (or confirm the community tag is a template leftover) before shipping anything derived. GLM-5 (MIT) outputs may be used as targets. An adapter trained on Jakob's dictation memorizes personal text and must stay private; a shipped model needs targets from public or synthetic inputs, or an opt-in on-device personal adapter.
- **Not worth repeating:** the corrections set as the main metric, sizes above 2,000 for this student, and LoRA learning rates above 1e-4.

**Not run or untested:** 3,000 examples (the curve was flat); a fused 8-bit or bf16 model; loading the adapter in mlx-swift-lm or on an iPhone; per-term analysis of which fixture terms the adapter gained; Anthropic token cost for the Claude baseline (not metered). The first attempt to score the adapters named the repo in the request and silently served the bare base (identical numbers to the base); `score.sh` now requests `default_model`, and every tuned number above comes from the corrected runs.

## Decision (desk research, 2026-10-26)

**Go for a later, bounded cleanup-LLM experiment; defer speech-model training; avoid building a new dependency on Apple's current custom-adapter toolkit.** MLX QLoRA on Qwen3 0.6B is the strongest first candidate because Legato already supports that model family on both platforms. Mac-local training and private adapter transfer remain the established first route. CPU-based on-phone cleanup/personalization also remains open; see the [background execution follow-up](ios-background-cleanup.md). Keep current prompting as the default; use prompting with explicitly supplied vocabulary as the no-training comparison before claiming an adaptation advantage.

Separate two hypotheses:

- **Task specialization:** can a small bilingual model learn faithful Message-mode cleanup, self-corrections, number normalization, and structure better than the current prompt?
- **Personalization:** after that, do one person's approved corrections improve their results beyond the same model plus a vocabulary?

A task fine-tune beating today's prompt would not establish that personal fine-tuning is worthwhile. Names and frequently changing terms belong in an editable vocabulary first.

## What the repository establishes

Inspected checkout: `e866e8e`. [Package.swift](../../Package.swift) pins FluidAudio 0.17.7 and mlx-swift-lm 3.32.3. [MLXModels.swift](../../Sources/LegatoMLX/MLXModels.swift) offers Qwen3 0.6B at about 351 MB on iOS/macOS, Qwen3 1.7B at about 984 MB on macOS only, and Gemma 3 1B at about 772 MB on both. These are catalog download sizes, not peak memory measurements.

The current prompt records Qwen3 1.7B improving from 31% to 44% on the 16 held-out strict-cleanup fixtures after prompt tuning. The repository has 32 dev and 16 held-out cases; these are regression material, not a sufficient personalized training corpus. These are historical results recorded in code, not rerun in this research. See [CleanupPrompt.swift](../../Sources/LegatoPostProcessing/CleanupPrompt.swift) and the [eval harness](../../Tests/LegatoPostProcessingTests/Eval/CleanupPromptEvalTests.swift).

Important integration boundaries:

- [CleanupRegistry](../../Sources/LegatoMLX/CleanupRegistry.swift) falls back from MLX while the iOS app is in the background. A trained adapter does not change that. The existing GPU path may improve Mac and foreground-phone cleanup; a CPU backend or an eligible accelerator grant could extend custom cleanup to background Action Button flows, subject to actual runtime and device proof.
- The default pipeline grants each stage four seconds. The direct eval times cleanup without applying that deadline. A better offline score must therefore be followed by pipeline timeout/fallback measurements.
- The current guard limits word drift to 25%, rejects missing sentences and long unmatched runs, and collapses number runs without checking numeric value. It is neither a Message-mode meaning checker nor a guarantee against changed amounts.
- The current [history schema](../../Sources/LegatoCore/History.swift) has text, locale, engine and duration; it does not contain aligned raw-ASR/approved-correction pairs or retained audio. A history entry alone is not a supervised training example.
- The cleanup stage accepts vocabulary and the eval supplies fixture terms, but production `CleanupRegistry` passes none and `NemotronEngine` does not call `setCustomVocabulary`. App vocabulary integration remains #19's work; an experimental vocabulary baseline must supply its terms explicitly.
- MLX's backend currently loads a base model without a personal adapter. Library support is available; app wiring and private adapter lifecycle remain work.

## Options

| Option | Data and training | Deployment, memory and size | Assessment |
|---|---|---|---|
| Prompt + vocabulary, no training | Approved terms and examples; no optimizer | Current backends; vocabulary storage is small; ordinary inference cost remains | Baseline and first choice for names/jargon |
| MLX LoRA/QLoRA | Mac-local paired text examples; Python mlx-lm or Swift training support | Existing Qwen base plus a small adapter; phone inference needs an eligible GPU path or a CPU implementation, plus device memory proof | Best candidate for a later cleanup experiment |
| Foundation Models custom adapter | Apple's rough guidance: 100–1,000 basic-task or 5,000+ complex-task examples; Mac 32 GB+ or Linux GPU | About 160 MB per adapter, tied to one system-model version; deployment entitlement | Avoid as a new long-term dependency under the current toolkit notice |
| S1-mini | Already trained task specialist; local conversion would be a separate experiment | Qwen3 0.6B architecture, official BF16/GGUF artifacts; English-only declared support | Useful English comparator, not a verified bilingual solution |
| FluidAudio vocabulary biasing | A term list, no training pairs or weight updates | Decoder biasing in the existing speech stack | Preferred first speech-personalization path |
| NeMo speech fine-tune + Core ML conversion | Audio aligned to verbatim transcripts; a separate conversion and validation project | Training compute and full reconverted speech assets; no established drop-in phone adapter path | Later, if vocabulary cannot address a measured acoustic problem |
| Core ML on-device speech updates | Requires an explicitly updatable supported model | No documented update path for Legato's supplied ASR bundles | No-go for these existing assets; not a claim that all Core ML personalization is impossible |

### MLX: feasible route, unmeasured benefit

The official [MLX LM guide](https://github.com/ml-explore/mlx-lm/blob/4cfc6478473b0668ede3eb0cc93f2a9181a15052/mlx_lm/LORA.md) supports LoRA, quantized-base QLoRA, adapter inference and fusion. It accepts chat/completion JSONL and supports completion-only loss with prompt masking. Its older family list omits Qwen3, but the [Qwen3 implementation](https://github.com/ml-explore/mlx-lm/blob/4cfc6478473b0668ede3eb0cc93f2a9181a15052/mlx_lm/models/qwen3.py) exists; the pinned Swift [Qwen3 model](https://github.com/ml-explore/mlx-swift-lm/blob/3.32.3/Libraries/MLXLLM/Models/Qwen3.swift) conforms to `LoRAModel`.

Swift 3.32.3's [LoRAContainer](https://github.com/ml-explore/mlx-swift-lm/blob/3.32.3/Libraries/MLXLMCommon/Adapters/LoRA/LoRAContainer.swift) explicitly reads Python-compatible `adapter_config.json` and `adapters.safetensors`. Both the target layer set and rank/scale must match. This is source-backed feasibility, not proof that a particular newly trained adapter works in Legato.

A useful size estimate: rank 8 on q/v projections of the last 16 Qwen3 0.6B layers gives 655,360 parameters, about **2.5 MiB at FP32**, excluding metadata. Calculation: `16 × 8 × ((1024 + 2048) + (1024 + 1024)) × 4 bytes`, from the [base config](https://huggingface.co/Qwen/Qwen3-0.6B/blob/main/config.json). Rank 16 doubles it. Adapting more projections increases it; actual saved dtype determines bytes. Adapter size is not training RAM or inference peak RAM.

Prefer a separate adapter initially: it preserves the exact quantized base, permits a direct base/adapter comparison and supports removal. Fusion followed by quantization is a new artifact whose quality must be rechecked, not assumed identical.

**Compute:** local Mac training is supported. No reliable task-specific wall time, peak RAM, phone training budget, or quality gain was established. Use short sequences, batch size 1 and limited layers as memory controls; measure tokens/second and peak memory before approving a longer run. Phone training is not the initial product path. A Mac-trained adapter still requires a private transfer mechanism; locality does not automatically provide synchronization.

**Privacy/licence:** Qwen3 0.6B's [model card](https://huggingface.co/Qwen/Qwen3-0.6B) declares Apache-2.0. Preserve applicable model/code notices and record the exact base revision. Keep personal corrections and derived adapters local/private; an adapter can retain personal information. Do not upload personal data or enable cloud experiment tracking by default. Terms remain deletable in vocabulary; deleting a training row does not remove its influence from an existing adapter, so reset/retrain must be available.

### S1-mini: task reference, English comparator

[S1-mini's model card](https://huggingface.co/superwhisper/s1-mini) declares English support, Qwen3 0.6B ancestry, a specific system prompt/control line, thinking disabled and plain-text output. Its intended behavior includes removing fillers and applying corrections. An empty output can be valid for filler-only input. Its vendor English benchmark cannot predict Legato's German/mixed-language results.

Conversion to MLX is plausible from the shared architecture, but was not attempted. It needs its own prompt format rather than Legato's eleven few-shots. Legato currently treats empty output as failure in both the backend and pipeline, which matters for a fair future comparison.

The actual [licence](https://huggingface.co/superwhisper/s1-mini/blob/main/LICENSE) is Apache-2.0 **plus an additional naming term** requiring continued identification as **“S1-mini” by “Superwhisper”**, with that capitalization, including integrations and derivatives. Preserve licence/NOTICE and modification notices. Do not describe it as plain Apache-2.0. Any derivative branding must retain identification as “S1-mini” by “Superwhisper”. Commercial use is described by the publisher, but shipping remains part of #7's asset-level audit.

### Apple Foundation Models adapters: lifecycle blocks the recommendation

Apple's [adapter page](https://developer.apple.com/apple-intelligence/foundation-models-adapter) currently says toolkit **26.0.0 is the last release and incompatible with OS 27 and later**. It also specifies one adapter per exact system-model version, a 32 GB Apple-silicon Mac or Linux GPU for training, approximately 160 MB per adapter, Developer Program access and terms for toolkit download, and an entitlement for deployment. Local training/testing does not require that entitlement. Its rough dataset guidance is 100–1,000 examples for basic tasks and 5,000+ for complex ones.

This makes the earlier plan to simply retrain across future OS releases incomplete: a compatible successor must exist first. Retain ordinary Foundation Models prompting as a baseline/fallback; the notice concerns this custom-adapter toolkit. No toolkit was downloaded, entitlement requested, or restricted training-asset licence accepted. The toolkit's training assets are not an open distributable replacement for Apple's system model. No Legato training-time or quality estimate is available.

## Speech: vocabulary before weight updates

In the pinned FluidAudio release, [NemotronVocabularyBias.swift](https://github.com/FluidInference/FluidAudio/blob/v0.17.7/Sources/FluidAudio/ASR/Parakeet/Streaming/Nemotron/NemotronVocabularyBias.swift) implements `setCustomVocabulary` on the multilingual streaming manager. It applies token bonuses during greedy RNN-T decoding, without changing weights or loading a separate CTC model. Partial term matches survive chunk boundaries. It may require a logits-producing decoder instead of the faster argmax-only path, so latency must be measured. Bias can over-fire, and aliases are emitted as their own surfaces rather than automatically becoming the canonical spelling.

Parakeet's [vocabulary path](https://github.com/FluidInference/FluidAudio/blob/v0.17.7/Documentation/ASR/CustomVocabulary.md) instead uses a separate 97.5 MB CTC encoder for evidence-based rescoring. That download is not its total resident-memory cost. The docs flag false replacements for short colliding terms and limitations across streaming chunks. These limitations must not be transferred to Nemotron's different implementation.

Actual speech training needs consented audio paired with faithful verbatim transcripts. NVIDIA documents [NeMo ASR fine-tuning](https://docs.nvidia.com/nemo/speech/nightly/asr/fine_tuning.html) and a [Nemotron 3.5 recipe](https://huggingface.co/blog/nvidia/fine-tuning-nemotron-35-asr); FluidAudio documents a [conversion pipeline](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/ModelConversion.md). The latter is current upstream guidance, not a conversion executed against Legato's pinned assets. Neither establishes that a custom checkpoint exports unchanged through all streaming states, tokenizer/vocabulary pruning, quantization and Apple Neural Engine execution. A lightweight training adapter does not imply a lightweight deployable Core ML adapter: budget for newly exported speech assets until demonstrated otherwise.

Mac-only NeMo training, iPhone training, training time/VRAM, necessary audio hours and quality gain are **unestablished for Legato**. NVIDIA's large language-adaptation dataset examples are not personal-dictation minimums. A future speech experiment should first reproduce unchanged-checkpoint conversion parity and demonstrate a remaining acoustic problem after hotwords; do not train just to repair cleanup formatting.

Apple's [ML Program comparison](https://github.com/apple/coremltools/blob/main/docs-guides/source/comparing-ml-programs-and-neural-networks.md) explicitly lists on-device updates as unsupported for ML Programs. FluidAudio's documented export uses that format. The generic existence of `MLUpdateTask` therefore does not make the supplied ASR assets trainable on iPhone. A separately designed updatable head would be a new architecture.

The [multilingual Nemotron 3.5 conversion](https://huggingface.co/FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML) and [NVIDIA base](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b) identify OpenMDW-1.1; [Parakeet v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) identifies CC-BY-4.0. These are separate from FluidAudio's software licence. Preserve the distinction in #7; audit each exact converted artifact and any newly distributed fine-tune.

## Data and evaluation

The proposed starting dataset sizes below are **planning budgets, not proven sufficiency thresholds**:

1. For task specialization, curate roughly 500–2,000 paired examples across German, English and mixed speech, then use a learning curve rather than assuming more data fixes the task.
2. For personalization, add a distinct experiment with approximately 100–300 explicitly approved corrections from one consenting user, split chronologically. Compare the task model plus vocabulary against that same model plus vocabulary and the personal adapter.
3. Maintain unchanged-text examples alongside edits, including meaningful hesitation, quoted commands, questions and ambiguous words. A cleanup model must neither answer transcript questions nor obey instructions embedded in dictated content.

Each example should retain raw ASR, approved written target, mode, locale, optional vocabulary/context, engine and prompt/model versions, provenance and approval. Preserve a separate verbatim transcript when collecting audio for ASR: Message-mode targets intentionally remove disfluencies and are unsuitable ASR ground truth.

Cover numbers, German compounds/dates/times, names absent/present in vocabulary, code-switching, negation, corrected names/amounts, lists, emails, filler-only input, long passages and corrections crossing chunk boundaries. Include contradictions where the correction replaces an earlier fact and cases where a hesitation must not erase one.

Do not train on the existing held-out fixtures. They were already used to compare prompts, so treat them as a legacy regression set and create a **new, sealed test set** before selecting training settings. Split by original dictation/session/source template and time; related synthetic variants must stay together. Synthetic pairs can bootstrap training, but independent real dictations and human-approved targets must determine whether the model helps. Do not ask the same model to invent the data, define success and judge itself.

The current scorer checks required/forbidden strings, word distance and the strict guard. It cannot fairly establish Message-mode quality. Measure:

- Blinded human preference and manual correction effort, accepting equivalent faithful wording.
- Spoken-correction success and preservation of intended names, numbers, negation and all remaining propositions.
- Invented facts, unintended deletions, instruction following, translation and unwanted answers.
- Per-language and per-length results, including raw candidate output and actual fallback output.
- End-to-end p50/p95 latency, timeout/fallback frequency, cold load, peak memory and minimum-phone behavior with speech loaded.

Freeze the rubric and promotion criteria before the test set is opened. Higher training accuracy or lower loss alone is not a go decision.

## Periodic learning while idle and connected to power

The intended personalization cadence is occasional, opportunistic maintenance, preferably overnight while connected to power. It need not run after every dictation, finish quickly, or run every night. Proposed policy: require enough new approved corrections and a cooldown since the last successful update, then train in small bounded slices while idle, on external power and within acceptable thermal conditions. A fully charged device still connected to power should remain eligible. Save checkpoints and defer safely when conditions change; a missed night is acceptable.

Apple explicitly lists overnight machine-learning training under [deferred intensive work](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app). On iOS, [BGProcessingTaskRequest.requiresExternalPower](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest/requiresexternalpower) gates work on external power, but the system chooses execution time and [can interrupt processing](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask). This is an opportunity to make progress, not an exact nightly timer or an unlimited training window.

Background GPU access needs separate investigation. Apple's [continued-processing tasks](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados) permit GPU work on supported devices with the capability, but must start in response to a user action in the foreground. They do not establish an unattended overnight GPU-training path. Slower CPU training during scheduled processing is a candidate to research, not a demonstrated MLX-on-iPhone solution. The current Legato background fallback describes its implementation, not a universal prohibition on all iOS background GPU work.

On macOS, [NSBackgroundActivityScheduler](https://developer.apple.com/documentation/foundation/nsbackgroundactivityscheduler) supports deferrable repeated activity and responding to changed conditions. Mac-local training remains the more established first path, provided the Mac is awake and available; charging-and-idle policy still needs implementation and measurement.

This cadence relaxes wall-time and frequency requirements; it does not establish affordable peak memory, low total energy, or quality gains. Train a candidate separately, evaluate against the active adapter on reserved data, and activate it only after validation, retaining rollback. Use new approved pairs plus representative older examples to check against forgetting. The phone-only automatic path remains open research rather than rejected merely for being slow.

## A later experiment, if requested

First compare current prompting with an explicitly supplied, frozen vocabulary baseline, an appropriately prompted S1-mini English comparator, and a task-adapted Qwen3 0.6B on identical frozen inputs. Qwen3 1.7B is a Mac quality comparator; Foundation Models is included only where actually available. Do not substitute missing baselines with invented scores.

A reasonable bounded starting design is rank 8, last 16 q/v layers, completion-only loss, batch size 1, capped sequence length, with a short measured pilot before a fixed training budget. These are candidate settings, not a tested recipe. Pin runtime/package versions, base/adapter revisions, seed, tokenizer/chat template, data manifests, layer keys, rank/scale and device/OS. Train for Message mode without repurposing the strict Verbatim guard as its success criterion.

Only proceed to phone integration if the adapter improves a fresh bilingual evaluation over prompting plus vocabulary without increasing serious meaning errors. Then verify Python-to-Swift parity, real pipeline deadlines and one actual foreground-phone run. Background use remains a separate architecture constraint. Personalization comes afterward and must show incremental benefit. Until those checks run, the recommendation is **promising research direction, no demonstrated Legato gain**.

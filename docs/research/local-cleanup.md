# Dictation cleanup off Claude (#228): measured results

**Verdict, round 2 (open-weight models):** on this Mac, 4B models reach Haiku's level on lines, 8–9B models beat Haiku, and an open-weight teacher comes close to Sonnet on lines. **Student: Gemma 4 E2B with the compact prompt**: 71 % term recall on lines and takes (Haiku 76 % / 88 %), all 96 outputs accepted by the guards, p50 0.4 s with the cached prompt prefix, 3.1 GiB; the gap to Haiku on takes is what fine-tuning has to close. **Teacher: GLM-5** on Bedrock (MIT; 84.7 % / 88.3 % term recall on lines / takes against Haiku's 76.2 % / 87.5 % and Sonnet's 86.7 % / 90.7 %). The 8–9 B models (Ministral 3 8B, Qwen3.5-9B) already beat Haiku locally, at 1.2–1.3 s p50 and about 6–7 GiB.

**Fine-tuning pilot (2026-11-28):** a LoRA on Gemma 4 E2B, trained on 500–2,000 of Jakob's own dictations cleaned by GLM-5 in eu-north-1, brings the student from 8.5 % to 5.0 % WER against the teacher on 200 real held-out dictations (Haiku 5.2 %), lifts fixture term recall by about 3 points at 1,000 examples, and flattens after 500. Method, learning curve and recommendation: [local-fine-tuning.md](local-fine-tuning.md#lora-pilot-on-real-dictation-228-2026-11-28).

**Verdict, round 1 (Apple's model):** Apple's on-device model was wired end to end and guarded. On the M1 Pro it is too slow and too weak to replace Claude: most lines take longer than the app waits, every take timed out, and its term recall was a quarter of Haiku's. It kept the language: in 77 returned texts the model translated once, English into German, and the guard caught it. It never wrote a lead-in. It does not ship: the apps offer Haiku and Sonnet only, and `LegatoOnDevice` survives as an eval arm (`scripts/dev/cleanup-eval`).

## iPhone pilot: llama.cpp on the CPU (2026-11-30)

The tuned student (Gemma 4 E2B + the n1000 LoRA) on an iPhone 17 (A19), in the keyboard condition (Legato in the background, its keyboard in a host app). It ships as the opt-in Debug engine "Local (pilot)" ([setup](../../scripts/dev/local-llama.md)).

- **Runtime.** MLX on the CPU is unusable: 28–44 s a line. Core ML on the Neural Engine is 2–3× slower than llama.cpp on the CPU: the A19 refuses batched prefill and the head chunk, which falls back to the CPU ([ane-cleanup.md](ane-cleanup.md#gemma-4-e2b-on-core-ml-2026-11-29)). **llama.cpp b12843**, built for the A19 (`armv8.6-a+dotprod+i8mm`), CPU only, Q5_K_M with 4 threads (as fast as 6, cooler), the model pre-warmed while the microphone is armed: lines take about 1.0–1.2 s.
- **Prompt (kept difference).** The local engine keeps its fixed trained prompt: the person's personal instructions go to every Claude cleanup (`CleanupSettings`), never to the local model, which was trained without them. Instruction passes (a hold, a spoken instruction) always go to Claude.
- **Sections.** Every call is cut into sections of whole sentences up to about 25 words (`DictationSections`), each cleaned alone with the line prompt and its own timeout; a section that fails stands raw. A take shows its first section after about 1.25 s instead of waiting for the whole take.
- **Quality** (Mac `cleanup-eval`, term recall lines / takes): Q6_K 76.6 % / 77.0 %, Q5_K_M 75.0 % / 75.4 % whole and 74.2 % sectioned (`--sections`). Q5_K_M is the default: about 1.5 points below Q6_K at about 200 MB less and faster takes.
- **Context** (2026-11-30). Sections now carry a short continuous context, though the adapter was trained without one (`DictationSections.Context`: the last 2 sentences before the section, chunk passes' frozen sentences included, and at most 200 characters of text before it). On the Mac (llama.cpp b12843 `llama-server`, Metal, Q5_K_M + n1000 adapter, background priority, 48 fixtures, each text's sections chained), term recall is 73.8 % / 73.8 % with context against 74.2 % / 74.2 % without it (183 against 184 of 248 terms), with 53 must-not violations against 51. Six of 214 sections fell back to raw words through the guard, which also rejects a result that repeats its context, and no landed text repeated a sentence. The context costs 36 prompt tokens per section call (528 against 492, 436 of them from the cache in both runs). The Mac shows no time cost (mean 940 ms per call in both runs). It is on by default; `local-cleanup-config context=0` turns it off.
- **Chunk mode** ("Clean as I speak, send when I tap") hides the latency behind speech: a pass cleans the open words once 8 new final words came with an admitted pause or a sentence end, after 20 new final words alone, or after a 2 s pause over any new words (`LiveChunking`; all three are guesses to tune), over a window of about 40 raw words that overlaps the previous pass. A sentence two passes agree on freezes and is not cleaned again. The preview shows the cleaned text; nothing goes to the field without a gesture, and a swipe right inserts exactly what the preview shows. Soniox endpoints come within 1 s (`max_endpoint_delay_ms`), so pauses start passes sooner.

## Mac pilot: the same engine on Metal (2026-11-30)

The iPhone's engine and router (`Apps/Shared/LocalCleanup/`) run in the Mac's Debug opt-in build ([setup](../../scripts/dev/local-llama.md)) with every layer on Metal. Measured headless on the MacBook Pro M1 Pro (32 GB) through that shared code: a scratch harness drove `LocalPilotCleaner` (sections with context, guards, timeouts) over the 48 dev + heldout fixtures as lines and as takes, scored with `cleanup-eval`'s scorer and guards. llama.cpp b12843 (`macos-arm64` slice), n1000 adapter, 4 threads, flash attention auto, `nice -n 10`, while other builds ran (1-min load average 5–52 across runs). Two runs per base; ranges show both.

| base | term recall lines / takes | must-not viol. | raw sections | section call p50 / p95 ms | first token p50 ms | decode tok/s | load ms (model + adapter + prefix) | resident MiB | footprint MiB |
|---|---|---|---|---|---|---|---|---|---|
| Q5_K_M, Metal | 73.8 % / 73.0–73.8 % | 53–54 | 3–5 of 107 | 530–745 / 880–1,203 | 70–98 | 34–47 | 3,440–4,410 | 3,680–3,760 | 330–345 |
| **Q6_K, Metal** | **75.0 % / 75.0 %** | 50 | 4 of 107 | 489–582 / 951–1,073 | 74–83 | 43–51 | 2,190–3,450 | 3,900–3,970 | 329–336 |
| Q5_K_M, CPU only (1 run) | 70.6 % / 73.8 % | 54–56 | 5–9 of 107 | 1,710–2,454 / 3,333–3,709 | 725–1,106 | 15–22 | 3,630 | 5,310 | 1,945 |

- **Default on the Mac: Q6_K.** It is as fast as Q5_K_M per section on Metal and keeps 1.2 points more term recall with fewer must-not violations, for about 280 MiB more resident memory (the base is memory-mapped: resident counts its pages, the footprint does not). The iPhone keeps Q5_K_M. Q8_0 was not measured (no Q8_0 base on this Mac).
- **Parity.** Q5_K_M lines score exactly as the earlier `llama-server` run with context (183 of 248 terms, 53 violations), so the app's own template and engine match that method. A take is the same sections as a line, so its quality matches unless a section times out under load (the second Q5_K_M run lost two sections to raw words).
- **Load.** The first load after a build or reboot took 9.1 s wall: Metal compiles ggml's embedded shader library once (about 5–6 s). Later loads took 2.3–4.5 s wall. The model loads when dictation warms up and stays 5 minutes after the last call.
- **CPU only** is 3–5× slower per section on the Mac and loses sections to timeouts, so Metal stays the default (`dictation.localCleanup.gpuLayers`).

## Round 2: small open-weight models and open-weight teachers

### Environment and method

| | |
|---|---|
| Machine | MacBook Pro M1 Pro, 32 GB, macOS 26.6.2 (25G83), in normal use by Jakob during the runs (1-min load 1.9–6.8 at the start and end of the timed runs; recorded per run) |
| Toolchain | Xcode 27.2 (27B52), Swift 6.4.2 (`.xcode-version` pins 26.6, not installed); uv 0.9.7 |
| Local runtime | `mlx_lm.server` from **mlx-lm 0.32.2** (MLX 0.32.5, Python 3.12) via `scripts/dev/cleanup-eval/serve-local.sh` (`uv run --with mlx-lm==0.32.2`), MLX memory limit 13 GiB, prompt cache 2 GB, one server at a time, a fresh server per prompt variant |
| Teachers | Amazon Bedrock Converse through `scripts/dev/cleanup-eval/bedrock-bridge.py` (boto3 1.44.13, PEP 723, default AWS credentials), background priority |
| Eval | `cleanup-eval run --engines chat --splits dev,heldout --modes line,take`: 48 fixtures × line and take = 96 calls per arm, sequential |
| Prompts | `full`: the shipped line and take prompts (`DictationCleanupPrompt`), with `DictationCleanupPrompt.textReplyRules` appended because a chat model replies in plain text instead of calling `submit_sentence`. `compact`: `Sources/LegatoAgent/Prompts/dictation-cleanup-compact.md`, the same rules in 2.0k characters (the line prompt has 5.5k), two examples, explicit "keep the input language, return only the text" |
| Settings | Temperature 0; thinking off (`chat_template_kwargs.enable_thinking=false` for every local model; Kimi K3.1 `reasoning_effort: none`, no temperature, which it rejects). No reply in any arm held thinking text |
| Date | 2026-11-28 |

Scoring is round 1's: the same scorer and guards (`DictationCleanupGuard`, `DictationTakeGuard`); every quality column scores the text that would land (the raw input when the guard rejects). The Claude numbers are round 1's, not re-run: Claude answers lines through its forced `submit_sentence` tool, the chat arms in plain text. The table below combines dev and heldout; Haiku and Sonnet are combined from round 1's per-split rows, weighted by term and reference-word counts.

**Prompt cache.** `mlx_lm.server` stores the KV state at the end of the system prompt (it snapshots that boundary, so it also works for Qwen3.5's hybrid recurrent layers) and reports the reuse as `cached_tokens`. It worked for every model: after the first call of each prompt, 76–92 % of all prompt tokens came from the cache. "Cold first call" is the first request after the server loaded the model. "First take, uncached prompt" is the first take, when the model is warm but the take prompt is not yet cached; every later call reads the cached prefix, so p50 and p95 are warm and cached.

Raw results (outputs, scores, token counts; no credentials) are in `scripts/dev/cleanup-eval/results/`, Bedrock's per-call token log in `results/bedrock-usage-*.jsonl`.

**Not run:** LFM3-1.7B. mlx-lm 0.32.2 (the latest release) cannot load it ("Model type lfm3 not supported"); support is in review in ml-explore/mlx-lm#2016, and Liquid's card points to mlx-vlm instead. GLM-5.3: Bedrock refuses it for this account ("not available for this account") in both regions, so GLM-5 (us-east-1) stood in.

### Small models, full against compact prompt (dev + heldout, 48 lines and 48 takes each)

| model | prompt | pass | must-contain line / take | must-not viol. | WER | cased WER | language kept | lead-ins | guard accepted | p50 ms line / take | p95 ms line / take | cold first call ms | first take, uncached prompt ms | prompt tokens from cache | MLX peak GiB |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Qwen3.5-4B | full | 33/96 | 76.6% / 76.6% | 46 / 47 | 5.5% / 5.4% | 5.9% / 5.7% | 100.0% | 0 | 96/96 | 754 / 715 | 3097 / 3205 | 8093 | 7174 | 92.1% | 4.5 |
| Qwen3.5-4B | compact | 34/96 | 77.0% / 77.0% | 46 / 46 | 5.8% / 5.7% | 6.0% / 6.0% | 100.0% | 0 | 96/96 | 704 / 699 | 2974 / 2944 | 4935 | 3597 | 83.0% | 3.5 |
| Gemma 4 E4B | full | 26/96 | 72.2% / 71.8% | 60 / 60 | 6.3% / 6.1% | 6.5% / 6.3% | 100.0% | 0 | 96/96 | 800 / 801 | 3416 / 3750 | 8992 | 6373 | 92.4% | 5.2 |
| Gemma 4 E4B | compact | 24/96 | 70.6% / 70.6% | 60 / 60 | 6.6% / 6.1% | 7.0% / 6.6% | 100.0% | 0 | 96/96 | 818 / 818 | 3445 / 3984 | 7566 | 3984 | 76.4% | 4.9 |
| Qwen3.5-2B | full | 3/96 | 37.1% / 25.0% | 96 / 115 | 7.0% / 7.0% | 19.7% / 22.6% | 100.0% | 0 | 95/96 | 444 / 395 | 1973 / 1686 | 4294 | 3564 | 92.1% | 2.5 |
| Qwen3.5-2B | compact | 10/96 | 60.9% / 56.5% | 65 / 74 | 6.9% / 6.7% | 10.5% / 11.9% | 100.0% | 0 | 95/96 | 338 / 346 | 1363 / 1368 | 2316 | 1631 | 83.0% | 1.7 |
| Gemma 4 E2B | full | 13/96 | 30.6% / 68.5% | 108 / 60 | 7.3% / 6.7% | 24.4% / 7.7% | 100.0% | 0 | 79/96 | 497 / 418 | 2375 / 1968 | 3650 | 2851 | 92.4% | 3.4 |
| Gemma 4 E2B | compact | 24/96 | 71.4% / 70.2% | 60 / 60 | 6.8% / 6.9% | 7.4% / 7.5% | 100.0% | 0 | 96/96 | 433 / 441 | 1978 / 2167 | 2713 | 2333 | 76.4% | 3.1 |
| Ministral 3 8B | full | 52/96 | 83.5% / 85.9% | 29 / 25 | 4.0% / 3.5% | 5.6% / 4.8% | 100.0% | 1 | 95/96 | 1317 / 1278 | 5481 / 8369 | 15542 | 14607 | 91.2% | 7.1 |
| Ministral 3 8B | compact | 51/96 | 84.7% / 80.2% | 27 / 36 | 4.1% / 4.0% | 5.1% / 5.8% | 99.0% | 1 | 94/96 | 1358 / 1245 | 5772 / 5335 | 11448 | 6938 | 85.7% | 5.7 |
| Qwen3.5-9B | full | 44/96 | 79.8% / 85.9% | 39 / 24 | 5.1% / 2.7% | 5.6% / 3.3% | 100.0% | 0 | 96/96 | 1194 / 1171 | 4810 / 5403 | 14616 | 12235 | 92.1% | 6.9 |
| Qwen3.5-9B | compact | 52/96 | 84.3% / 84.3% | 30 / 28 | 3.4% / 3.3% | 3.6% / 3.6% | 100.0% | 0 | 96/96 | 1314 / 1302 | 5057 / 5322 | 9729 | 6147 | 83.0% | 5.9 |
| Ministral 3 3B | full | 15/96 | 67.3% / 42.7% | 50 / 83 | 8.3% / 8.0% | 11.2% / 20.3% | 97.9% | 0 | 94/96 | 610 / 589 | 2874 / 3586 | 6729 | 5846 | 91.2% | 4.2 |
| Ministral 3 3B | compact | 12/96 | 40.3% / 37.9% | 102 / 105 | 11.5% / 11.4% | 20.4% / 20.5% | 58.3% | 4 | 55/96 | 621 / 579 | 2587 / 2519 | 3759 | 2519 | 85.7% | 2.9 |
| Apple on-device | compact | 5/96 | 33.9% / 1.2% | 110 / 161 | 7.8% / 8.4% | 18.9% / 32.8% | 91.5% | 0 | 43/96 | 10503 / 3945 | 20567 / 6078 | 14948 | take deadline | – | – |

Claude, round 1 (combined from the per-split rows): Haiku 17 + 28 pass, term recall 76.2 % / 87.5 %, 50 / 25 violations, WER 5.6 % / 3.0 %, p50 about 1.6 s / 0.9 s; Sonnet 31 + 36 pass, 86.7 % / 90.7 %, 28 / 17 violations, WER 2.6 % / 1.8 %, p50 about 2.1 s / 1.1–1.3 s. All 96 Claude outputs per engine passed the guards.

What the numbers say:
- **The compact prompt is what makes the ~2B models usable.** On the full prompt, Gemma 4 E2B wrote `submit_sentence({...})` or `sentenceID:… sequence:…` into 14 of 48 lines (the guard rejected 17) and Qwen3.5-2B left most numbers and capitals unfixed (25–37 % recall). With the compact prompt both clean every line as text: Gemma 4 E2B 71 %, Qwen3.5-2B 57–61 %. The compact prompt also cuts the uncached first take by 18–57 % (fewer tokens to prefill). For 4B and larger the two prompts score within a few points.
- **Ministral 3 3B with the compact prompt translated**: 40 English or mixed texts came back in German (language kept 58 %), probably pulled by the German first example; the guard rejected them. On the full prompt it kept the language but scored 43–67 %.
- **The 8–9B models beat Haiku**: Ministral 3 8B (full) 83.5 % / 85.9 % and Qwen3.5-9B (compact) 84.3 % / 84.3 %, both near Sonnet on lines. Qwen3.5-4B and Gemma 4 E4B land at Haiku's line level (72–77 %) but below it on takes.
- **The misses are mostly numbers.** Across arms the leading must-not violations are spoken numbers left as words ("vierzehn", "two hundred"); the shared prompts never ask for digits, so the fixtures' digit terms stay hard for every model, Claude included.
- **Latency with a cached prefix fits the app's 6 s line deadline** for every model at p50; the 8–9B models' p95 reaches 4.8–8.4 s, near or over it. Uncached, a 4B model needs 3.6–7.2 s and an 8–9B model 6–15 s for the first take: the prompt prefix must be cached (or trained into the weights) on any device.
- **Peak memory** (MLX's own peak, weights plus KV caches, read every 5 s): 1.7–3.5 GiB at 2–4B, 5.7–7.1 GiB at 8–9B.
- **Apple's model on the compact prompt** (last row; guided generation, the app's take deadline): the prompt shrinks from 1571 to 613 counted tokens for a bare line (1351 to 610 for a take), and term recall on lines rises from 21.7 % / 40.2 % (round 1, dev / heldout) to 26.5 % / 48.8 %. Lines still take 10.5 s at p50 (round 1: 11.7–18.1 s), all 47 returned lines ran past the 6 s line deadline, and every take stopped at its deadline (`timed_out`, scored as raw). Four returned lines changed language, and the guard rejected them; one line failed with `unsupportedLanguageOrLocale`, as in round 1. The compact prompt does not rescue it.

### Teachers on Bedrock, full prompt, against Claude (round 1)

| engine | mode | split | n | pass | must-contain | violations | guard rejected | WER | cased WER | p50 ms | p95 ms |
|---|---|---|---|---|---|---|---|---|---|---|---|
| glm-5 | line | dev | 32 | 19 | 84.3% | 19 | 0 | 3.2% | 3.6% | 925 | 2219 |
| glm-5 | take | dev | 32 | 22 | 86.7% | 18 | 0 | 2.6% | 2.8% | 907 | 4469 |
| glm-5 | line | heldout | 16 | 9 | 85.4% | 8 | 0 | 2.4% | 3.1% | 772 | 24042 |
| glm-5 | take | heldout | 16 | 9 | 91.5% | 8 | 0 | 2.4% | 2.5% | 842 | 4488 |
| qwen3-235b-2507 | line | dev | 32 | 12 | 74.7% | 33 | 0 | 6.0% | 6.2% | 458 | 1675 |
| qwen3-235b-2507 | take | dev | 32 | 10 | 69.9% | 38 | 0 | 7.1% | 8.0% | 470 | 1877 |
| qwen3-235b-2507 | line | heldout | 16 | 5 | 78.0% | 19 | 0 | 3.9% | 4.1% | 451 | 2565 |
| qwen3-235b-2507 | take | heldout | 16 | 5 | 74.4% | 18 | 0 | 3.8% | 6.8% | 419 | 2877 |
| deepseek-v3.2 | line | dev | 32 | 10 | 71.1% | 36 | 0 | 6.9% | 7.3% | 1073 | 3640 |
| deepseek-v3.2 | take | dev | 32 | 9 | 69.9% | 35 | 0 | 6.7% | 7.1% | 1137 | 2920 |
| deepseek-v3.2 | line | heldout | 16 | 6 | 81.7% | 16 | 0 | 3.3% | 3.5% | 973 | 3045 |
| deepseek-v3.2 | take | heldout | 16 | 8 | 84.1% | 14 | 0 | 2.8% | 2.8% | 1040 | 5365 |
| kimi-k3.1 | line | dev | 32 | 10 | 66.3% | 42 | 1 | 7.1% | 8.6% | 851 | 2608 |
| kimi-k3.1 | take | dev | 32 | 11 | 71.1% | 38 | 0 | 7.1% | 7.4% | 1334 | 5684 |
| kimi-k3.1 | line | heldout | 16 | 6 | 78.0% | 18 | 1 | 3.3% | 4.1% | 1668 | 16402 |
| kimi-k3.1 | take | heldout | 16 | 5 | 80.5% | 17 | 0 | 3.6% | 3.6% | 1501 | 14998 |
| haiku (round 1) | line | dev | 32 | 10 | 72.9% | 35 | 0 | 6.8% | 7.3% | 1669 | 2696 |
| haiku (round 1) | take | dev | 32 | 18 | 85.5% | 17 | 0 | 3.6% | 4.0% | 875 | 1883 |
| haiku (round 1) | line | heldout | 16 | 7 | 82.9% | 15 | 0 | 3.3% | 3.5% | 1611 | 3333 |
| haiku (round 1) | take | heldout | 16 | 10 | 91.5% | 8 | 0 | 1.9% | 2.2% | 935 | 2191 |
| sonnet (round 1) | line | dev | 32 | 20 | 83.1% | 21 | 0 | 3.2% | 3.4% | 2106 | 3304 |
| sonnet (round 1) | take | dev | 32 | 24 | 88.6% | 14 | 0 | 2.2% | 2.3% | 1274 | 2261 |
| sonnet (round 1) | line | heldout | 16 | 11 | 93.9% | 7 | 0 | 1.4% | 1.6% | 2179 | 3572 |
| sonnet (round 1) | take | heldout | 16 | 12 | 95.1% | 3 | 0 | 0.9% | 0.9% | 1060 | 2608 |

All teachers kept the speaker's language in every returned text and wrote no lead-in. Kimi K3.1's guard rejections are one dev line and one heldout line; Kimi also failed one call with an HTTP error in a discarded first run (re-run to count Bedrock's cache tokens). Teacher latency includes the network to eu-central-1 or us-east-1, ran at background priority and is not product latency; the p95 outliers (up to 24 s) are single slow responses.

**Weights licences** (Hugging Face cards, 2026-11-28):

| teacher | Bedrock ID (region) | licence | for synthetic training targets |
|---|---|---|---|
| GLM-5 | `zai.glm-5` (us-east-1) | MIT | yes, no conditions beyond the notice |
| Qwen3-235B-A22B-Instruct-2507 | `qwen.qwen3-235b-a22b-2507-v1:0` (eu-central-1) | Apache-2.0 | yes |
| DeepSeek V3.2 | `deepseek.v3.2` (us-east-1) | MIT | yes |
| Kimi K3.1 | `global.moonshotai.kimi-k3.1` (eu-central-1, global profile) | Kimi K3 licence family (modified MIT: Model-as-a-Service operators above US$20M revenue need an agreement; products above 100M MAU or US$20M monthly revenue must display "Kimi K3"; no restriction on outputs). Hugging Face lists K3 and K3.1-Pro; the base K3.1 card was not found | yes, with the attribution clause in mind |
| GLM-5.3 (not run) | `zai.glm-5.3` | GLM-5.3 licence (modified MIT with a Model-as-a-Service clause) | not reachable on this account |

**Best teacher: GLM-5.** It has the highest term recall of the open teachers on both modes (84.7 % lines, 88.3 % takes), the fewest violations (27 / 26) and the lowest WER (2.9 % / 2.5 %), with no guard rejection. That is above Haiku and close to Sonnet (86.7 % / 90.7 %), under the MIT licence, at about US$1.00 / 3.20 per million input / output tokens. Qwen3-235B, DeepSeek V3.2 and Kimi K3.1 land at or below Haiku (70–76 %). GLM-5 runs in us-east-1, so its requests leave the EU; the fixtures and the planned synthetic inputs hold no personal data.

**Best ~2B student: Gemma 4 E2B with the compact prompt.** 71.4 % / 70.2 % term recall (Haiku 76.2 % on lines), 96 of 96 outputs accepted, language always kept, no lead-in, WER 6.8 % / 6.9 %, p50 433 / 441 ms with the cached prefix, 2.7 s cold, 3.1 GiB peak on the Mac (2.3B effective, 5.1B total with per-layer embeddings). Qwen3.5-2B is the lighter alternative (1.7 GiB, p50 0.34 s) but 10–15 points weaker (60.9 % / 56.5 %) and unreliable on casing (cased WER 10–12 %). Google's Gemma 4 E2B card says Apache-2.0, while the mlx-community 4-bit conversion's card is tagged "gemma"; check that before redistributing converted or fine-tuned weights. Whether MLX-LM LoRA trains Gemma 4 E2B's per-layer-embedding architecture cleanly is unverified.

### Student choice for the LoRA pilot, and the next candidates

The pilot trains **Gemma 4 E2B** only. Three things make it the strongest phone-sized candidate: it has the best compact-prompt score of the ~2B models, its outputs pass the guards cleanly, and it answers in ~0.4 s with a cached prefix. It also tests the hardest question first. If tuning lifts a phone-sized model to Haiku, local cleanup can reach the iPhone. If it cannot, a larger model on the Mac remains.

Caveats:
- It has 5.1B total parameters and a 3.1 GiB peak, against Qwen3.5-2B's 1.7 GiB. Background memory limits on the iPhone may favour Qwen.
- LoRA support in mlx-lm is unverified.
- The licence tag of the conversion needs checking.

Candidates kept for the next round (Jakob, 2026-11-28):
- **Qwen3.5-4B, Mac-first.** Its base is already level with Haiku on lines (77.0 % vs 76.2 %). Plan one tuning run at the 2,000-example point to see whether it clears Haiku; that run is about 2–3 h at low priority (estimate). Mac-first is the more realistic path to shipping.
- **Qwen3.5-2B, the second phone candidate.** It has the weakest base (60.9 % / 56.5 %), so the most headroom, and the smallest footprint (1.7 GiB, p50 0.34 s).
- **Ministral 3 8B and Qwen3.5-9B** already exceed Haiku on lines untuned (84.7 % and 84.3 %). They are Mac-only (5.7–5.9 GiB).

### Bedrock tokens and cost (estimate)

Prices are the standard on-demand rates from AWS's public price list (`offers/v1.0/aws/AmazonBedrock`, 2026-11-28). Kimi K3.1 is not listed; Kimi K3's global rate stands in. Bedrock reads Kimi's repeated prompt prefix from its own cache; the discounted cache-read rate is not in the price list, so cache reads are priced as full input here, an upper bound.

| arm | region | calls | prompt tokens | of which cache reads | output tokens | est. cost USD |
|---|---|---|---|---|---|---|
| qwen3-235b-2507 | eu-central-1 | 96 | 138,098 | 0 | 5,367 | 0.05 |
| kimi-k3.1 | eu-central-1 (global profile); K3.1 not listed, Kimi K3 global price used | 96 | 140,690 | 139,729 | 7,231 | 0.53 |
| glm-5 | us-east-1 | 96 | 136,378 | 0 | 5,033 | 0.15 |
| deepseek-v3.2 | us-east-1 | 96 | 138,861 | 0 | 5,356 | 0.10 |
| kimi-k3.1 (first run, discarded) | eu-central-1 | 95 | 140,690 | – | 6,300 | 0.52 |
| smoke + probes (qwen3-235b smoke; ~20 tiny probe calls est. $0.01) |  | 4 | 6,167 | – | 621 | 0.01 |
| **total** | | | | | | **1.35** |

## Round 1: Claude against Apple's model

### Environment

| | |
|---|---|
| Machine | MacBook Pro M1 Pro, 32 GB, macOS 26.6.2 (25G83), Apple Intelligence on, in normal use (browser, other sessions; 1-min load 1.2–5.1 during the runs) |
| Toolchain | Xcode 27.2 (27B52), Swift 6.4.2, macOS 27.2 SDK (`.xcode-version` pins 26.6, which is not installed) |
| Eval | `scripts/dev/cleanup-eval` (`cleanup-eval run`, `cleanup-eval prompt-size`), the app's real cleaners: `SentenceCleanupClient` (Haiku 5.5, Sonnet 5.5, live API) and `OnDeviceSentenceCleaner` over `SystemOnDeviceModel` |
| Fixtures | 48 with must/must-not terms and a reference (`Fixtures/dev` 32, `Fixtures/heldout` 16: German, English and mixed, short and long) in line and take mode, plus #316's 30 staged-send samples (`samples.json`) = 126 calls per engine |
| Order | Haiku first (the baseline), then Sonnet, then on-device; each engine in its own process, so its first call is cold |
| Date | 2026-11-28 |

Every call ran back to back without the app's line deadline. The take deadline lives inside the cleaner (`DictationTakeLimits.timeout` − 0.3 s), so on-device takes stop there, as they do in the app. "Over timeout" counts calls that took longer than the app waits: 6 s for a line or send, the take limit for a take. "Language kept" and "lead-ins" judge the model's own text with the app's guard predicates (`DictationCleanupGuard.drift`: at least five words and at least 90 % recognizer confidence on both sides). Every other quality column scores the text that would land, which is the raw input when the guard rejects. WER is word edit distance to the reference over reference words; "cased" counts case.

### Results

| engine | mode | split | n | pass | must-contain | must-not violations | guard rejected | failed | language kept | lead-ins | WER | cased WER | p50 ms | p95 ms | cold ms | over timeout |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| haiku | line | dev | 32 | 10 | 72.9% | 35 | 0 | 0 | 100% | 0 | 6.8% | 7.3% | 1669 | 2696 | 2165 | 0 |
| haiku | take | dev | 32 | 18 | 85.5% | 17 | 0 | 0 | 100% | 0 | 3.6% | 4.0% | 875 | 1883 | – | 0 |
| haiku | line | heldout | 16 | 7 | 82.9% | 15 | 0 | 0 | 100% | 0 | 3.3% | 3.5% | 1611 | 3333 | – | 0 |
| haiku | take | heldout | 16 | 10 | 91.5% | 8 | 0 | 0 | 100% | 0 | 1.9% | 2.2% | 935 | 2191 | – | 0 |
| haiku | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 1545 | 2242 | – | 0 |
| sonnet | line | dev | 32 | 20 | 83.1% | 21 | 0 | 0 | 100% | 0 | 3.2% | 3.4% | 2106 | 3304 | 3970 | 0 |
| sonnet | take | dev | 32 | 24 | 88.6% | 14 | 0 | 0 | 100% | 0 | 2.2% | 2.3% | 1274 | 2261 | – | 0 |
| sonnet | line | heldout | 16 | 11 | 93.9% | 7 | 0 | 0 | 100% | 0 | 1.4% | 1.6% | 2179 | 3572 | – | 0 |
| sonnet | take | heldout | 16 | 12 | 95.1% | 3 | 0 | 0 | 100% | 0 | 0.9% | 0.9% | 1060 | 2608 | – | 0 |
| sonnet | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 1959 | 3761 | – | 0 |
| on-device | line | dev | 32 | 0 | 21.7% | 78 | 1 | 1 | 96.8% | 0 | 9.5% | 21.9% | 11742 | 37113 | 21716 | 29 |
| on-device | take | dev | 32 | 0 | 3.0% | 106 | 0 | 31 | 100% (1 returned) | 0 | 10.1% | 30.8% | 3944 | 6078 | – | 2 |
| on-device | line | heldout | 16 | 5 | 40.2% | 36 | 0 | 0 | 100% | 0 | 3.9% | 16.4% | 18071 | 32651 | – | 16 |
| on-device | take | heldout | 16 | 0 | 1.2% | 54 | 0 | 16 | – | 0 | 5.4% | 31.7% | 3933 | 7991 | – | 1 |
| on-device | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 11979 | 30464 | – | 30 |

Send samples carry no must-contain terms or reference, so for them "pass" only means no failure and no rejection.

**On-device failures.** Takes: 47 of 48 stopped at the app's take deadline (`timed_out`; the measured latency sits at the deadline, so cancellation is honoured). One German line (`de-short-09`, "chat gpt … whats app") failed in 7 ms with the framework's `unsupportedLanguageOrLocale`.

**Re-judged with the final guards.** All 378 saved outputs were re-judged with the final `drift` guard (`cleanupEvalOutputsPassTheGuard`). Haiku had 126 of 126 accepted, Sonnet 126 of 126 and on-device 77 of 78 returned texts. The language and lead-in checks therefore reject nothing Claude writes. Every fixture's reference also passes them (`everyReferencePassesTheDriftCheck`).

#### By speaker language (all modes and splits)

| engine | language | calls | pass | must-contain | language kept | lead-ins | guard rejected | failed |
|---|---|---|---|---|---|---|---|---|
| haiku | de | 50 | 29 | 79.4% | 100% | 0 | 0 | 0 |
| haiku | en | 59 | 35 | 81.6% | 100% | 0 | 0 | 0 |
| haiku | mixed | 16 | 10 | 89.0% | 100% | 0 | 0 | 0 |
| sonnet | de | 50 | 34 | 81.7% | 100% | 0 | 0 | 0 |
| sonnet | en | 59 | 50 | 94.4% | 100% | 0 | 0 | 0 |
| sonnet | mixed | 16 | 12 | 93.9% | 100% | 0 | 0 | 0 |
| on-device | de | 50 | 12 | 21.6% | 100% (29 returned) | 0 | 0 | 21 |
| on-device | en | 59 | 20 | 10.7% | 97.4% | 0 | 1 | 20 |
| on-device | mixed | 16 | 2 | 8.5% | 100% | 0 | 0 | 7 |

(One send sample has no language; it passed on every engine.)

### The German result

The keyboard spike saw German come back as English behind "Sure, here is the cleaned text:" when it used a short free-text instruction. The on-device path did three things in round 1 (the eval arm keeps the first two):

1. It reads the shared cleanup prompt with explicit final rules appended (then `OnDeviceSentenceCleaner.outputRules`, now `DictationCleanupPrompt.textReplyRules`, shared with the chat-completions arm): keep the language of `text`, never translate, return the text alone.
2. It uses guided generation into a single `text` field (`CleanedText`), which leaves no room for a lead-in.
3. It checks the reply for drift (`DictationCleanupGuard.drift`, the guard's own predicates). A changed language or a lead-in failed as `OnDeviceCleanupError.drifted`, so the raw transcript landed at once with a notice. With the engine unshipped, that rejection is gone; the eval's guards judge the model's own text.

Measured over 29 returned German texts, the model kept German every time and wrote no lead-in. It translated once in the other direction: the English fixture `en-long-03-london-trip` came back in German ("Wir kommen in London um sieben viertel fünf am Samstagmorgen …"), and the guard rejected it. Keeping the language is not the same as cleaning, though. German short lines mostly came back nearly verbatim: lowercase, numbers left spoken, and in one live call "ähm also" became the wrong word "auch". That is why on-device term recall stays at 22 % (de), 11 % (en) and 9 % (mixed).

### Prompt size against the context window

`cleanup-eval prompt-size` counted with the model's own tokenizer (OS 26.4+). These figures cover the instructions with the on-device final rules, the prompt and the guided-generation schema; the reply is reserved on top. The context window is **4096** tokens.

| request | bare | fullest rolling context + personalization |
|---|---|---|
| line | 1631 | 2071 (two previous lines, 600 field characters, 40 terms, 3 examples) |
| send (staged send, Magic) | 2006 | 2446 |
| take | 1411 | 2038 (five recent takes, 600 field characters, 40 terms, 3 examples) |

A sweep over German takes of growing length, with the fullest context and the app's own fitting:

| Take length | Outcome | Prompt + reply (of 4096) |
|---|---|---|
| ≤ 1500 characters | fits on the estimate | 3181 + 878 |
| 2000–2500 characters | fits once counted | 2509 + 1379 |
| 3000 characters | fits only after the rolling context is dropped | 2239 + 1628 |
| ≥ 3500 characters | does not fit (`contextTooLarge`): the raw transcript lands with a notice | – |

The three-bytes-per-token estimate overstates by about 35 % (2848 estimated against about 2100 counted at 500 characters), which is why only prompts near the limit are counted. In the eval no request needed the rolling context dropped. Line prompts reached 2756 tokens at most (estimated); take prompts reached 2157.

### Latency notes

- **Cold first call:** 21.7 s on-device, against 2.2 s for Haiku and 4.0 s for Sonnet.
- **Back-to-back calls:** the eval's warm p50 is 11.7–18.1 s per line, and every take stops at its deadline. A diagnostic probe measured the share of prewarming: with 1420-token instructions, a short German line took 14.7 s in a fresh session, 7.4 s in a prewarmed one, and 15.0 s when the next session was prewarmed alongside the request. The model runs one prefill at a time. `SystemOnDeviceModel` now prepares the next session only after a request ends. The cost of the instructions alone shows in the same probe: a 25-token instruction took 3.9 s.
- **Spaced calls:** the opt-in live router test (`onDeviceCleansGermanAndEnglishThroughTheRouter`, headless; removed with the router in round 2) measured 9.8 s for a cold German line, then 2.5 s for a prewarmed English line that followed. Dictation with pauses between lines should therefore see some lines near 2.5 s. That is an estimate from one sample, not a measured p50.
- **App timeouts:** a line waits 6 s and a short take 4 s, so on this Mac nearly every on-device line and take lands raw with the "took too long" notice.

### Evidence by surface

| Surface | What ran | Result |
|---|---|---|
| Headless (Mac) | Eval: 126 calls per engine; `prompt-size`; the opt-in live router test | The numbers above. The router, set to on-device, cleaned a German and an English line through Apple's model with identity, language and guard intact and no notice. |
| Simulator | `legato-e2e`, iOS 26.5 runtime, headless. The eval built for `arm64-apple-ios26.0-simulator`, run with `simctl spawn` | Foundation Models is **available** in the simulator; token counting matches the Mac. Five heldout lines went through `OnDeviceSentenceCleaner`: all returned, guard-accepted and in their own language. p50 27.3 s, p95 76.5 s, cold 10.9 s. The simulator is backed by the host, so this is not phone evidence. |
| Mac app (signed Debug, `derived/mac`) | Built and signed. One Magic run in a second, isolated instance before live testing on the real Mac was withdrawn | Magic on-device hit its 3.7 s deadline, and the "On-device cleanup took too long; this text was typed as heard." notice was posted. The instance was terminated by its PID; the installed app and the user's defaults were untouched. No further Mac UI testing. |
| VM | not run | The Mac Settings picker and the unavailable reason are **untested** in the UI. |
| iPhone | not run (the phone was disconnected) | Untested; see the keyboard section for the spike's device numbers. |

### Keyboard extension

The spike on the iPhone 17 (iOS 26.6.1) is in [keyboard-local-model.md](keyboard-local-model.md). **Verdict: go.** The keyboard extension can call Foundation Models itself because the model runs out of process. Measured `phys_footprint` was about 9 MiB at rest and about 14 MiB at peak, against a measured 177 MiB extension limit. Latency was 9.5 s for the first request in a cold process and 1.3–4.2 s warm: 4.2 s for the first prewarmed request, then 1.3–2.4 s. The spike used a short instruction and saw the German-to-English and lead-in failure described above. The app's path now guards against it. The shipping keyboard still does not link `LegatoOnDevice`: the iPhone app process cleans, and the keyboard reaches it over the App Group.

### MLX follow-up: recommendation

Superseded by round 2 above, which ran eight MLX models (seven loaded) and the compact prompt.

An MLX arm was **not run**. It would not fit the roughly 30-minute budget next to a full on-device eval pass of about 35 minutes. Here is what the numbers suggest:

- The bottleneck on the M1 Pro is prefill of a 1.4–2.4 k-token prompt plus Apple's model's own speed. Even a 25-token instruction took 3.9 s.
- An estimate, not measured here: Qwen3-1.7B 4-bit on MLX on an M1 Pro should prefill at roughly 500–1000 tokens/s and decode at roughly 40–60 tokens/s, so about 2–5 s for a short line with the shared prompt. The repo's earlier native Core ML measurement of Qwen3-1.7B on this Mac took 6.7–7.2 s per short input and passed 3 of 3 references (`backup/main-before-slimming-2026-10-30`).
- **Recommendation: try two cheap experiments with this eval first, before an MLX follow-up.** (a) A compact on-device prompt of a few hundred tokens instead of the shared 1.4 k prompt. (b) Unguided generation for lines, now that the drift check catches lead-ins and translations: in the probe, the free-text reply cased and punctuated where the guided one echoed. If neither brings Apple's model under the 6 s line timeout with useful recall, a time-boxed MLX eval arm is worth doing, outside the root package, as the plan allows. Shipping MLX would still need its own CI-budget plan.

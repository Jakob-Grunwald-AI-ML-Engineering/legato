# cleanup-eval

A Swift package of its own (neither CI nor the root build compiles it) that sends dictation fixtures through a cleanup engine and reports quality and latency. Method and results: [docs/research/local-cleanup.md](../../../docs/research/local-cleanup.md).

Fixtures: `Fixtures/dev` and `Fixtures/heldout` (48 cases with must-contain and must-not terms and a reference) and `samples.json` (#316's 30 synthetic `send` samples). Private sets can be read from `--fixtures-dir DIR` as `DIR/<split>.jsonl`.

## Prerequisites

- Swift toolchain; `swift build -c release` in this folder (the binary is `.build/release/cleanup-eval`).
- `uv`, for `serve-local.sh` and `bedrock-bridge.py`.
- For `haiku` and `sonnet`: `LEGATO_ANTHROPIC_API_KEY` in the environment (the repo's `.envrc` loads it from dev-secrets; not `ANTHROPIC_API_KEY`, which would switch a `claude` started in the checkout to API billing), or an env file with that line passed as `--env-file` (a plain `ANTHROPIC_API_KEY` still works for an explicit run). These are live calls (a few cents per full run).

## First run (cheap)

Haiku only, four fixtures per split, output in a scratch folder outside the repo:

```
swift build -c release
.build/release/cleanup-eval run --engines haiku --limit 4 --out /tmp/cleanup-eval-scratch
```

Two warnings:

- The default engine set is `haiku,sonnet,on-device`. On-device can take about 35 minutes for a full run; name `--engines` explicitly.
- `results/` holds committed reference results. Keep `--out` elsewhere (the default `results` is that folder); do not write ad-hoc runs there.

## Commands

`cleanup-eval --help` (also `cleanup-eval run --help`) prints the options.

- `run`: `--engines haiku,sonnet,on-device,chat`, `--splits dev,heldout,send`, `--modes line,take`, `--limit N` (first N fixtures per split), `--out DIR`, `--env-file PATH`.
  - `haiku`, `sonnet`: Claude through the app's real client.
  - `on-device`: Apple's on-device model (an eval arm only).
  - `chat`: any OpenAI-compatible chat-completions endpoint: `--chat-url URL --chat-model ID [--name LABEL] [--chat-extra JSON] [--temperature T|none]`.
  - `--prompt full|compact`: the system text of lines and takes (`compact` is the short `dictation-cleanup-compact.md`; Claude always reads the shipped full prompt).
  - `--fixtures-dir DIR`: read a split from `DIR/<split>.jsonl` when present.
  - `--parallel N`: keep N chat calls in flight after the cold first call (bulk labelling; latency is then not single-call latency).
  - `--sections`: the iPhone local pilot's flow (`DictationSections`): lines and takes are cut into sections of whole sentences up to about 25 words, each cleaned alone with the line prompt; the label gets `+sections` and `report.md` counts sections and raw fallbacks.
  - `--section-context`: sections as above, each with the pilot's short continuous context (`DictationSections.Context`: the last two sentences before it and about 200 characters of text before it, the sections before it in the same text chained in); a result that repeats its context stands raw. The label gets `+sections+context`; `report.md` adds each section call's time and prompt tokens.
- `prompts --splits S --fixtures-dir DIR --out FILE.jsonl`: writes the chat arm's exact system and user messages per fixture and mode.
- `prompt-size`: measures the on-device prompt against the model's context window.

### Local models and Bedrock

- `serve-local.sh <hf-repo> [port] [mlx_lm.server options]` serves a local MLX model (pinned `mlx_lm.server` through `uv`; `--adapter-path DIR` for a LoRA adapter). Then run `--engines chat --chat-url http://127.0.0.1:8080/v1/chat/completions --chat-model <repo> --name <label>`.
- `bedrock-bridge.py --model ID --region R --port 8090` exposes one Amazon Bedrock model as that same endpoint (default AWS credentials; `--usage-log FILE` records token counts, no text).

## Results

`--out` receives `results.json`, `report.md`, `guard-check.json` and a send-samples file. `report.md` has the per-engine tables and, below them, a "Failed terms" list: per failed case the missed must-contain terms and the violated must-not terms (these are fixture terms; with private fixtures keep `--out` private too).

In `results.json` (an array of `{engine, mode, split, prompt, results}`), each case in `results` has `fixture`, `input`, `output`, `landed`, `guardAccepted`, `failure`, `latencyMs` and `score`. `score.missed` lists the must-contain terms not in `landed`, `score.violations` the must-not terms found in it, and `score.passed` is true when both are empty. Files written before `missed` existed lack it; compare the fixture's `mustContain` with `landed` instead.

## Fine-tuning helpers

The LoRA pilot (#228) uses this tool as its teacher and scorer: see [scripts/dev/cleanup-train/](../cleanup-train/README.md) and [docs/research/local-fine-tuning.md](../../../docs/research/local-fine-tuning.md).

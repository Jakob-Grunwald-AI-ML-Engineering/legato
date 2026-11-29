# cleanup-train

Helpers of the cleanup LoRA pilot (#228). Method and results: [docs/research/local-fine-tuning.md](../../../docs/research/local-fine-tuning.md). They use [cleanup-eval](../cleanup-eval/README.md) (build it first: `swift build -c release` there).

## Private data

Everything lives under `LEGATO_TRAINING_DIR` (default `~/Library/Caches/legato/training`, mode 700), never in the repo:

```
source/mac/history.jsonl, source/mac/Corrections/   the Mac's dictation history and corrections (copy them in)
iphone/history.jsonl, iphone/Corrections/           the iPhone's pulled copy
data/sets/, data/sft/                               eval sets, training pool and subsets (prepare.py)
teacher/real/, teacher/pool-*/                      the teacher's cleanup-eval results.json
runs/                                               LoRA configs, adapters, stats, scored results
```

Privacy rules:

- Data, adapters and per-example results (text in and out) stay in that folder. Adapters memorize their training text.
- Claude and OpenAI outputs are never training targets or inputs: a history entry's cleaned `text`, composer entries and corrections' edited text are not read. Targets come from the open teacher only.
- Only aggregates (numbers) go into the repo: `results/` here.

Missing inputs stop a script with a one-line error naming the path it expected.

## Order

1. Prepare: `uv run scripts/dev/cleanup-train/prepare.py data` (eval sets and pool chunks); `selfcheck` verifies eval and training data are disjoint; `test` runs unit checks without private data.
2. Label: run the teacher over the real set and the pool with `cleanup-eval prompts` and `cleanup-eval run --engines chat` (for example through `bedrock-bridge.py`, `--parallel`), `--out` under `teacher/`. Then `prepare.py reference` (teacher text as reference for the held-out set) and `prepare.py sft` (training subsets, validation set, LoRA configs in `runs/`).
3. Train: `scripts/dev/cleanup-train/train.sh CONFIG.yaml STATS.json` (one run at a time; low priority).
4. Score: `scripts/dev/cleanup-train/score.sh LABEL OUT_DIR [ADAPTER_DIR]` serves the model with `serve-local.sh`, scores it on the private sets plus `dev` and `heldout`, and stops the server. It needs `data/sets/corrections.jsonl` and `realref.jsonl`.
5. Report: `uv run scripts/dev/cleanup-train/report.py --run LABEL=DIR ... --train LABEL=STATS.json ... --out scripts/dev/cleanup-train/results/learning-curve` writes numbers-only aggregates for the repo.

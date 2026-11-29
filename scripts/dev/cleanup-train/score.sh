#!/usr/bin/env bash
# Scores one student (the base model, or the base with a LoRA adapter) on the pilot's three eval sets with the compact
# prompt: (a) `corrections` and (b) `realref` from the private fixtures folder, (c) the committed `dev` and `heldout`
# fixtures in line and take mode. It serves the model with serve-local.sh, runs `cleanup-eval run` through the chat arm
# (sequential, so latency is single-call latency with the cached prompt prefix) and stops the server.
#
#   scripts/dev/cleanup-train/score.sh LABEL OUT_DIR [ADAPTER_DIR]
#
# Results hold text (inputs and outputs) and stay private; report.py turns them into numbers for the repo.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
label=${1:?usage: score.sh LABEL OUT_DIR [ADAPTER_DIR]}
out=${2:?usage: score.sh LABEL OUT_DIR [ADAPTER_DIR]}
adapter=${3:-}
model=${MODEL:-mlx-community/gemma-4-e2b-it-4bit}
port=${PORT:-8080}
private=${LEGATO_TRAINING_DIR:-$HOME/Library/Caches/legato/training}
fixtures=$private/data/sets
for set in corrections realref; do
  [[ -f "$fixtures/$set.jsonl" ]] || {
    echo "error: missing $fixtures/$set.jsonl; LEGATO_TRAINING_DIR=$private needs data/sets/{corrections,realref}.jsonl (run prepare.py data, then reference; see scripts/dev/cleanup-train/README.md)" >&2
    exit 1
  }
done
[[ -x "$here/../cleanup-eval/.build/release/cleanup-eval" ]] || { echo "error: build it first: swift build -c release in scripts/dev/cleanup-eval" >&2; exit 1; }
[[ -z "$adapter" || -d "$adapter" ]] || { echo "error: adapter folder $adapter not found" >&2; exit 1; }
mkdir -p "$out"
extra=()
[[ -n "$adapter" ]] && extra=(--adapter-path "$adapter")
PEAK_FILE="$out/peak" "$here/../cleanup-eval/serve-local.sh" "$model" "$port" "${extra[@]}" >"$out/server.log" 2>&1 &
server=$!
trap 'kill $server 2>/dev/null; wait $server 2>/dev/null || true' EXIT
until curl -s "http://127.0.0.1:$port/v1/models" >/dev/null; do
  kill -0 $server 2>/dev/null || { echo "server exited"; exit 1; }
  sleep 1
done
# `default_model` is the server's own model with its --adapter-path: a request naming the repo would load the bare base.
"$here/../cleanup-eval/.build/release/cleanup-eval" run --engines chat --splits corrections,realref,dev,heldout --modes line,take \
  --fixtures-dir "$fixtures" --prompt compact --chat-url "http://127.0.0.1:$port/v1/chat/completions" --chat-model default_model \
  --name "$label" --chat-extra '{"chat_template_kwargs":{"enable_thinking":false}}' --out "$out" >"$out/run.log" 2>&1
echo "$label scored: $(grep -c ' ms ' "$out/run.log") calls"

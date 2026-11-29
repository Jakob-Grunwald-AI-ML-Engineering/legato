#!/usr/bin/env bash
# Serves one local model over OpenAI-compatible chat completions for the cleanup eval's `chat` arm: mlx_lm.server at a
# pinned version, run through uv (nothing is installed globally). The server keeps the system prompt's KV state in its
# prompt cache, so later requests with the same system text prefill only the user message.
#
#   scripts/dev/cleanup-eval/serve-local.sh mlx-community/Qwen3.5-2B-4bit [port] [mlx_lm.server options…]
#   .build/release/cleanup-eval run --engines chat --chat-url http://127.0.0.1:8080/v1/chat/completions \
#     --chat-model mlx-community/Qwen3.5-2B-4bit --name qwen3.5-2b --chat-extra '{"chat_template_kwargs":{"enable_thinking":false}}'
#
# Options after the port go to mlx_lm.server, e.g. `--adapter-path DIR` for a LoRA adapter from
# scripts/dev/cleanup-train. MLX_MEMORY_LIMIT_GB caps MLX's allocations (default 13, so the Mac stays usable). With
# PEAK_FILE set, MLX's peak memory in bytes is written there every 5 s. Weights download to ~/.cache/huggingface on
# first use.
set -euo pipefail
MLX_LM_VERSION=0.32.2
model=${1:?usage: serve-local.sh <hugging-face-repo> [port] [mlx_lm.server options…]}
port=${2:-8080}
shift $(( $# < 2 ? $# : 2 ))
exec uv run --quiet --with "mlx-lm==${MLX_LM_VERSION}" python -c '
import os, sys, threading, time
import mlx.core as mx
mx.set_memory_limit(int(float(os.environ.get("MLX_MEMORY_LIMIT_GB", "13")) * 2**30))
peak = os.environ.get("PEAK_FILE")
if peak:
    def watch():
        while True:
            time.sleep(5)
            with open(peak, "w") as f:
                f.write(str(mx.get_peak_memory()))
    threading.Thread(target=watch, daemon=True).start()
sys.argv[0] = "mlx_lm.server"
from mlx_lm.server import main
main()
' --model "$model" --host 127.0.0.1 --port "$port" --prompt-cache-bytes 2GB --log-level WARNING "$@"

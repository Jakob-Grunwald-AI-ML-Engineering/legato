#!/usr/bin/env bash
# One LoRA run of the cleanup fine-tuning pilot (#228): mlx_lm.lora at the eval's pinned mlx-lm, run through uv, at the
# lowest priority so the Mac stays usable (`nice -n 19`, `taskpolicy -b`), with MLX's memory capped. One run at a time.
#
#   scripts/dev/cleanup-train/train.sh CONFIG.yaml STATS.json
#
# CONFIG is an mlx_lm.lora YAML config (model, data, adapter_path, rank, layers, …; written by `prepare.py configs`).
# STATS receives wall seconds, MLX's peak memory and the exit status when the run ends. MLX_MEMORY_LIMIT_GB caps MLX's
# allocations (default 12). Data, adapters and stats stay in the private training folder: adapters memorize the text.
set -euo pipefail
MLX_LM_VERSION=0.32.2
config=${1:?usage: train.sh CONFIG.yaml STATS.json}
stats=${2:?usage: train.sh CONFIG.yaml STATS.json}
[[ -f "$config" ]] || {
  echo "error: missing $config; configs are written by 'prepare.py sft' to \$LEGATO_TRAINING_DIR/runs/ (default ~/Library/Caches/legato/training/runs; see scripts/dev/cleanup-train/README.md)" >&2
  exit 1
}
exec nice -n 19 taskpolicy -b uv run --quiet --with "mlx-lm==${MLX_LM_VERSION}" python -c '
import atexit, json, os, sys, time
import mlx.core as mx
mx.set_memory_limit(int(float(os.environ.get("MLX_MEMORY_LIMIT_GB", "12")) * 2**30))
stats, started = sys.argv.pop(), time.monotonic()
def report():
    with open(stats, "w") as f:
        json.dump({"config": sys.argv[-1] if len(sys.argv) > 1 else None,
                   "wall_s": round(time.monotonic() - started, 1), "peak_gib": round(mx.get_peak_memory() / 2**30, 2),
                   "mlx_lm": "'"${MLX_LM_VERSION}"'", "memory_limit_gib": float(os.environ.get("MLX_MEMORY_LIMIT_GB", "12"))}, f)
atexit.register(report)
sys.argv[0] = "mlx_lm.lora"
from mlx_lm.lora import main
main()
' --config "$config" "$stats"

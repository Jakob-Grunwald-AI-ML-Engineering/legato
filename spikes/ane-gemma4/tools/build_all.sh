#!/bin/bash
# Build one Core ML bundle chunk by chunk, deleting each chunk's intermediates once its package exists, then compile
# and drop the packages. Stops when free disk falls below 10 GiB.
#   build_all.sh OUT_DIR QUANT [--adapter DIR] [extra build_bundle.py flags]
# Env: SPIKE (default ~/Library/Caches/legato/spikes/ane-gemma4), BASE (HF snapshot), SIDECARS (dir to symlink from).
set -euo pipefail
out=$1; quant=$2; shift 2
spike=${SPIKE:-$HOME/Library/Caches/legato/spikes/ane-gemma4}
base=${BASE:?BASE must name the google/gemma-4-E2B-it snapshot}
tools=$(cd "$(dirname "$0")" && pwd)
py="$spike/venv/bin/python"
mkdir -p "$out" "$spike/logs"
log="$spike/logs/build-$(basename "$out").log"
# coremltools leaves temporaries in TMPDIR; keep them in a folder this script empties. Core ML's own compiles go to
# the per-user temp dir (NSTemporaryDirectory ignores TMPDIR): remove the tmp*.mlmodelc/.mlpackage made during this run.
export TMPDIR="$spike/tmp/$(basename "$out")"
mkdir -p "$TMPDIR"
user_tmp=$(getconf DARWIN_USER_TEMP_DIR)
marker="$TMPDIR/../.start-$(basename "$out")"
touch "$marker"
clean_user_tmp() { find "$user_tmp" -maxdepth 1 \( -name 'tmp*.mlmodelc' -o -name 'tmp*.mlpackage' \) -newer "$marker" -exec rm -rf {} + 2>/dev/null || true; }
trap 'clean_user_tmp; rm -rf "$TMPDIR" "$marker"' EXIT

free_gib() { df -g "$HOME" | awk 'NR==2 {print $4}'; }
check_disk() {
  if [ "$(free_gib)" -lt 10 ]; then echo "STOP: free disk $(free_gib) GiB < 10 GiB" | tee -a "$log"; exit 3; fi
}

run() { "$py" -I "$tools/capped.py" --gb 12 --log "$log" -- "$py" -I "$tools/build_bundle.py" \
  --cml "$spike/src/coreml-llm" --base "$base" --out "$out" --quant "$quant" "$@"; }

check_disk
if [ -n "${SIDECARS:-}" ]; then
  for f in embed_tokens_q8.bin embed_tokens_scales.bin embed_tokens_per_layer_q8.bin embed_tokens_per_layer_scales.bin \
           per_layer_projection.bin per_layer_norm_weight.bin cos_sliding.npy sin_sliding.npy cos_full.npy sin_full.npy hf_model; do
    ln -sfn "$SIDECARS/$f" "$out/$f"
  done
  # Same model_config.json, with this bundle's quantization and adapter flag.
  lora=false; case " $* " in *" --adapter "*) lora=true ;; esac
  "$py" -I -c 'import json,sys; c=json.load(open(sys.argv[1])); c["quantization"]=sys.argv[3]; c["lora_fused"]=sys.argv[4]=="true"; json.dump(c,open(sys.argv[2],"w"),indent=2)' \
    "$SIDECARS/model_config.json" "$out/model_config.json" "$quant" "$lora"
else
  run --only sidecars "$@"
fi
for chunk in 1 2 3; do
  check_disk
  run --only chunks --only-chunk "$chunk" "$@"
  test -d "$out/chunks/chunk_$chunk.mlpackage" || { echo "chunk $chunk missing" | tee -a "$log"; exit 4; }
  rm -rf "$out/chunks/_mf_intermediate" "${TMPDIR:?}"/*
  clean_user_tmp
  echo "[build_all] chunk $chunk done, free $(free_gib) GiB" | tee -a "$log"
done
check_disk
run --only compile "$@"
rm -rf "$out/chunks"
echo "[build_all] bundle ready at $out ($(du -sh "$out" | cut -f1)), free $(free_gib) GiB" | tee -a "$log"

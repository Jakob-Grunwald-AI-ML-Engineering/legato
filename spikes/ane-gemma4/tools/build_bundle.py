"""Build a stateful 3-chunk Core ML bundle of Gemma 4 E2B, optionally with a PEFT LoRA fused in.

Wraps CoreML-LLM's `build_gemma4_e2b_stateful_3chunks.py` (pinned tarball, see
spikes/ane-gemma4/README.md) with four changes:

1. Weights stream tensor by tensor (safetensors `safe_open`) instead of loading the
   whole 10 GB checkpoint, and the 262144 x 8960 per-layer embedding is never
   allocated in the torch model (the runtime reads it from an int8 sidecar).
2. `--adapter DIR` fuses a PEFT LoRA in fp32 (W + alpha/r * B @ A) before the
   weights are cast to the converter's fp16. No fused checkpoint is written.
3. `--quant w8` replaces the converter's k-means palettization with linear
   symmetric int8 per output channel; `lut4` / `lut8` keep CoreML-LLM's k-means
   palettization (group size 32); `fp16` leaves weights unquantized.
4. Sidecars are written with streaming reads, and the full-attention RoPE table
   follows transformers' proportional RoPE (partial_rotary_factor 0.25: the
   first 64 of 256 frequency pairs rotate, the rest have frequency 0).
   CoreML-LLM rotates all 256 (john-rocky/CoreML-LLM#173).

Usage:
  python build_bundle.py --cml SRC --base HF_SNAPSHOT --out BUNDLE \
      [--adapter PEFT_DIR] [--ctx 1024] [--quant w8] [--prefill-batches 8]
      [--only chunks|sidecars|compile]
"""

from __future__ import annotations

import argparse
import gc
import json
import math
import os
import shutil
import sys
import time

import numpy as np
import torch
from safetensors import safe_open

LM = "model.language_model."
PLE = LM + "embed_tokens_per_layer.weight"
LORA_TARGETS = ("q_proj", "o_proj", "gate_proj", "up_proj", "down_proj", "k_proj", "v_proj")


class Adapter:
    """A PEFT LoRA adapter: per base weight key, the fp32 delta alpha/r * B @ A."""

    def __init__(self, path: str):
        cfg = json.load(open(os.path.join(path, "adapter_config.json")))
        if cfg.get("use_rslora") or cfg.get("use_dora"):
            raise SystemExit("rsLoRA/DoRA adapters are not supported")
        self.scale = float(cfg["lora_alpha"]) / float(cfg["r"])
        self.tensors = {}
        with safe_open(os.path.join(path, "adapter_model.safetensors"), "pt") as f:
            for key in f.keys():
                self.tensors[key] = f.get_tensor(key).to(torch.float32)
        self.used: set[str] = set()

    def delta(self, base_key: str) -> torch.Tensor | None:
        stem = "base_model.model." + base_key.removesuffix(".weight")
        a, b = stem + ".lora_A.weight", stem + ".lora_B.weight"
        if a not in self.tensors:
            return None
        self.used.add(stem)
        return self.scale * (self.tensors[b] @ self.tensors[a])

    def check_all_used(self) -> None:
        stems = {k.rsplit(".lora_", 1)[0] for k in self.tensors}
        missing = stems - self.used
        if missing:
            raise SystemExit(f"adapter tensors not applied: {sorted(missing)[:5]} (+{len(missing)})")
        print(f"[fuse] applied {len(self.used)} LoRA deltas at scale {self.scale}")


def checkpoint_files(base: str) -> list[str]:
    return sorted(os.path.join(base, f) for f in os.listdir(base) if f.endswith(".safetensors"))


def patch_converter(adapter: Adapter | None) -> None:
    """Make Gemma4Model lean (no PLE allocation, fp16 embedding) and stream + fuse weights."""
    import torch.nn as nn
    from ane_ops import MODEL_DTYPE
    from models import gemma4

    original_init = gemma4.Gemma4Model.__init__

    def lean_init(self, config):
        real_embedding = nn.Embedding
        ple_dim = config.hidden_size_per_layer_input * config.num_hidden_layers

        def embedding(num, dim, *a, **k):
            if dim == ple_dim:
                return real_embedding(num, dim, device="meta")
            return real_embedding(num, dim, dtype=MODEL_DTYPE)

        nn.Embedding = embedding
        try:
            original_init(self, config)
        finally:
            nn.Embedding = real_embedding

    def streaming_load(self, model_path: str) -> None:
        loaded = 0
        for path in checkpoint_files(model_path):
            with safe_open(path, "pt") as f:
                for key in f.keys():
                    if not key.startswith(LM) or key == PLE:
                        continue
                    local = self._map_weight_name(key)
                    if local is None:
                        continue
                    tensor = f.get_tensor(key)
                    if adapter is not None:
                        delta = adapter.delta(key)
                        if delta is not None:
                            tensor = tensor.to(torch.float32) + delta
                    tensor = tensor.to(MODEL_DTYPE)
                    target = self
                    parts = local.split(".")
                    for p in parts[:-1]:
                        target = getattr(target, p)
                    param = getattr(target, parts[-1])
                    if param.dim() == 4 and tensor.dim() == 2:
                        tensor = tensor.unsqueeze(-1).unsqueeze(-1)
                    if param.shape != tensor.shape:
                        raise SystemExit(f"shape mismatch {key}: {tuple(param.shape)} vs {tuple(tensor.shape)}")
                    with torch.no_grad():
                        param.copy_(tensor)
                    loaded += 1
        if adapter is not None:
            adapter.check_all_used()
        if self.config.tie_word_embeddings:
            self.lm_head.weight.data = self.embed_tokens.weight.data.to(MODEL_DTYPE).unsqueeze(-1).unsqueeze(-1)
        gc.collect()
        print(f"[load] {loaded} tensors streamed (per-layer embedding left to the sidecar)")

    gemma4.Gemma4Model.__init__ = lean_init
    gemma4.Gemma4Model.load_weights = streaming_load


def patch_quantizer(quant: str) -> int:
    """Return the converter's nbits for `quant`, swapping in linear int8 for `w8`."""
    import build_gemma4_e2b_stateful_chunks as chunks
    from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights

    if quant == "fp16":
        return 0
    if quant == "lut4":
        return 4
    if quant == "lut8":
        return 8
    if quant in ("lut8u", "lut6u"):
        from coremltools.optimize.coreml import OpPalettizerConfig, palettize_weights
        bits = 8 if quant == "lut8u" else 6

        def uniform_lut(mlmodel, _config):
            cfg = OpPalettizerConfig(mode="uniform", nbits=bits, granularity="per_grouped_channel", group_size=32)
            return palettize_weights(mlmodel, OptimizationConfig(global_config=cfg))

        chunks.palettize_weights = uniform_lut
        return bits if bits in (4, 8) else 8

    def int8_per_channel(mlmodel, _config):
        cfg = OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8",
                                      granularity="per_channel", weight_threshold=2048)
        return linear_quantize_weights(mlmodel, OptimizationConfig(global_config=cfg))

    chunks.palettize_weights = int8_per_channel
    return 8


def build_chunks(args) -> None:
    sys.path.insert(0, os.path.join(args.cml, "conversion"))
    adapter = Adapter(args.adapter) if args.adapter else None
    patch_converter(adapter)
    nbits = patch_quantizer(args.quant)
    import build_gemma4_e2b_stateful_3chunks as builder

    argv = ["build", "--model", "gemma4-e2b", "--output", os.path.join(args.out, "chunks"),
            "--hf-dir", args.base, "--ctx", str(args.ctx), "--nbits", str(nbits)]
    if args.prefill_batches:
        argv += ["--prefill-batches", args.prefill_batches]
    if args.only_chunk:
        argv += ["--only-chunk", str(args.only_chunk)]
    if args.linear:
        argv += ["--linear-projections"]
    sys.argv = argv
    t = time.time()
    builder.main()
    print(f"[chunks] built in {time.time() - t:.0f}s")


def compile_chunks(args) -> None:
    import subprocess

    src = os.path.join(args.out, "chunks")
    for name in sorted(os.listdir(src)):
        if not name.endswith(".mlpackage"):
            continue
        dst = os.path.join(args.out, name.replace(".mlpackage", ".mlmodelc"))
        if os.path.exists(dst):
            shutil.rmtree(dst)
        t = time.time()
        subprocess.run(["xcrun", "coremlcompiler", "compile", os.path.join(src, name), args.out],
                       check=True, stdout=subprocess.DEVNULL)
        print(f"[compile] {name} -> {os.path.basename(dst)} in {time.time() - t:.1f}s")


def quantize_rows_int8(w: torch.Tensor) -> tuple[np.ndarray, np.ndarray]:
    """CoreML-LLM's per-row symmetric int8 (EmbeddingLookup.swift): fp = q * scale / 127."""
    w32 = w.to(torch.float32)
    scales = w32.abs().amax(dim=1).clamp_min(1e-8).to(torch.float16)
    q = (w32 * (127.0 / scales.to(torch.float32).unsqueeze(1))).round().clamp(-127, 127).to(torch.int8)
    return q.numpy(), scales.numpy()


def write_int8_streamed(f, key: str, stem: str, rows_per_block: int = 8192) -> None:
    sl = f.get_slice(key)
    n = sl.get_shape()[0]
    with open(stem + "_q8.bin", "wb") as data, open(stem + "_scales.bin", "wb") as scales:
        for start in range(0, n, rows_per_block):
            q, s = quantize_rows_int8(sl[start:min(start + rows_per_block, n)])
            data.write(q.tobytes())
            scales.write(s.astype(np.float16).tobytes())
    print(f"[sidecar] {os.path.basename(stem)} int8 ({n} rows)")


def rope_tables(ctx: int, text_cfg: dict) -> dict[str, np.ndarray]:
    rope = text_cfg["rope_parameters"]
    max_pos = max(ctx * 2, 4096)
    t = torch.arange(max_pos).float()

    hd_s = int(text_cfg["head_dim"])
    inv_s = 1.0 / (float(rope["sliding_attention"]["rope_theta"]) ** (torch.arange(0, hd_s, 2).float() / hd_s))

    hd_f = int(text_cfg["global_head_dim"])
    full = rope["full_attention"]
    angles = int(float(full.get("partial_rotary_factor", 1.0)) * hd_f // 2)
    inv_f = torch.zeros(hd_f // 2)
    inv_f[:angles] = 1.0 / (float(full["rope_theta"]) ** (torch.arange(0, 2 * angles, 2).float() / hd_f))

    out = {}
    for name, inv in (("sliding", inv_s), ("full", inv_f)):
        freqs = torch.einsum("i,j->ij", t, inv)
        emb = torch.cat((freqs, freqs), dim=-1)
        out[f"cos_{name}"] = emb.cos().to(torch.float16).numpy()
        out[f"sin_{name}"] = emb.sin().to(torch.float16).numpy()
    print(f"[sidecar] RoPE tables: full attention rotates {angles} of {hd_f // 2} pairs")
    return out


def build_sidecars(args) -> None:
    sys.path.insert(0, os.path.join(args.cml, "conversion"))
    from build_gemma4_bundle import _copy_tokenizer, _write_model_config

    cfg = json.load(open(os.path.join(args.base, "config.json")))
    text_cfg = cfg.get("text_config", cfg)
    os.makedirs(args.out, exist_ok=True)
    for path in checkpoint_files(args.base):
        with safe_open(path, "pt") as f:
            keys = set(f.keys())
            if LM + "embed_tokens.weight" in keys:
                write_int8_streamed(f, LM + "embed_tokens.weight", os.path.join(args.out, "embed_tokens"))
            if PLE in keys:
                write_int8_streamed(f, PLE, os.path.join(args.out, "embed_tokens_per_layer"))
            if LM + "per_layer_model_projection.weight" in keys:
                w = f.get_tensor(LM + "per_layer_model_projection.weight").to(torch.float16)
                w.numpy().tofile(os.path.join(args.out, "per_layer_projection.bin"))
            if LM + "per_layer_projection_norm.weight" in keys:
                w = f.get_tensor(LM + "per_layer_projection_norm.weight").to(torch.float16)
                w.numpy().tofile(os.path.join(args.out, "per_layer_norm_weight.bin"))
    for name, arr in rope_tables(args.ctx, text_cfg).items():
        np.save(os.path.join(args.out, f"{name}.npy"), arr)
    _copy_tokenizer(args.base, args.out)
    _write_model_config(args.out, "gemma4-e2b", text_cfg, args.ctx)
    mc_path = os.path.join(args.out, "model_config.json")
    mc = json.load(open(mc_path))
    mc["quantization"] = args.quant
    mc["lora_fused"] = bool(args.adapter)
    mc["rope_full_partial_rotary_fixed"] = True
    json.dump(mc, open(mc_path, "w"), indent=2)
    print(f"[sidecar] model_config.json quant={args.quant} lora_fused={bool(args.adapter)}")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--cml", required=True, help="CoreML-LLM source checkout (pinned tarball)")
    p.add_argument("--base", required=True, help="google/gemma-4-E2B-it snapshot directory")
    p.add_argument("--adapter", help="PEFT LoRA directory to fuse")
    p.add_argument("--out", required=True)
    p.add_argument("--ctx", type=int, default=1024)
    p.add_argument("--quant", choices=["w8", "lut4", "lut8", "lut8u", "lut6u", "fp16"], default="w8")
    p.add_argument("--prefill-batches", default="8")
    p.add_argument("--only-chunk", type=int, choices=[1, 2, 3])
    p.add_argument("--linear", action="store_true", help="nn.Linear projections instead of Conv2d")
    p.add_argument("--only", choices=["chunks", "compile", "sidecars"])
    args = p.parse_args()
    os.makedirs(args.out, exist_ok=True)
    if args.only in (None, "chunks"):
        build_chunks(args)
    if args.only in (None, "compile"):
        compile_chunks(args)
    if args.only in (None, "sidecars"):
        build_sidecars(args)


if __name__ == "__main__":
    main()

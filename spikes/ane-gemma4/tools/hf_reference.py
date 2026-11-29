"""Independent PyTorch reference for parity: HF transformers Gemma 4 E2B (bf16) + PEFT LoRA.

The adapter is applied unfused, as forward hooks adding alpha/r * B(A x) in fp32, so the
reference does not share the converter's fusion or weight handling. For each selected
public fixture prompt (compact prompt, Gemma chat template) it records the greedy
continuation's token IDs. Output JSON holds token IDs only.

Usage: python hf_reference.py --base SNAPSHOT --prompts prompts.jsonl --out ref.json
         [--adapter PEFT_DIR] [--fixtures a,b,...] [--max-new 160]
"""

from __future__ import annotations

import argparse
import json
import time

import torch
from safetensors import safe_open
from transformers import AutoTokenizer, Gemma4ForConditionalGeneration


def attach_lora(model, adapter_dir: str) -> int:
    cfg = json.load(open(f"{adapter_dir}/adapter_config.json"))
    scale = float(cfg["lora_alpha"]) / float(cfg["r"])
    tensors = {}
    with safe_open(f"{adapter_dir}/adapter_model.safetensors", "pt") as f:
        for k in f.keys():
            tensors[k] = f.get_tensor(k).to(torch.float32)
    modules = dict(model.named_modules())
    attached = 0
    for key in tensors:
        if not key.endswith(".lora_A.weight"):
            continue
        stem = key.removesuffix(".lora_A.weight")
        name = stem.removeprefix("base_model.model.")
        module = modules[name]
        a, b = tensors[key], tensors[stem + ".lora_B.weight"]

        def hook(mod, inputs, output, a=a, b=b):
            x = inputs[0].to(torch.float32)
            a_, b_ = a.to(x.device), b.to(x.device)
            return (output.to(torch.float32) + scale * ((x @ a_.T) @ b_.T)).to(output.dtype)

        module.register_forward_hook(hook)
        attached += 1
    return attached


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--base", required=True)
    p.add_argument("--adapter")
    p.add_argument("--prompts", required=True)
    p.add_argument("--fixtures", default="")
    p.add_argument("--max-new", type=int, default=160)
    p.add_argument("--device", default="cpu", help="cpu or mps (bf16 is emulated on M1 CPUs)")
    p.add_argument("--out", required=True)
    args = p.parse_args()

    torch.set_num_threads(4)
    tok = AutoTokenizer.from_pretrained(args.base)
    t = time.time()
    model = Gemma4ForConditionalGeneration.from_pretrained(args.base, dtype=torch.bfloat16)
    for name in ("vision_tower", "audio_tower", "embed_vision", "embed_audio"):
        if hasattr(model.model, name):
            setattr(model.model, name, None)
    model.eval()
    model.to(args.device)
    print(f"[ref] loaded in {time.time() - t:.0f}s on {args.device}")
    attached = attach_lora(model, args.adapter) if args.adapter else 0
    print(f"[ref] LoRA hooks attached: {attached}")

    wanted = {f for f in args.fixtures.split(",") if f}
    rows = [json.loads(line) for line in open(args.prompts)]
    rows = [r for r in rows if not wanted or f"{r['fixture']}:{r['mode']}" in wanted]
    eos = {1, 106, 50}  # generation_config.json eos_token_id
    results = []
    for row in rows:
        messages = [{"role": "system", "content": row["system"]}, {"role": "user", "content": row["user"]}]
        text = tok.apply_chat_template(messages, add_generation_prompt=True, tokenize=False)
        ids = tok(text, add_special_tokens=False)["input_ids"]
        t = time.time()
        with torch.no_grad():
            out = model.generate(torch.tensor([ids], device=args.device), max_new_tokens=args.max_new, do_sample=False,
                                 eos_token_id=sorted(eos))
        gen = out[0, len(ids):].tolist()
        results.append({"fixture": row["fixture"], "mode": row["mode"], "input_ids": ids, "greedy": gen})
        print(f"[ref] {row['fixture']}:{row['mode']} prompt={len(ids)} gen={len(gen)} {time.time() - t:.0f}s")
    json.dump({"adapter": bool(args.adapter), "dtype": "bfloat16", "device": args.device, "results": results},
              open(args.out, "w"))


if __name__ == "__main__":
    main()

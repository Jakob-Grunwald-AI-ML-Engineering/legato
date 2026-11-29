"""Mac runner for a stateful 3-chunk Gemma 4 E2B Core ML bundle (CoreML-LLM layout).

Mirrors CoreML-LLM's Gemma4StatefulEngine I/O contract in Python, with two changes for
dictation cleanup:

* Prefix snapshot: the shared system-prompt prefix is prefilled once; the two KV states
  (chunk_1, chunk_2) are read with MLState.read_state and written into fresh states for
  each request, so a request only prefills its own tokens.
* Aligned batching: prefill_bT windows start at multiples of T (the snapshot length is
  aligned down to T), so a window never wraps the 512-slot sliding ring; at most T-1
  tail tokens run through the T=1 function. (The upstream engine falls back to T=1 for
  the whole remainder once a window would wrap.)

Subcommands:
  serve    OpenAI-compatible /v1/chat/completions for cleanup-eval's `chat` engine.
  parity   teacher-forced and greedy comparison against hf_reference.py output.

Timings go to a JSONL log (token counts and milliseconds only, no text).
"""

from __future__ import annotations

import argparse
import json
import math
import os
import resource
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import coremltools as ct
import numpy as np

NEG = np.float16(-65504.0)
EOS = {1, 106, 50}


class Bundle:
    def __init__(self, path: str, units: str = "CPU_AND_NE", prefill_t: int = 8):
        self.path = path
        self.mc = json.load(open(os.path.join(path, "model_config.json")))
        self.ctx = self.mc["context_length"]
        self.W = self.mc["sliding_window"]
        self.H = self.mc["hidden_size"]
        self.PL = self.mc["num_layers"] * self.mc["per_layer_dim"]
        cu = getattr(ct.ComputeUnit, units)
        t = time.time()
        self.infer = [ct.models.CompiledMLModel(os.path.join(path, f"chunk_{i}.mlmodelc"), cu, function_name="infer")
                      for i in (1, 2, 3)]
        self.T = 1
        self.prefill = None
        if prefill_t > 1:
            try:
                self.prefill = [ct.models.CompiledMLModel(os.path.join(path, f"chunk_{i}.mlmodelc"), cu,
                                                          function_name=f"prefill_b{prefill_t}") for i in (1, 2, 3)]
                self.T = prefill_t
            except Exception as e:  # noqa: BLE001 - the ANE compiler may reject T>1 stateful functions
                print(f"[bundle] prefill_b{prefill_t} unavailable ({str(e)[:80]}); T=1 prefill", flush=True)
        self.load_ms = (time.time() - t) * 1000
        V = self.mc["vocab_size"]
        self.emb_q = np.memmap(os.path.join(path, "embed_tokens_q8.bin"), dtype=np.int8, mode="r").reshape(V, self.H)
        self.emb_s = np.fromfile(os.path.join(path, "embed_tokens_scales.bin"), dtype=np.float16)
        self.ple_q = np.memmap(os.path.join(path, "embed_tokens_per_layer_q8.bin"), dtype=np.int8, mode="r").reshape(V, self.PL)
        self.ple_s = np.fromfile(os.path.join(path, "embed_tokens_per_layer_scales.bin"), dtype=np.float16)
        self.cos_s = np.load(os.path.join(path, "cos_sliding.npy"))
        self.sin_s = np.load(os.path.join(path, "sin_sliding.npy"))
        self.cos_f = np.load(os.path.join(path, "cos_full.npy"))
        self.sin_f = np.load(os.path.join(path, "sin_full.npy"))
        self.snapshot: tuple[list[int], dict] | None = None

    # -- inputs --------------------------------------------------------------
    def embed(self, toks: list[int]) -> tuple[np.ndarray, np.ndarray]:
        idx = np.asarray(toks)
        h = self.emb_q[idx].astype(np.float32) * (self.emb_s[idx].astype(np.float32) / 127.0)[:, None] * self.mc["embed_scale"]
        p = self.ple_q[idx].astype(np.float32) * (self.ple_s[idx].astype(np.float32) / 127.0)[:, None] * self.mc["per_layer_embed_scale"]
        return h.astype(np.float16)[None], p.astype(np.float16)[None]

    def masks(self, start: int, n: int) -> tuple[np.ndarray, np.ndarray]:
        pos = np.arange(start, start + n)[:, None]
        full = np.where(np.arange(self.ctx)[None, :] <= np.minimum(pos, self.ctx - 1), 0, NEG).astype(np.float16)
        valid = np.minimum(pos + 1, self.W)
        sliding = np.where(np.arange(self.W)[None, :] < valid, 0, NEG).astype(np.float16)
        return full[None, None], sliding[None, None]

    def inputs(self, toks: list[int], start: int) -> tuple[dict, dict]:
        n = len(toks)
        h, plr = self.embed(toks)
        mf, ms = self.masks(start, n)
        sl = slice(start, start + n)
        rope = {"cos_s": self.cos_s[sl][None, None], "sin_s": self.sin_s[sl][None, None],
                "cos_f": self.cos_f[sl][None, None], "sin_f": self.sin_f[sl][None, None]}
        common = {"causal_mask_full": mf, "causal_mask_sliding": ms, **rope}
        pos = {"current_pos": np.array([start], dtype=np.int32), "ring_pos": np.array([start % self.W], dtype=np.int32)}
        return {"hidden_states": h, "per_layer_raw": plr, **common, **pos}, common

    def forward(self, toks: list[int], start: int, states) -> int:
        models = self.infer if len(toks) == 1 else self.prefill
        x1, common = self.inputs(toks, start)
        o1 = models[0].predict(x1, state=states[0])
        x2 = {**common, "hidden_states": o1["hidden_states_out"], "per_layer_combined": o1["per_layer_combined_out"],
              "current_pos": x1["current_pos"], "ring_pos": x1["ring_pos"]}
        o2 = models[1].predict(x2, state=states[1])
        x3 = {**common, "hidden_states": o2["hidden_states_out"], "per_layer_combined": o1["per_layer_combined_out"],
              **{k: o2[k] for k in ("kv13_k", "kv13_v", "kv14_k", "kv14_v")}}
        o3 = models[2].predict(x3)
        return int(np.asarray(o3["token_id"]).reshape(-1)[0])

    # -- sequences -----------------------------------------------------------
    def new_states(self):
        return [self.infer[0].make_state(), self.infer[1].make_state()]

    def run_prompt(self, ids: list[int], start: int, states) -> int:
        """Prefill ids[start:] from position `start`; returns the prediction after the last token."""
        pos, pred = start, None
        T = self.T
        while self.prefill and pos % T == 0 and pos + T <= len(ids):
            pred = self.forward(ids[pos:pos + T], pos, states)
            pos += T
        while pos < len(ids):
            pred = self.forward([ids[pos]], pos, states)
            pos += 1
        return pred

    def restore(self, ids: list[int]):
        """Fresh states, primed from the prefix snapshot when it matches `ids`. Returns (states, start)."""
        states = self.new_states()
        if self.snapshot:
            prefix, saved = self.snapshot
            if len(prefix) < len(ids) and ids[:len(prefix)] == prefix:
                for i, s in enumerate(states):
                    for name, arr in saved[i].items():
                        s.write_state(name, arr)
                return states, len(prefix)
        return states, 0

    def make_snapshot(self, prefix: list[int]) -> float:
        t = time.time()
        P = (len(prefix) // max(self.T, 1)) * max(self.T, 1)
        states = self.new_states()
        self.run_prompt(prefix[:P], 0, states)
        saved = [{n: states[0].read_state(n).copy() for n in ("kv_cache_sliding", "kv_cache_full")},
                 {n: states[1].read_state(n).copy() for n in ("kv_cache_sliding", "kv_cache_full")}]
        self.snapshot = (prefix[:P], saved)
        return (time.time() - t) * 1000

    def generate(self, ids: list[int], max_new: int) -> tuple[list[int], dict]:
        t0 = time.time()
        states, start = self.restore(ids)
        t_restore = time.time()
        pred = self.run_prompt(ids, start, states)
        t_prefill = time.time()
        out = [pred]
        pos = len(ids)
        token_times = [t_prefill]
        while len(out) < max_new and out[-1] not in EOS and pos < self.ctx:
            out.append(self.forward([out[-1]], pos, states))
            pos += 1
            token_times.append(time.time())
        t_end = time.time()
        decode_ms = (t_end - t_prefill) * 1000
        stats = {"prompt_tokens": len(ids), "cached_tokens": start, "prefilled_tokens": len(ids) - start,
                 "output_tokens": len(out), "restore_ms": (t_restore - t0) * 1000,
                 "prefill_ms": (t_prefill - t_restore) * 1000, "decode_ms": decode_ms,
                 "decode_tok_s": (len(out) - 1) / (decode_ms / 1000) if len(out) > 1 and decode_ms > 0 else None,
                 "total_ms": (t_end - t0) * 1000}
        return out, stats


def peak_rss_bytes() -> int:
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss  # bytes on macOS


# -- serve ---------------------------------------------------------------------
def serve(args) -> None:
    from transformers import AutoTokenizer

    tok = AutoTokenizer.from_pretrained(os.path.join(args.bundle, "hf_model"))
    bundle = Bundle(args.bundle, args.units, args.prefill_t)
    log = open(args.log, "a")
    log.write(json.dumps({"event": "load", "load_ms": bundle.load_ms, "units": args.units, "T": args.prefill_t,
                          "bundle": os.path.basename(args.bundle.rstrip("/"))}) + "\n")
    log.flush()

    def render(messages) -> list[int]:
        text = tok.apply_chat_template(messages, add_generation_prompt=True, tokenize=False)
        return list(tok(text, add_special_tokens=False)["input_ids"])

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = body["messages"]
            ids = render(messages)
            snapshot_ms = None
            if not args.no_prefix_cache:
                system = next((m["content"] for m in messages if m["role"] == "system"), None)
                if system is not None:
                    probe = render([{"role": "system", "content": system}, {"role": "user", "content": "⁣"}])
                    shared = 0
                    while shared < min(len(probe), len(ids)) and probe[shared] == ids[shared]:
                        shared += 1
                    want = ids[:shared]
                    have = bundle.snapshot[0] if bundle.snapshot else None
                    if have is None or want[:len(have)] != have or len(want) - len(have) >= max(bundle.T, 1):
                        snapshot_ms = bundle.make_snapshot(want)
            out, stats = bundle.generate(ids, int(body.get("max_tokens", 512)))
            text = tok.decode([t for t in out if t not in EOS], skip_special_tokens=True)
            finish = "stop" if out and out[-1] in EOS else "length"
            stats.update({"event": "request", "snapshot_ms": snapshot_ms, "finish": finish,
                          "peak_rss": peak_rss_bytes()})
            log.write(json.dumps(stats) + "\n")
            log.flush()
            reply = {"choices": [{"message": {"role": "assistant", "content": text}, "finish_reason": finish}],
                     "usage": {"prompt_tokens": stats["prompt_tokens"], "completion_tokens": stats["output_tokens"],
                               "prompt_tokens_details": {"cached_tokens": stats["cached_tokens"]}}}
            data = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    print(f"[serve] {args.bundle} units={args.units} T={args.prefill_t} load={bundle.load_ms:.0f}ms on :{args.port}", flush=True)
    server.serve_forever()


# -- parity --------------------------------------------------------------------
def parity(args) -> None:
    ref = json.load(open(args.reference))
    base_ref = {}
    if args.base_reference:
        base_ref = {(r["fixture"], r["mode"]): r["greedy"] for r in json.load(open(args.base_reference))["results"]}
    bundle = Bundle(args.bundle, args.units, args.prefill_t)
    rows = []

    def lcp(a, b):
        n = 0
        while n < min(len(a), len(b)) and a[n] == b[n]:
            n += 1
        return n

    for r in ref["results"]:
        ids, greedy = r["input_ids"], r["greedy"]
        # Teacher forcing along the reference continuation.
        states = bundle.new_states()
        preds = [bundle.run_prompt(ids, 0, states)]
        pos = len(ids)
        for t in greedy[:-1]:
            preds.append(bundle.forward([t], pos, states))
            pos += 1
        agree = sum(int(a == b) for a, b in zip(preds, greedy))
        first_div = next((i for i, (a, b) in enumerate(zip(preds, greedy)) if a != b), None)
        # Free greedy run (no snapshot) for exact-match.
        bundle.snapshot = None
        out, _ = bundle.generate(ids, len(greedy) + 4)
        exact = out[:len(greedy)] == greedy
        rows.append({"case": f"{r['fixture']}:{r['mode']}", "prompt_tokens": len(ids), "ref_tokens": len(greedy),
                     "teacher_forced_top1": agree / len(greedy), "first_divergence": first_div,
                     "greedy_exact_match": exact})
        other = base_ref.get((r["fixture"], r["mode"]))
        if other is not None:
            rows[-1].update({"adapter_vs_base_ref_differ": other != greedy,
                             "coreml_lcp_with_adapter_ref": lcp(out, greedy),
                             "coreml_lcp_with_base_ref": lcp(out, other),
                             "coreml_equals_base_ref": out[:len(other)] == other})
        print(json.dumps(rows[-1]), flush=True)
    tf = sum(r["teacher_forced_top1"] * r["ref_tokens"] for r in rows) / sum(r["ref_tokens"] for r in rows)
    summary = {"bundle": os.path.basename(args.bundle.rstrip("/")), "units": args.units,
               "reference": {"dtype": ref["dtype"], "adapter": ref["adapter"]}, "cases": rows,
               "teacher_forced_top1_weighted": tf, "greedy_exact": sum(r["greedy_exact_match"] for r in rows)}
    differ = [r for r in rows if r.get("adapter_vs_base_ref_differ")]
    if base_ref:
        summary["cases_where_adapter_changes_reference"] = len(differ)
        summary["of_those_coreml_closer_to_adapter"] = sum(
            r["coreml_lcp_with_adapter_ref"] > r["coreml_lcp_with_base_ref"] for r in differ)
        summary["of_those_coreml_closer_to_base"] = sum(
            r["coreml_lcp_with_adapter_ref"] < r["coreml_lcp_with_base_ref"] for r in differ)
    json.dump(summary, open(args.out, "w"), indent=2)
    print(f"[parity] teacher-forced top-1 {tf:.4f}; greedy exact {summary['greedy_exact']}/{len(rows)}")


def main() -> None:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--bundle", required=True)
    s.add_argument("--units", default="CPU_AND_NE")
    s.add_argument("--prefill-t", type=int, default=8)
    s.add_argument("--port", type=int, default=8095)
    s.add_argument("--log", required=True)
    s.add_argument("--no-prefix-cache", action="store_true")
    q = sub.add_parser("parity")
    q.add_argument("--bundle", required=True)
    q.add_argument("--units", default="CPU_AND_NE")
    q.add_argument("--prefill-t", type=int, default=8)
    q.add_argument("--reference", required=True)
    q.add_argument("--base-reference", help="hf_reference.py output without the adapter")
    q.add_argument("--out", required=True)
    args = p.parse_args()
    serve(args) if args.cmd == "serve" else parity(args)


if __name__ == "__main__":
    main()

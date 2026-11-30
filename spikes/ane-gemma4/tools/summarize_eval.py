"""Numbers-only aggregate of a cleanup-eval run over the 48 committed fixtures, per mode (dev + heldout pooled),
using cleanup-train/report.py's own `summary()` so term recall matches the learning-curve definition.

Usage: python summarize_eval.py RESULTS.json OUT.json [--label L] [--serve-log serve.jsonl]
"""

import argparse
import json
import os
import statistics
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "..", "scripts", "dev", "cleanup-train"))
from report import summary  # noqa: E402


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("results")
    p.add_argument("out")
    p.add_argument("--label", default="")
    p.add_argument("--serve-log")
    args = p.parse_args()
    runs = json.load(open(args.results))
    out = {"label": args.label, "modes": {}}
    for mode in ("line", "take"):
        results = [r for run in runs if run["mode"] == mode and run["split"] in ("dev", "heldout") for r in run["results"]]
        out["modes"][mode] = summary(results)
    if args.serve_log:
        rows = [json.loads(line) for line in open(args.serve_log)]
        calls = [r for r in rows if r.get("event") == "request"]
        def p50(key):
            values = [r[key] for r in calls if r.get(key) is not None]
            return round(statistics.median(values), 1) if values else None
        out["engine"] = {"calls": len(calls), "prefill_ms_p50": p50("prefill_ms"), "decode_ms_p50": p50("decode_ms"),
                         "decode_tok_s_p50": p50("decode_tok_s"), "prefilled_tokens_p50": p50("prefilled_tokens"),
                         "output_tokens_p50": p50("output_tokens"), "cached_tokens_p50": p50("cached_tokens"),
                         "peak_rss_bytes_max": max((r.get("peak_rss") or 0) for r in calls) if calls else None}
    json.dump(out, open(args.out, "w"), indent=2)
    for mode, s in out["modes"].items():
        print(f"{mode}: n={s['n']} term_recall={s['term_recall']} must_not={s['must_not_violations']} wer={s['wer']} "
              f"guard={s['guard_accepted']} lang={s['language_kept']} p50={s['p50_ms']} p95={s['p95_ms']}")
    if "engine" in out:
        print("engine:", out["engine"])


if __name__ == "__main__":
    main()

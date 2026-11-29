"""Numbers-only summary of a Swift bench JSONL (mac-cli or the phone's ane-cleanup-bench.jsonl).

Usage: python summarize_bench.py BENCH.jsonl OUT.json [--label L]
Drops generated tokens and text; keeps per-call phases and the per-mode p50/max.
"""

import argparse
import json
import statistics


def stats(values: list[float]) -> dict:
    values = sorted(values)
    if not values:
        return {}
    return {"n": len(values), "p50": round(statistics.median(values), 1), "max": round(values[-1], 1)}


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("bench")
    p.add_argument("out")
    p.add_argument("--label", default="")
    args = p.parse_args()
    rows = [json.loads(line) for line in open(args.bench)]
    calls = [r for r in rows if r.get("event") == "call" and "totalMs" in r]
    keep = ("case", "fixture", "mode", "promptTokens", "cachedTokens", "prefilledTokens", "decodeTokens", "prefillMs",
            "decodeMs", "decodeTokPerS", "totalMs", "stopped", "peakMiB")
    mode = lambda r: r.get("mode") or ("take" if r.get("case", "").endswith(":take") else "line")
    out = {
        "label": args.label,
        "load": [{k: v for k, v in r.items() if k not in ("tokens",)} for r in rows if r.get("event") == "load"],
        "lineMs": stats([r["totalMs"] for r in calls if mode(r) == "line"]),
        "takeMs": stats([r["totalMs"] for r in calls if mode(r) == "take"]),
        "prefillMs": stats([r["prefillMs"] for r in calls]),
        "prefillMsPerToken": stats([r["prefillMs"] / r["prefilledTokens"] for r in calls if r.get("prefilledTokens")]),
        "decodeTokPerS": stats([r["decodeTokPerS"] for r in calls if r.get("decodeTokPerS")]),
        "peakMiB": max((r.get("peakMiB") or 0) for r in rows) if rows else None,
        "calls": [{k: (round(r[k], 1) if isinstance(r.get(k), float) else r.get(k)) for k in keep if k in r} for r in calls],
    }
    json.dump(out, open(args.out, "w"), indent=2)
    print({k: out[k] for k in ("lineMs", "takeMs", "prefillMsPerToken", "decodeTokPerS", "peakMiB")})


if __name__ == "__main__":
    main()

# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Aggregates of the cleanup fine-tuning pilot (#228) for the repo: numbers only, never text. Reads private
`cleanup-eval run` results (results.json, report.md, an optional peak-memory file) and training stats, and writes
one JSON and one Markdown table.

    uv run scripts/dev/cleanup-train/report.py --run base=DIR --run n500=DIR ... --train n500=STATS.json ... \
        --out scripts/dev/cleanup-train/results/learning-curve

Sets: `corrections` (a, human corrections: must/must-not terms), `realref` (b, real held-out scored against the
teacher's text: WER only), `dev` + `heldout` (c, the committed fixtures, line and take). Every quality number scores
the text that would land (the raw input when the guard rejects), as `cleanup-eval` does.
"""

import argparse
import json
import math
import os
import re

SETS = {"a": ["corrections"], "b": ["realref"], "c": ["dev", "heldout"]}
from prepare import PRIVATE, require  # same folder; one owner of the private layout and the missing-input error


def percentile(values: list, p: float) -> int | None:
    if not values:
        return None
    values = sorted(values)
    rank = math.ceil(p * len(values))
    return values[max(0, min(len(values) - 1, rank - 1))]


def summary(results: list) -> dict:
    """The eval's `CleanupSummary` over any slice of results."""
    scores = [r["score"] for r in results]
    total = sum(s["mustContainTotal"] for s in scores)
    reference_tokens = sum(s["referenceTokens"] for s in scores)
    judged = [r["languageKept"] for r in results if r.get("languageKept") is not None]
    warm = [r["latencyMs"] for r in results if not r["cold"] and not r.get("failure")]
    out = {
        "n": len(results),
        "pass": sum(s["passed"] for s in scores),
        "term_recall": round(sum(s["mustContainHits"] for s in scores) / total, 4) if total else None,
        "terms": total,
        "must_not_violations": sum(len(s["violations"]) for s in scores),
        "wer": round(sum(s["editDistance"] or 0 for s in scores) / reference_tokens, 4) if reference_tokens else None,
        "cased_wer": round(sum(s["casedEditDistance"] or 0 for s in scores) / reference_tokens, 4) if reference_tokens else None,
        "language_kept": round(sum(judged) / len(judged), 4) if judged else None,
        "lead_ins": sum(1 for r in results if r.get("prefaced")),
        "guard_accepted": sum(1 for r in results if r["guardAccepted"]),
        "failed": sum(1 for r in results if r.get("failure")),
        "p50_ms": percentile(warm, 0.5),
        "p95_ms": percentile(warm, 0.95),
    }
    usage = [r["usage"] for r in results if r.get("usage")]
    if usage:
        out["prompt_tokens"] = sum(u.get("promptTokens") or 0 for u in usage)
        out["cached_prompt_tokens"] = sum(u.get("cachedTokens") or 0 for u in usage)
        out["completion_tokens"] = sum(u.get("completionTokens") or 0 for u in usage)
        out["cut_at_max_tokens"] = sum(1 for u in usage if u.get("finishReason") == "length")
    return out


def correction_terms(results: list) -> dict:
    """Set (a) split by what the raw transcript already had: a user term already in the raw text must be kept, one
    missing from it must be fixed; a removed term in the raw text must be dropped. Counts only."""
    path = os.path.join(PRIVATE, "data", "sets", "corrections.jsonl")
    fixtures = {f["name"]: f for f in map(json.loads, open(path))} if os.path.exists(path) else {}
    tally = dict(keep=0, kept=0, fix=0, fixed=0, drop=0, dropped=0)
    for result in results:
        item = fixtures.get(result["fixture"])
        if not item:
            continue
        raw, landed = item["input"], result["landed"]
        for t in item["mustContain"]:
            if t in raw:
                tally["keep"] += 1; tally["kept"] += t in landed
            else:
                tally["fix"] += 1; tally["fixed"] += t in landed
        for t in item["mustNotContain"]:
            if t in raw:
                tally["drop"] += 1; tally["dropped"] += t not in landed
    return tally


def load_run(spec: str) -> dict:
    """`DIR` or `DIR@ENGINE` (a run of several engines, e.g. haiku and sonnet)."""
    directory, _, engine = spec.partition("@")
    with open(require(os.path.join(directory, "results.json"), "a `cleanup-eval run --out` folder")) as f:
        records = [r for r in json.load(f) if not engine or r["engine"] == engine]
    run = {"engine": records[0]["engine"] if records else None, "sets": {}}
    for key, splits in SETS.items():
        picked = [r for r in records if r["split"] in splits]
        if not picked:
            continue
        everything = [x for r in picked for x in r["results"]]
        entry = {"all": summary(everything)}
        if key == "a":
            entry["terms"] = correction_terms(everything)
        entry["by_language"] = {lang: summary(rows) for lang in ("de", "en", "mixed")
                                if (rows := [x for x in everything if x["language"] == lang])}
        for mode in ("line", "take"):
            rows = [x for r in picked if r["mode"] == mode for x in r["results"]]
            if rows:
                entry[mode] = summary(rows)
        run["sets"][key] = entry
    cold = [x["latencyMs"] for r in records for x in r["results"] if x["cold"]]
    run["cold_ms"] = cold[0] if cold else None
    report = os.path.join(directory, "report.md")
    if os.path.exists(report):
        match = re.search(r"Load average \(1 min\) at start ([\d.?]+), at end ([\d.?]+)", open(report).read())
        if match:
            run["load_1min"] = [match.group(1).rstrip("."), match.group(2).rstrip(".")]
    peak = os.path.join(directory, "peak")
    if os.path.exists(peak):
        run["mlx_peak_gib"] = round(int(open(peak).read().strip()) / 2**30, 2)
    return run


def load_training(stats_path: str) -> dict:
    """`train.sh`'s stats, the run's size and iterations from its config, and the validation losses from its log
    (`<stats>.log` beside `<stats>.json`, mlx_lm.lora's console output)."""
    with open(require(stats_path, "written by train.sh")) as f:
        stats = json.load(f)
    config_path = os.path.join(os.path.dirname(os.path.abspath(stats_path)), stats.get("config") or "")
    config = open(config_path).read() if stats.get("config") and os.path.exists(config_path) else ""
    data = re.search(r"^data: (.+)$", config, re.M)
    iters = re.search(r"^iters: (\d+)$", config, re.M)
    rank = re.search(r"^\s+rank: (\d+)$", config, re.M)
    layers = re.search(r"^num_layers: (-?\d+)$", config, re.M)
    lr = re.search(r"^learning_rate: ([\d.e-]+)$", config, re.M)
    out = {k: v for k, v in stats.items() if k != "config"}
    if data and os.path.exists(os.path.join(data.group(1), "train.jsonl")):
        out["train_n"] = sum(1 for _ in open(os.path.join(data.group(1), "train.jsonl")))
    out.update({k: (m.group(1) if m else None) for k, m in (("iters", iters), ("rank", rank), ("num_layers", layers), ("lr", lr))})
    log = stats_path.removesuffix(".json") + ".log"
    if os.path.exists(log):
        plain = re.sub(r"\x1b\[[0-9;]*m", "", open(log, errors="replace").read())
        losses = [(int(i), float(v)) for i, v in re.findall(r"^\s*(\d+)\s+val\s+([\d.]+)", plain, re.M)]
        out["val_losses"] = losses
        out["val_loss"] = losses[-1][1] if losses else None
    return out


def pct(value) -> str:
    return "–" if value is None else f"{value * 100:.1f}%"


def markdown(runs: dict, training: dict) -> str:
    lines = ["| model | train n | (a) term recall | (a) kept / fixed | (a) must-not viol. | (a) pass | (b) WER vs teacher | (b) cased WER | "
             "(c) term recall line / take | (c) must-not viol. | (c) WER line / take | language kept | lead-ins | guard accepted | "
             "p50 ms (c) line / take | p95 ms (c) line / take | MLX peak GiB | load 1 min |",
             "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
    get = lambda s, k: s.get(k) if s else None
    for label, run in runs.items():
        sets = run["sets"]
        a, b, c = sets.get("a", {}).get("all"), sets.get("b", {}).get("all"), sets.get("c", {})
        terms = sets.get("a", {}).get("terms")
        cl, ct = c.get("line"), c.get("take")
        everything = [s.get("all") for s in sets.values() if s.get("all")]
        judged = [(x["language_kept"], x["n"] - x["failed"]) for x in everything if x["language_kept"] is not None]
        kept = sum(k * n for k, n in judged) / sum(n for _, n in judged) if judged else None
        lead = sum(x["lead_ins"] for x in everything)
        accepted = sum(x["guard_accepted"] for x in everything)
        total = sum(x["n"] for x in everything)
        split = f"{terms['kept']}/{terms['keep']} / {terms['fixed']}/{terms['fix']}" if terms and terms["keep"] + terms["fix"] else "–"
        lines.append(
            f"| {label} | {training.get(label, {}).get('train_n', '–')} | {pct(get(a, 'term_recall'))} | {split} "
            f"| {get(a, 'must_not_violations') if a else '–'} | {f'{a['pass']}/{a['n']}' if a else '–'} | {pct(get(b, 'wer'))} | {pct(get(b, 'cased_wer'))} "
            f"| {pct(get(cl, 'term_recall'))} / {pct(get(ct, 'term_recall'))} "
            f"| {(get(cl, 'must_not_violations') or 0) + (get(ct, 'must_not_violations') or 0) if cl or ct else '–'} "
            f"| {pct(get(cl, 'wer'))} / {pct(get(ct, 'wer'))} | {pct(kept)} | {lead} | {accepted}/{total} "
            f"| {get(cl, 'p50_ms') or '–'} / {get(ct, 'p50_ms') or '–'} | {get(cl, 'p95_ms') or '–'} / {get(ct, 'p95_ms') or '–'} "
            f"| {run.get('mlx_peak_gib', '–')} | {' → '.join(run.get('load_1min', [])) or '–'} |")
    lines += ["", "| model | (b) WER de / en / mixed | (c) term recall de / en / mixed | (c) WER de / en / mixed |", "|---|---|---|---|"]
    for label, run in runs.items():
        b = run["sets"].get("b", {}).get("by_language", {})
        c = run["sets"].get("c", {}).get("by_language", {})
        triple = lambda d, k: " / ".join(pct(d.get(lang, {}).get(k)) for lang in ("de", "en", "mixed"))
        lines.append(f"| {label} | {triple(b, 'wer')} | {triple(c, 'term_recall')} | {triple(c, 'wer')} |")
    if training:
        lines += ["", "| run | train n | iters | wall | peak GiB | final val loss |", "|---|---|---|---|---|---|"]
        for label, t in training.items():
            wall = t.get("wall_s")
            lines.append(f"| {label} | {t.get('train_n', '–')} | {t.get('iters', '–')} | {f'{wall / 3600:.2f} h' if wall else '–'} "
                         f"| {t.get('peak_gib', '–')} | {t.get('val_loss', '–')} |")
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--run", action="append", default=[], help="LABEL=DIR[@ENGINE] of a cleanup-eval run")
    parser.add_argument("--train", action="append", default=[], help="LABEL=STATS.json of a training run")
    parser.add_argument("--bedrock-log", help="bedrock-bridge.py --usage-log file (aggregated: tokens, cost estimate)")
    parser.add_argument("--counts", action="append", default=[], help="prepare.py counts.json files (numbers only)")
    parser.add_argument("--out", required=True, help="output path without extension")
    args = parser.parse_args()
    runs = {label: load_run(path) for label, path in (item.split("=", 1) for item in args.run)}
    training = {label: load_training(path) for label, path in (item.split("=", 1) for item in args.train)}
    extra = {}
    if args.bedrock_log:
        # bedrock-bridge.py's usage log (tokens and latency per call, no text); GLM-5 eu-north-1 on-demand rates from
        # AWS's public price list (offers/v1.0/aws/AmazonBedrock/current/eu-north-1, published 2026-11-25).
        rows = [json.loads(line) for line in open(args.bedrock_log)]
        tokens_in = sum(r["inputTokens"] or 0 for r in rows)
        tokens_out = sum(r["outputTokens"] or 0 for r in rows)
        extra["bedrock"] = {"calls": len(rows), "regions": sorted({r["region"] for r in rows}), "input_tokens": tokens_in,
                            "output_tokens": tokens_out, "cache_read_tokens": sum(r.get("cacheReadInputTokens") or 0 for r in rows),
                            "usd_per_million": {"input": 1.20, "output": 3.84},
                            "estimated_usd": round(tokens_in * 1.20e-6 + tokens_out * 3.84e-6, 2),
                            "p50_ms": percentile([r["ms"] for r in rows], 0.5)}
    for path in args.counts:
        extra.setdefault("data_counts", {})[os.path.basename(os.path.dirname(path))] = json.load(open(path))
    os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)
    with open(args.out + ".json", "w") as f:
        json.dump({"runs": runs, "training": training, **extra}, f, indent=1)
    with open(args.out + ".md", "w") as f:
        f.write(markdown(runs, training))
    print(markdown(runs, training))


if __name__ == "__main__":
    main()

"""Token counts of the compact cleanup prompts under the Gemma 4 chat template.

Prints aggregate counts only (no prompt text): the shared system-prefix length, and
per-mode p50/max of total prompt tokens. Usage:
  python prompt_tokens.py HF_DIR PROMPTS.jsonl
"""

import json
import statistics
import sys

from transformers import AutoTokenizer


def render(tok, system: str, user: str) -> list[int]:
    messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    text = tok.apply_chat_template(messages, add_generation_prompt=True, tokenize=False)
    return list(tok(text, add_special_tokens=False)["input_ids"])


def common_prefix(a: list[int], b: list[int]) -> int:
    n = 0
    while n < min(len(a), len(b)) and a[n] == b[n]:
        n += 1
    return n


def main() -> None:
    tok = AutoTokenizer.from_pretrained(sys.argv[1])
    rows = [json.loads(line) for line in open(sys.argv[2])]
    by_mode: dict[str, list[int]] = {}
    prefix = None
    first = None
    for row in rows:
        ids = render(tok, row["system"], row["user"])
        by_mode.setdefault(row["mode"], []).append(len(ids))
        if first is None:
            first = ids
            prefix = len(ids)
        else:
            prefix = min(prefix, common_prefix(first, ids))
    systems = {row["system"] for row in rows}
    print(f"distinct system texts: {len(systems)}")
    print(f"shared token prefix across all prompts: {prefix}")
    for mode, counts in by_mode.items():
        print(f"{mode}: n={len(counts)} p50={statistics.median(counts):.0f} max={max(counts)} min={min(counts)}")
    sample = render(tok, "SYS", "USER")
    print("template skeleton:", repr(tok.decode(sample)))


if __name__ == "__main__":
    main()

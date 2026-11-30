"""Tokenize cleanup-eval prompts into requests for the Swift bench (mac-cli/main.swift).

Each row: case "<fixture>:<mode>", the Gemma chat-template token IDs, the length of the
system-prompt prefix every request shares, and maxNew (the app's DictationTakeLimits rule,
capped by the context). Usage:
  python make_requests.py TOKENIZER_DIR prompts.jsonl OUT.jsonl [--ctx 1024] [--only a:line,b:take]
"""

import argparse
import json

from transformers import AutoTokenizer


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("tokenizer")
    p.add_argument("prompts")
    p.add_argument("out")
    p.add_argument("--ctx", type=int, default=1024)
    p.add_argument("--only", default="")
    args = p.parse_args()
    tok = AutoTokenizer.from_pretrained(args.tokenizer)

    def render(system: str, user: str) -> list[int]:
        text = tok.apply_chat_template([{"role": "system", "content": system}, {"role": "user", "content": user}],
                                       add_generation_prompt=True, tokenize=False)
        return list(tok(text, add_special_tokens=False)["input_ids"])

    wanted = {c for c in args.only.split(",") if c}
    with open(args.out, "w") as out:
        for line in open(args.prompts):
            row = json.loads(line)
            case = f"{row['fixture']}:{row['mode']}"
            if wanted and case not in wanted:
                continue
            ids = render(row["system"], row["user"])
            a, b = render(row["system"], "A"), render(row["system"], "B")
            prefix = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
            characters = len(json.loads(row["user"]).get("text", "")) if row["user"].startswith("{") else len(row["user"])
            max_new = min(max(1024, characters // 2 + 512), args.ctx - len(ids))
            out.write(json.dumps({"case": case, "ids": ids, "prefix": prefix, "maxNew": max_new}) + "\n")


if __name__ == "__main__":
    main()

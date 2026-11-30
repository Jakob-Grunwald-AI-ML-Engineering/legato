"""Print the decoded replies from a Swift bench JSONL (public fixtures only).

Usage: python decode_outputs.py TOKENIZER_DIR BENCH.jsonl [N]
"""

import json
import sys

from transformers import AutoTokenizer

tok = AutoTokenizer.from_pretrained(sys.argv[1])
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 1000
for line in list(open(sys.argv[2]))[:limit + 1]:
    row = json.loads(line)
    if row.get("event") == "call":
        print(row["case"], "→", repr(tok.decode(row["tokens"], skip_special_tokens=True)))

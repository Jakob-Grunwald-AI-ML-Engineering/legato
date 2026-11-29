"""Print tensor-size groups of a safetensors checkpoint and the keys of a PEFT adapter.

Reads headers only; prints sizes and key names, never tensor values.
Usage: python inspect_weights.py MODEL.safetensors [ADAPTER.safetensors]
"""

import collections
import json
import struct
import sys


def header(path: str) -> dict:
    with open(path, "rb") as f:
        n = struct.unpack("<Q", f.read(8))[0]
        h = json.loads(f.read(n))
    h.pop("__metadata__", None)
    return h


def group(key: str) -> str:
    if "language_model" in key:
        if "embed_tokens_per_layer" in key:
            return "text.per_layer_embedding"
        if "embed_tokens" in key:
            return "text.embedding"
        if ".layers." in key:
            return "text.layers"
        return "text.other"
    return key.split(".")[1] if key.startswith("model.") else key.split(".")[0]


def main() -> None:
    h = header(sys.argv[1])
    sizes: collections.Counter[str] = collections.Counter()
    for key, meta in h.items():
        sizes[group(key)] += meta["data_offsets"][1] - meta["data_offsets"][0]
    for name, size in sorted(sizes.items()):
        print(f"{name:28s} {size / 2**30:7.3f} GiB")
    print("dtypes:", sorted({m["dtype"] for m in h.values()}))
    layer0 = sorted(k for k in h if "language_model.layers.0." in k)
    print("layer 0 keys:", layer0)
    if len(sys.argv) > 2:
        a = header(sys.argv[2])
        keys = sorted(a)
        print("adapter tensors:", len(keys), "dtypes:", sorted({a[k]["dtype"] for k in keys}))
        print("adapter prefixes:", sorted({k.split(".layers.")[0] for k in keys}))
        print("adapter sample:", keys[:3])


if __name__ == "__main__":
    main()

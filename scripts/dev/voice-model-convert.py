# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["torch==2.7.0", "torchaudio==2.7.0", "coremltools==9.0", "numpy==2.3.4", "scipy==1.16.3"]
# ///
"""Convert the ReDimNet2-B3 multilingual speaker model to Core ML for Legato (scripts/dev/voice-model.md).

  uv run scripts/dev/voice-model-convert.py OUT_DIR [--check WAV ...]

Fetches the pinned source and weights into $MODELS_DIR/redimnet2 (default ~/.local/share/models), converts the
whole model (its convolution front end included) with a flexible input length, compiles it to an .mlmodelc and
writes `assets.json` (path and sha256 per file). `--check` compares Core ML with PyTorch on 16 kHz mono WAV files:
cosine between the two embeddings for 0.35, 1, 2 and 10 s windows. Prints numbers only.
"""
import argparse, hashlib, json, os, subprocess, sys, urllib.request, wave
from pathlib import Path

import numpy as np
import torch
import coremltools as ct

SOURCE = "https://github.com/PalabraAI/redimnet2.git"
SOURCE_COMMIT = "c5bbe0b76e37df698c403f8844e41304ceab6307"
WEIGHTS = "https://github.com/PalabraAI/redimnet2/releases/download/v1.0.0/b3-vb2+vox2+cnc2_v0-lm.pt"
WEIGHTS_SHA256 = "b64989536ef8822447d72517ad9019b870a951e85a3f176f0ed42d2a4c3d811d"
NAME = "ReDimNet2B3"
SR = 16000
MIN_SAMPLES = 5600   # 0.35 s, the shortest window Legato embeds
MAX_SAMPLES = 60 * SR


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch(cache):
    src = cache / "src"
    if not (src / ".git").exists():
        subprocess.run(["git", "clone", "-q", SOURCE, str(src)], check=True)
    subprocess.run(["git", "-C", str(src), "checkout", "-q", SOURCE_COMMIT], check=True)
    ckpt = cache / Path(WEIGHTS).name
    if not ckpt.exists():
        urllib.request.urlretrieve(WEIGHTS, ckpt)
    digest = sha256(ckpt)
    if WEIGHTS_SHA256 and digest != WEIGHTS_SHA256:
        sys.exit(f"weights sha256 {digest} != pinned {WEIGHTS_SHA256}")
    print(f"weights sha256 {digest}")
    return src, ckpt


def load(src, ckpt):
    sys.path.insert(0, str(src))
    from redimnet2.redimnet2 import ReDimNet2Wrap
    sd = torch.load(ckpt, map_location="cpu", weights_only=False)
    model = ReDimNet2Wrap(**sd["model_config"])
    res = model.load_state_dict(sd["state_dict"])
    assert not res.missing_keys and not res.unexpected_keys, res
    return model.eval()


def read_wav(path):
    with wave.open(str(path)) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1 and w.getsampwidth() == 2, path
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0


def unit(v):
    v = np.asarray(v, dtype=np.float64).reshape(-1)
    return v / np.linalg.norm(v)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out", type=Path)
    ap.add_argument("--check", nargs="*", type=Path, default=[])
    args = ap.parse_args()
    cache = Path(os.environ.get("MODELS_DIR", Path.home() / ".local/share/models")) / "redimnet2"
    cache.mkdir(parents=True, exist_ok=True)
    model = load(*fetch(cache))

    example = torch.randn(1, 2 * SR) * 0.1
    traced = torch.jit.trace(model, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="audio", shape=(1, ct.RangeDim(MIN_SAMPLES, MAX_SAMPLES, default=2 * SR)), dtype=np.float32)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
        # FP16 overflows in the front end (every embedding NaN); FP32 matches PyTorch to cosine 1.00000.
        compute_precision=ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
        convert_to="mlprogram",
    )
    mlmodel.short_description = ("ReDimNet2-B3 (vb2+vox2+cnc2, lm) speaker embedding, 192-d, from 16 kHz mono audio in [-1, 1]. "
                                 "Weights MIT (PalabraAI/redimnet2); training data includes VoxBlink2 (CC BY-NC-SA 4.0).")
    mlmodel.version = f"redimnet2@{SOURCE_COMMIT[:8]} {Path(WEIGHTS).name} fp32"
    args.out.mkdir(parents=True, exist_ok=True)
    package = args.out / f"{NAME}.mlpackage"
    mlmodel.save(str(package))
    subprocess.run(["xcrun", "coremlc", "compile", str(package), str(args.out)], check=True, stdout=subprocess.DEVNULL)
    compiled = args.out / f"{NAME}.mlmodelc"
    files = sorted(p for p in compiled.rglob("*") if p.is_file())
    assets = [dict(path=str(p.relative_to(args.out)), sha256=sha256(p), bytes=p.stat().st_size) for p in files]
    (args.out / "assets.json").write_text(json.dumps(assets, indent=2) + "\n")
    print(f"{compiled}: {sum(a['bytes'] for a in assets) / 1e6:.1f} MB in {len(assets)} files")

    if args.check:
        loaded = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
        sims = {}
        for path in args.check:
            x = read_wav(path)
            for secs in (0.35, 1.0, 2.0, 10.0):
                n = int(secs * SR)
                for start in range(0, max(1, len(x) - n), max(n, 3 * SR)):
                    piece = x[start:start + n]
                    if len(piece) < n:
                        continue
                    with torch.no_grad():
                        ref = unit(model(torch.from_numpy(piece)[None]).numpy())
                    got = unit(loaded.predict({"audio": piece[None].astype(np.float32)})["embedding"])
                    sims.setdefault(secs, []).append(float(ref @ got))
        for secs, v in sims.items():
            v = np.asarray(v)
            print(f"parity {secs:>5.2f} s: n={len(v)} min={v.min():.5f} median={np.median(v):.5f}")


if __name__ == "__main__":
    main()

# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Data for the cleanup fine-tuning pilot (#228): eval sets, training pool, chat-format training subsets and LoRA
configs, from Jakob's own dictation history. Everything it writes goes to the private training folder (mode 700);
it prints counts only, never text. Method and results: docs/research/local-fine-tuning.md.

    uv run scripts/dev/cleanup-train/prepare.py data         # eval sets (a) corrections, (b) real held-out; pool chunks
    uv run scripts/dev/cleanup-train/prepare.py reference    # (b) gets the teacher's guard-accepted text as reference
    uv run scripts/dev/cleanup-train/prepare.py sft          # nested stratified subsets + shared validation + configs
    uv run scripts/dev/cleanup-train/prepare.py selfcheck    # eval sets and training data are disjoint
    uv run scripts/dev/cleanup-train/prepare.py test         # unit checks of the helpers (no private data needed)

Inputs (read only): the Mac's `history.jsonl` and `Corrections/` (copied into the private folder first), the iPhone's
pulled copy. A history entry teaches only through `DictationEntry.spokenEvidence` (not Magic, not provisional, the
retained recognition when part was discarded); composer entries are excluded (their text is written, not spoken).
`text` of a cleaned entry is Claude's output and is never read as a target: targets come from the open teacher only.
"""

import argparse
import bisect
import glob
import hashlib
import json
import math
import os
import random
import re
import sys
import unicodedata
from collections import Counter, defaultdict

PRIVATE = os.environ.get("LEGATO_TRAINING_DIR", os.path.expanduser("~/Library/Caches/legato/training"))
SOURCES = {
    "mac": (f"{PRIVATE}/source/mac/history.jsonl", f"{PRIVATE}/source/mac/Corrections"),
    "iphone": (f"{PRIVATE}/iphone/history.jsonl", f"{PRIVATE}/iphone/Corrections"),
}
REPO_FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cleanup-eval", "Fixtures")
DATA = f"{PRIVATE}/data"
SPOKEN_ENGINES = {"dictation", "nemotron-latin-1120", "apple-speech"}
MIN_WORDS, MAX_WORDS = 3, 350          # shorter is noise; longer would not fit the training sequence length
LINE_MAX_WORDS = 25                    # up to this a dictation is cleaned as a line, above as a take
NEAR_DUPLICATE, LEAK = 0.8, 0.6        # word-bigram Jaccard: dedup inside a set, and the bar for eval leakage
REAL_HELDOUT, REAL_FLOOR = 200, 10
TERM_MAX_WORDS = 4
SEED = 228

# Function words only (no nouns), with words common to both languages removed ("in", "so", "was", "an", "die", …).
DE = set("""der das und ist nicht ich du wir ihr sie es ein eine einen einem einer zu mit auf für von den dem des im
sich auch noch nur dann aber wenn dass wie hat haben wird werden kann können mal ja nein doch schon jetzt hier oder
bei aus vom zum zur ist sind war waren mir mich dir dich uns euch sein seine ihre ihren eigentlich gerade halt eben
weil damit nach über unter vor wieder sehr viel mehr keine kein etwas nichts alles diese dieser dieses heute morgen
gibt geht gehen machen muss müssen soll sollen will wollen würde möchte bitte danke genau okay""".split())
EN = set("""the and is are to of a that it you i we they he she for on with this be not have has had was were but
what if can could do does did just would should will there their them our your my me us from at by about which when
where who how all any some more very really because then than into out up been being these those its it's i'm don't
can't thanks please yeah""".split()) - {"okay"}


# MARK: Text helpers

def normalize(text: str) -> str:
    text = unicodedata.normalize("NFKC", text).lower()
    return " ".join(re.findall(r"[\w']+", text))


def shingles(text: str) -> frozenset:
    words = normalize(text).split()
    if len(words) < 2:
        return frozenset(words)
    return frozenset(zip(words, words[1:]))


def jaccard(a: frozenset, b: frozenset) -> float:
    if not a and not b:
        return 1.0
    return len(a & b) / len(a | b)


def language(text: str) -> str:
    """`de`, `en` or `mixed`: function-word counts of each language (stratification only; the guards judge drift)."""
    words = normalize(text).split()
    de = sum(w in DE for w in words)
    en = sum(w in EN for w in words)
    if de + en < 2:
        return "de" if re.search(r"[äöüß]", text.lower()) else "en"
    if min(de, en) >= 2 and min(de, en) / max(de, en) >= 0.25:
        return "mixed"
    return "de" if de > en else "en"


def bucket(text: str) -> str:
    return "line" if len(text.split()) <= LINE_MAX_WORDS else "take"


def stable_key(text: str) -> str:
    return hashlib.sha256(f"{SEED}:{text}".encode()).hexdigest()


def near_duplicates(items: list, threshold: float, against: list | None = None) -> set:
    """Indices in `items` whose shingles reach `threshold` Jaccard with an earlier item (or, with `against`, with any
    item there). Sizes bound Jaccard (|small| / |large|), so only items of similar size are compared."""
    sets = [shingles(t) for t in items]
    hits = set()
    if against is not None:
        pool = sorted((shingles(t) for t in against), key=len)
        sizes = [len(p) for p in pool]
        for i, s in enumerate(sets):
            lo = bisect.bisect_left(sizes, math.floor(len(s) * threshold))
            hi = bisect.bisect_right(sizes, math.ceil(len(s) / threshold))
            if any(jaccard(s, pool[k]) >= threshold for k in range(lo, hi)):
                hits.add(i)
        return hits
    kept: list = []  # kept indices, ascending size: a later item can only match a kept one at least `threshold` its size
    for i in sorted(range(len(sets)), key=lambda i: len(sets[i])):
        s, floor = sets[i], math.floor(len(sets[i]) * threshold)
        duplicate = False
        for j in reversed(kept):
            if len(sets[j]) < floor:
                break
            if jaccard(s, sets[j]) >= threshold:
                duplicate = True
                break
        if duplicate:
            hits.add(i)
        else:
            kept.append(i)
    return hits


# MARK: Sources

def spoken_evidence(entry: dict) -> str | None:
    """`DictationEntry.spokenEvidence` (Sources/LegatoCore/History.swift), limited to spoken engines."""
    if entry.get("instructionStatus") is not None or entry.get("engineID") == "instruction" or entry.get("provisional") is True:
        return None
    if entry.get("engineID") not in SPOKEN_ENGINES:
        return None
    return entry.get("retainedRecognition") or entry.get("rawText") or entry.get("text")


def load_history() -> list:
    rows = []
    for source, (history, _) in SOURCES.items():
        with open(require(history, f"{source} history copy")) as f:
            for line in f:
                if line.strip():
                    entry = json.loads(line)
                    text = spoken_evidence(entry)
                    if text and text.strip():
                        rows.append({"id": entry["id"].upper(), "source": source, "text": text.strip(), "date": entry["date"]})
    return rows


def load_corrections() -> list:
    records = []
    for source, (_, directory) in SOURCES.items():
        for path in sorted(glob.glob(f"{directory}/*.json")):  # top level only: `Terms/` holds term evidence, not edits
            with open(path) as f:
                record = json.load(f)
            if record.get("eligibleForLearning") is False:
                continue
            record["source"] = source
            records.append(record)
    return records


def term(value: str) -> str | None:
    """A correction's removed or replacement span as a scoreable term: trimmed of edge punctuation, 1–4 words, with
    at least one letter or digit."""
    value = value.strip().strip(".,;:!?\"'()[]")
    if len(value) < 2 or not re.search(r"\w", value) or len(value.split()) > TERM_MAX_WORDS:
        return None
    return value


def correction_cases(records: list) -> list:
    """(a) One case per corrected dictation: the raw transcript in, the user's replacements must appear and the removed
    spans must not. A term is kept only when the user's final text satisfies it (a later edit can undo an earlier one,
    and a removed word may still stand elsewhere), so the human-approved text always passes."""
    by_dictation = defaultdict(list)
    for record in records:
        by_dictation[record["dictationID"].upper()].append(record)
    cases = []
    for dictation_id, group in by_dictation.items():
        group.sort(key=lambda r: r["date"])
        raw = group[-1]["rawText"].strip()
        final = group[-1]["afterText"]
        must, must_not = [], []
        for record in group:
            replacement, removed = term(record["replacement"]), term(record["removed"])
            if replacement and replacement in final and replacement not in must:
                must.append(replacement)
            if removed and removed not in final and removed not in must_not:
                must_not.append(removed)
        words = len(raw.split())
        if (must or must_not) and MIN_WORDS <= words <= MAX_WORDS:
            cases.append({"dictationID": dictation_id, "source": group[-1]["source"], "input": raw,
                          "mustContain": must, "mustNotContain": must_not})
    return cases


# MARK: Splits

def fixture(name: str, text: str, mode: str, must=(), must_not=(), reference=None) -> dict:
    """The eval's `CleanupFixture` (scripts/dev/cleanup-eval/Sources/cleanup-eval/CleanupScorer.swift)."""
    return {"name": name, "language": language(text), "length": "short" if mode == "line" else "long", "input": text,
            "vocabulary": [], "mustContain": list(must), "mustNotContain": list(must_not), "reference": reference, "mode": mode}


def repo_fixture_texts() -> list:
    texts = []
    for path in glob.glob(f"{REPO_FIXTURES}/*/*.json"):
        with open(path) as f:
            item = json.load(f)
        texts += [item["input"]] + ([item["reference"]] if item.get("reference") else [])
    return texts


def stratified_order(items: list, stratum) -> list:
    """All items in an order whose every prefix is stratified: each stratum is shuffled (stable keys) and its i-th item
    sits at its quantile (i + 0.5) / n, so prefixes of 500, 1,000, 2,000 … are nested and proportional."""
    groups = defaultdict(list)
    for item in items:
        groups[stratum(item)].append(item)
    ranked = []
    for key, group in groups.items():
        group.sort(key=lambda it: stable_key(it["text"] if "text" in it else it["input"]))
        ranked += [((i + 0.5) / len(group), stable_key(str(key)), item) for i, item in enumerate(group)]
    ranked.sort(key=lambda r: (r[0], r[1]))
    return [item for _, _, item in ranked]


def write_jsonl(path: str, rows: list) -> None:
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        for row in rows:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")


LAYOUT = ("LEGATO_TRAINING_DIR={private} holds source/mac/history.jsonl, source/mac/Corrections/, iphone/history.jsonl, "
          "data/, teacher/, runs/ (see scripts/dev/cleanup-train/README.md)")


def require(path: str, hint: str = "") -> str:
    """The path when it exists; else a one-line error naming it and the folder layout, no traceback."""
    if not os.path.exists(path):
        sys.exit(f"error: missing {path}" + (f" ({hint})" if hint else "") + "; " + LAYOUT.format(private=PRIVATE))
    return path


def read_jsonl(path: str) -> list:
    require(path, "run the earlier `prepare.py` step that writes it")
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def counts(rows: list, text_key: str = "input") -> dict:
    tally = Counter((language(r[text_key]), bucket(r[text_key])) for r in rows)
    return {f"{lang}/{size}": n for (lang, size), n in sorted(tally.items())}


def command_data(args) -> None:
    os.umask(0o077)
    history = load_history()
    report = {"history_spoken": len(history)}
    by_source = Counter(r["source"] for r in history)
    report["history_spoken_by_source"] = dict(by_source)

    cases = correction_cases(load_corrections())
    report["correction_records"] = len(load_corrections())
    linked = {c["dictationID"] for c in cases} | {r["dictationID"].upper() for r in load_corrections()}

    # Length filter, then drop everything linked to a correction (its dictation is the yardstick, never training).
    candidates = [r for r in history if MIN_WORDS <= len(r["text"].split()) <= MAX_WORDS]
    report["dropped_length"] = len(history) - len(candidates)
    report["dropped_linked_to_corrections"] = sum(r["id"] in linked for r in candidates)
    candidates = [r for r in candidates if r["id"] not in linked]

    # Exact duplicates (normalized; the earliest stays), then near duplicates (the shortest of a group stays).
    candidates.sort(key=lambda r: r["date"])
    seen, unique = set(), []
    for r in candidates:
        key = normalize(r["text"])
        if key not in seen:
            seen.add(key)
            unique.append(r)
    report["dropped_exact_duplicates"] = len(candidates) - len(unique)
    near = near_duplicates([r["text"] for r in unique], NEAR_DUPLICATE)
    report["dropped_near_duplicates"] = len(near)
    unique = [r for i, r in enumerate(unique) if i not in near]

    # (a) corrections, deduplicated the same way.
    corrections, seen_inputs = [], set()
    for case in sorted(cases, key=lambda c: c["dictationID"]):
        key = normalize(case["input"])
        if key in seen_inputs:
            continue
        seen_inputs.add(key)
        corrections.append(case)
    dup = near_duplicates([c["input"] for c in corrections], NEAR_DUPLICATE)
    corrections = [c for i, c in enumerate(corrections) if i not in dup]

    # Anything close to a correction input or a committed fixture leaves the candidates.
    fixtures = repo_fixture_texts()
    leak_a = near_duplicates([r["text"] for r in unique], LEAK, against=[c["input"] for c in corrections])
    leak_c = near_duplicates([r["text"] for r in unique], LEAK, against=fixtures)
    report["dropped_close_to_corrections"] = len(leak_a)
    report["dropped_close_to_fixtures"] = len(leak_c - leak_a)
    unique = [r for i, r in enumerate(unique) if i not in leak_a | leak_c]

    # (b) real held-out: a stratified sample (language × length) in which each small stratum gets at least
    # REAL_FLOOR cases (at most half of it), the rest proportional; the pool is what stays and is not close to it.
    stratum = lambda r: (language(r["text"]), bucket(r["text"]))
    groups = defaultdict(list)
    for r in stratified_order(unique, stratum):
        groups[stratum(r)].append(r)
    floor = [r for group in groups.values() for r in group[:min(REAL_FLOOR, len(group) // 2)]]
    chosen = {id(r) for r in floor}
    remaining = [r for r in stratified_order(unique, stratum) if id(r) not in chosen]
    fill = max(0, REAL_HELDOUT - len(floor))
    real, rest = floor + remaining[:fill], remaining[fill:]
    leak_b = near_duplicates([r["text"] for r in rest], LEAK, against=[r["text"] for r in real])
    report["dropped_close_to_real_heldout"] = len(leak_b)
    pool = [r for i, r in enumerate(rest) if i not in leak_b]

    write_jsonl(f"{DATA}/sets/corrections.jsonl", [
        fixture(f"corr-{i:04d}", c["input"], bucket(c["input"]), c["mustContain"], c["mustNotContain"]) for i, c in enumerate(corrections)])
    write_jsonl(f"{DATA}/sets/real.jsonl", [fixture(f"real-{i:04d}", r["text"], bucket(r["text"])) for i, r in enumerate(real)])
    # The pool in stratified order, in chunks the teacher labels one process at a time.
    pool_fixtures = [fixture(f"pool-{i:05d}", r["text"], bucket(r["text"])) for i, r in enumerate(pool)]
    for old in glob.glob(f"{DATA}/sets/pool-[0-9][0-9].jsonl"):
        os.remove(old)
    for start in range(0, len(pool_fixtures), args.chunk):
        write_jsonl(f"{DATA}/sets/pool-{start // args.chunk:02d}.jsonl", pool_fixtures[start:start + args.chunk])
    # Private manifest: which dictation went where (IDs only), for the disjointness check.
    write_jsonl(f"{DATA}/sets/manifest.jsonl",
                [{"set": "corrections", "name": f"corr-{i:04d}", "dictationID": c["dictationID"]} for i, c in enumerate(corrections)]
                + [{"set": "real", "name": f"real-{i:04d}", "dictationID": r["id"]} for i, r in enumerate(real)]
                + [{"set": "pool", "name": f"pool-{i:05d}", "dictationID": r["id"]} for i, r in enumerate(pool)])

    report["corrections_cases"] = counts(corrections)
    report["corrections_terms"] = {"mustContain": sum(len(c["mustContain"]) for c in corrections),
                                   "mustNotContain": sum(len(c["mustNotContain"]) for c in corrections),
                                   # The raw transcript itself (what lands when cleanup fails or is rejected).
                                   "raw_input_mustContain_hits": sum(t in c["input"] for c in corrections for t in c["mustContain"]),
                                   "raw_input_violations": sum(t in c["input"] for c in corrections for t in c["mustNotContain"])}
    report["real_heldout"] = counts(real, "text")
    report["pool"] = counts(pool, "text")
    report["pool_total"] = len(pool)
    report["pool_chunks"] = math.ceil(len(pool) / args.chunk)
    with open(f"{DATA}/sets/counts.json", "w") as f:
        json.dump(report, f, indent=1)
    print(json.dumps(report, indent=1))
    selfcheck()


# MARK: Teacher references and training data

def teacher_results(pattern: str) -> dict:
    """fixture name → the teacher's result (from `cleanup-eval run` results.json files)."""
    found = {}
    paths = sorted(glob.glob(pattern))
    if not paths:
        require(pattern, "label first: `cleanup-eval run` with the teacher, --out there")
    for path in paths:
        with open(path) as f:
            for record in json.load(f):
                for result in record["results"]:
                    found[result["fixture"]] = result
    return found


def usable(result: dict | None) -> bool:
    """A teacher text the app would have typed: returned, accepted by the guards (language, lead-in, length drift),
    not cut at max_tokens."""
    return bool(result and result.get("output") and result["guardAccepted"] and not result.get("failure")
                and (result.get("usage") or {}).get("finishReason") != "length")


def command_reference(args) -> None:
    labels = teacher_results(f"{PRIVATE}/teacher/real/results.json")
    real = read_jsonl(f"{DATA}/sets/real.jsonl")
    kept = []
    for item in real:
        result = labels.get(item["name"])
        if usable(result):
            kept.append({**item, "reference": result["output"]})
    write_jsonl(f"{DATA}/sets/realref.jsonl", kept)
    print(json.dumps({"real": len(real), "with_teacher_reference": len(kept), "counts": counts(kept)}, indent=1))


LORA_KEYS = ["self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj", "self_attn.o_proj", "mlp.gate_proj", "mlp.up_proj", "mlp.down_proj"]


def lora_config(name: str, train_size: int, *, lr: float, layers: int, rank: int, epochs: int, batch: int, model: str) -> str:
    iters = math.ceil(epochs * train_size / batch)
    warmup = min(50, iters // 10)
    return f"""model: {model}
train: true
data: {DATA}/sft/{name}
adapter_path: {PRIVATE}/adapters/{name}
fine_tune_type: lora
mask_prompt: true
num_layers: {layers}
batch_size: {batch}
iters: {iters}
learning_rate: {lr}
lr_schedule:
  name: cosine_decay
  warmup: {warmup}
  warmup_init: 1.0e-6
  arguments: [{lr}, {iters - warmup}, 1.0e-6]
grad_checkpoint: true
max_seq_length: 2048
steps_per_report: 25
steps_per_eval: {max(iters // 2, 1)}
val_batches: -1
save_every: {iters}
seed: 0
lora_parameters:
  rank: {rank}
  scale: {2.0 * 16 / rank}
  dropout: 0.05
  keys: [{", ".join(LORA_KEYS)}]
"""


def command_sft(args) -> None:
    os.umask(0o077)
    labels = teacher_results(f"{PRIVATE}/teacher/pool-*/results.json")
    prompts = {(p["fixture"]): p for p in read_jsonl(args.prompts)}
    pool = [item for path in sorted(glob.glob(f"{DATA}/sets/pool-[0-9][0-9].jsonl")) for item in read_jsonl(path)]
    examples, rejected, missing = [], Counter(), 0
    for item in pool:
        result = labels.get(item["name"])
        if result is None:
            missing += 1
            continue
        if not usable(result):
            rejected[(item["language"], item["mode"])] += 1
            continue
        prompt = prompts[item["name"]]
        assert prompt["mode"] == item["mode"] and prompt["prompt"] == "compact"
        examples.append({"name": item["name"], "input": item["input"], "language": item["language"], "mode": item["mode"],
                         "messages": [{"role": "system", "content": prompt["system"]}, {"role": "user", "content": prompt["user"]},
                                      {"role": "assistant", "content": result["output"]}]})
    ordered = stratified_order(examples, lambda e: (e["language"], e["mode"]))
    valid, train = ordered[:args.valid], ordered[args.valid:]
    sizes = [n for n in args.sizes if n <= len(train)]
    report = {"labelled": len(examples) + sum(rejected.values()), "unlabelled": missing, "teacher_rejected": sum(rejected.values()),
              "teacher_rejected_by_stratum": {f"{k[0]}/{k[1]}": v for k, v in sorted(rejected.items())},
              "usable": len(examples), "valid": len(valid), "train_available": len(train), "subsets": {}}
    for n in sizes:
        subset = train[:n]
        name = f"n{n}"
        write_jsonl(f"{DATA}/sft/{name}/train.jsonl", [{"messages": e["messages"]} for e in subset])
        write_jsonl(f"{DATA}/sft/{name}/valid.jsonl", [{"messages": e["messages"]} for e in valid])
        write_jsonl(f"{DATA}/sft/{name}/names.jsonl", [{"name": e["name"]} for e in subset + valid])
        report["subsets"][name] = counts(subset)
        os.makedirs(f"{PRIVATE}/runs", mode=0o700, exist_ok=True)
        with open(f"{PRIVATE}/runs/{name}.yaml", "w") as f:
            f.write(lora_config(name, n, lr=args.lr, layers=args.layers, rank=args.rank, epochs=args.epochs, batch=args.batch, model=args.model))
    report["valid_counts"] = counts(valid)
    with open(f"{DATA}/sft/counts.json", "w") as f:
        json.dump(report, f, indent=1)
    print(json.dumps(report, indent=1))
    selfcheck()


# MARK: Checks

def selfcheck() -> None:
    """Eval sets (a) corrections, (b) real held-out, (c) the committed fixtures and the training data share no
    dictation, no normalized text and no near-duplicate (word-bigram Jaccard ≥ LEAK)."""
    sets = f"{DATA}/sets"
    corrections = read_jsonl(f"{sets}/corrections.jsonl")
    real = read_jsonl(f"{sets}/real.jsonl")
    pool = [item for path in sorted(glob.glob(f"{sets}/pool-[0-9][0-9].jsonl")) for item in read_jsonl(path)]
    manifest = read_jsonl(f"{sets}/manifest.jsonl")
    ids = defaultdict(set)
    for row in manifest:
        ids[row["set"]].add(row["dictationID"])
    assert not ids["pool"] & ids["corrections"], "a corrected dictation is in the pool"
    assert not ids["pool"] & ids["real"], "a held-out dictation is in the pool"
    assert not ids["real"] & ids["corrections"], "a corrected dictation is in the held-out set"
    train_inputs = [p["input"] for p in pool]
    # Training subsets are drawn from the pool only; when they exist, check them by name too.
    pool_names = {p["name"] for p in pool}
    for path in glob.glob(f"{DATA}/sft/*/names.jsonl"):
        assert all(row["name"] in pool_names for row in read_jsonl(path)), f"{path} holds a non-pool example"
    held = [c["input"] for c in corrections] + [r["input"] for r in real] + repo_fixture_texts()
    assert not {normalize(t) for t in train_inputs} & {normalize(t) for t in held}, "an eval text is in the pool"
    leaks = near_duplicates(train_inputs, LEAK, against=held)
    assert not leaks, f"{len(leaks)} pool texts are near duplicates of eval texts"
    print(f"selfcheck ok: pool {len(pool)} disjoint from corrections {len(corrections)}, real {len(real)}, fixtures")


def command_test(args) -> None:
    assert normalize("Hallo, Welt!  Wie geht's?") == "hallo welt wie geht's"
    assert jaccard(shingles("we ship on friday"), shingles("We ship on Friday.")) == 1.0
    assert language("ich glaube wir sollten das heute noch machen") == "de"
    assert language("I think we should ship it on Friday") == "en"
    assert language("ich glaube we should das heute noch ship and it is fine") == "mixed"
    assert bucket(" ".join(["w"] * 25)) == "line" and bucket(" ".join(["w"] * 26)) == "take"
    assert term("  Legato, ") == "Legato" and term(",") is None and term("a b c d e") is None
    records = [
        {"dictationID": "x", "date": 1, "rawText": "we use legato for dictation every day", "afterText": "we use Legato for dictation",
         "replacement": "Legato", "removed": "legato", "source": "mac"},
        {"dictationID": "x", "date": 2, "rawText": "we use legato for dictation every day", "afterText": "we use Legato for dictation",
         "replacement": "", "removed": "every day", "source": "mac"},
    ]
    [case] = correction_cases(records)
    assert case["mustContain"] == ["Legato"] and case["mustNotContain"] == ["legato", "every day"]
    # A removed word that still stands in the final text is no must-not term.
    [case] = correction_cases([{**records[0], "afterText": "we use Legato, legato for dictation"}])
    assert case["mustNotContain"] == []
    items = [{"text": f"{lang} {i}", "k": lang} for lang, n in (("a", 60), ("b", 30), ("c", 10)) for i in range(n)]
    ordered = stratified_order(items, lambda it: it["k"])
    assert Counter(it["k"] for it in ordered[:10]) == Counter({"a": 6, "b": 3, "c": 1})
    assert ordered[:10] == stratified_order(items, lambda it: it["k"])[:10]
    texts = ["we ship on friday morning", "We ship on Friday morning!", "something else entirely here"]
    assert near_duplicates(texts, NEAR_DUPLICATE) == {1} or near_duplicates(texts, NEAR_DUPLICATE) == {0}
    assert near_duplicates(["we ship on friday morning"], LEAK, against=["we ship on friday morning too"]) == {0}
    assert near_duplicates(["completely different words"], LEAK, against=["we ship on friday"]) == set()
    print("tests ok")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    data = sub.add_parser("data")
    data.add_argument("--chunk", type=int, default=400)
    sub.add_parser("reference")
    sft = sub.add_parser("sft")
    sft.add_argument("--prompts", default=f"{DATA}/sets/pool-prompts-compact.jsonl")
    sft.add_argument("--sizes", type=int, nargs="+", default=[500, 1000, 2000, 3000])
    sft.add_argument("--valid", type=int, default=150)
    sft.add_argument("--lr", type=float, default=1e-4)
    sft.add_argument("--layers", type=int, default=16)
    sft.add_argument("--rank", type=int, default=16)
    sft.add_argument("--epochs", type=int, default=2)
    sft.add_argument("--batch", type=int, default=2)
    sft.add_argument("--model", default="mlx-community/gemma-4-e2b-it-4bit")
    sub.add_parser("selfcheck")
    sub.add_parser("test")
    args = parser.parse_args()
    {"data": command_data, "reference": command_reference, "sft": command_sft,
     "selfcheck": lambda _: selfcheck(), "test": command_test}[args.command](args)


if __name__ == "__main__":
    main()

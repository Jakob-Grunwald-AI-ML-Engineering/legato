# On-device dictation cleanup (#228): measured results

**Verdict for this Mac:** Apple's on-device model is wired end to end and guarded. On the M1 Pro it is too slow and too weak to replace Claude: most lines take longer than the app waits, every take timed out, and its term recall was a quarter of Haiku's. It keeps the language: in 77 returned texts the model translated once, English into German, and the guard caught it. It never wrote a lead-in. It stays an opt-in engine whose failures land the raw transcript with a notice. Claude Haiku stays the default.

## Environment

| | |
|---|---|
| Machine | MacBook Pro M1 Pro, 32 GB, macOS 26.6.2 (25G83), Apple Intelligence on, in normal use (browser, other sessions; 1-min load 1.2–5.1 during the runs) |
| Toolchain | Xcode 27.2 (27B52), Swift 6.4.2, macOS 27.2 SDK (`.xcode-version` pins 26.6, which is not installed) |
| Eval | `scripts/dev/cleanup-eval` (`cleanup-eval run`, `cleanup-eval prompt-size`), the app's real cleaners: `SentenceCleanupClient` (Haiku 5.5, Sonnet 5.5, live API) and `OnDeviceSentenceCleaner` over `SystemOnDeviceModel` |
| Fixtures | 48 with must/must-not terms and a reference (`Fixtures/dev` 32, `Fixtures/heldout` 16: German, English and mixed, short and long) in line and take mode, plus #316's 30 staged-send samples (`samples.json`) = 126 calls per engine |
| Order | Haiku first (the baseline), then Sonnet, then on-device; each engine in its own process, so its first call is cold |
| Date | 2026-11-28 |

Every call ran back to back without the app's line deadline. The take deadline lives inside the cleaner (`DictationTakeLimits.timeout` − 0.3 s), so on-device takes stop there, as they do in the app. "Over timeout" counts calls that took longer than the app waits: 6 s for a line or send, the take limit for a take. "Language kept" and "lead-ins" judge the model's own text with the app's guard predicates (`DictationCleanupGuard.drift`: at least five words and at least 90 % recognizer confidence on both sides). Every other quality column scores the text that would land, which is the raw input when the guard rejects. WER is word edit distance to the reference over reference words; "cased" counts case.

## Results

| engine | mode | split | n | pass | must-contain | must-not violations | guard rejected | failed | language kept | lead-ins | WER | cased WER | p50 ms | p95 ms | cold ms | over timeout |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| haiku | line | dev | 32 | 10 | 72.9% | 35 | 0 | 0 | 100% | 0 | 6.8% | 7.3% | 1669 | 2696 | 2165 | 0 |
| haiku | take | dev | 32 | 18 | 85.5% | 17 | 0 | 0 | 100% | 0 | 3.6% | 4.0% | 875 | 1883 | – | 0 |
| haiku | line | heldout | 16 | 7 | 82.9% | 15 | 0 | 0 | 100% | 0 | 3.3% | 3.5% | 1611 | 3333 | – | 0 |
| haiku | take | heldout | 16 | 10 | 91.5% | 8 | 0 | 0 | 100% | 0 | 1.9% | 2.2% | 935 | 2191 | – | 0 |
| haiku | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 1545 | 2242 | – | 0 |
| sonnet | line | dev | 32 | 20 | 83.1% | 21 | 0 | 0 | 100% | 0 | 3.2% | 3.4% | 2106 | 3304 | 3970 | 0 |
| sonnet | take | dev | 32 | 24 | 88.6% | 14 | 0 | 0 | 100% | 0 | 2.2% | 2.3% | 1274 | 2261 | – | 0 |
| sonnet | line | heldout | 16 | 11 | 93.9% | 7 | 0 | 0 | 100% | 0 | 1.4% | 1.6% | 2179 | 3572 | – | 0 |
| sonnet | take | heldout | 16 | 12 | 95.1% | 3 | 0 | 0 | 100% | 0 | 0.9% | 0.9% | 1060 | 2608 | – | 0 |
| sonnet | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 1959 | 3761 | – | 0 |
| on-device | line | dev | 32 | 0 | 21.7% | 78 | 1 | 1 | 96.8% | 0 | 9.5% | 21.9% | 11742 | 37113 | 21716 | 29 |
| on-device | take | dev | 32 | 0 | 3.0% | 106 | 0 | 31 | 100% (1 returned) | 0 | 10.1% | 30.8% | 3944 | 6078 | – | 2 |
| on-device | line | heldout | 16 | 5 | 40.2% | 36 | 0 | 0 | 100% | 0 | 3.9% | 16.4% | 18071 | 32651 | – | 16 |
| on-device | take | heldout | 16 | 0 | 1.2% | 54 | 0 | 16 | – | 0 | 5.4% | 31.7% | 3933 | 7991 | – | 1 |
| on-device | send | send | 30 | 30 | – | 0 | 0 | 0 | 100% | 0 | – | – | 11979 | 30464 | – | 30 |

Send samples carry no must-contain terms or reference, so for them "pass" only means no failure and no rejection.

**On-device failures.** Takes: 47 of 48 stopped at the app's take deadline (`timed_out`; the measured latency sits at the deadline, so cancellation is honoured). One German line (`de-short-09`, "chat gpt … whats app") failed in 7 ms with the framework's `unsupportedLanguageOrLocale`.

**Re-judged with the final guards.** All 378 saved outputs were re-judged with the final `drift` guard (`cleanupEvalOutputsPassTheGuard`). Haiku had 126 of 126 accepted, Sonnet 126 of 126 and on-device 77 of 78 returned texts. The language and lead-in checks therefore reject nothing Claude writes. Every fixture's reference also passes them (`everyReferencePassesTheDriftCheck`).

### By speaker language (all modes and splits)

| engine | language | calls | pass | must-contain | language kept | lead-ins | guard rejected | failed |
|---|---|---|---|---|---|---|---|---|
| haiku | de | 50 | 29 | 79.4% | 100% | 0 | 0 | 0 |
| haiku | en | 59 | 35 | 81.6% | 100% | 0 | 0 | 0 |
| haiku | mixed | 16 | 10 | 89.0% | 100% | 0 | 0 | 0 |
| sonnet | de | 50 | 34 | 81.7% | 100% | 0 | 0 | 0 |
| sonnet | en | 59 | 50 | 94.4% | 100% | 0 | 0 | 0 |
| sonnet | mixed | 16 | 12 | 93.9% | 100% | 0 | 0 | 0 |
| on-device | de | 50 | 12 | 21.6% | 100% (29 returned) | 0 | 0 | 21 |
| on-device | en | 59 | 20 | 10.7% | 97.4% | 0 | 1 | 20 |
| on-device | mixed | 16 | 2 | 8.5% | 100% | 0 | 0 | 7 |

(One send sample has no language; it passed on every engine.)

## The German result

The keyboard spike saw German come back as English behind "Sure, here is the cleaned text:" when it used a short free-text instruction. The app's on-device path now does three things:

1. It reads the shared cleanup prompt with explicit final rules appended (`OnDeviceSentenceCleaner.outputRules`): keep the language of `text`, never translate, return the text alone.
2. It uses guided generation into a single `text` field (`CleanedText`), which leaves no room for a lead-in.
3. It checks the reply for drift (`DictationCleanupGuard.drift`, the guard's own predicates). A changed language or a lead-in fails as `OnDeviceCleanupError.drifted`, so the raw transcript lands at once with a notice and is not retried. The callers' guards then run as for every engine.

Measured over 29 returned German texts, the model kept German every time and wrote no lead-in. It translated once in the other direction: the English fixture `en-long-03-london-trip` came back in German ("Wir kommen in London um sieben viertel fünf am Samstagmorgen …"), and the guard rejected it. Keeping the language is not the same as cleaning, though. German short lines mostly came back nearly verbatim: lowercase, numbers left spoken, and in one live call "ähm also" became the wrong word "auch". That is why on-device term recall stays at 22 % (de), 11 % (en) and 9 % (mixed).

## Prompt size against the context window

`cleanup-eval prompt-size` counted with the model's own tokenizer (OS 26.4+). These figures cover the instructions with the on-device final rules, the prompt and the guided-generation schema; the reply is reserved on top. The context window is **4096** tokens.

| request | bare | fullest rolling context + personalization |
|---|---|---|
| line | 1631 | 2071 (two previous lines, 600 field characters, 40 terms, 3 examples) |
| send (staged send, Magic) | 2006 | 2446 |
| take | 1411 | 2038 (five recent takes, 600 field characters, 40 terms, 3 examples) |

A sweep over German takes of growing length, with the fullest context and the app's own fitting:

| Take length | Outcome | Prompt + reply (of 4096) |
|---|---|---|
| ≤ 1500 characters | fits on the estimate | 3181 + 878 |
| 2000–2500 characters | fits once counted | 2509 + 1379 |
| 3000 characters | fits only after the rolling context is dropped | 2239 + 1628 |
| ≥ 3500 characters | does not fit (`contextTooLarge`): the raw transcript lands with a notice | – |

The three-bytes-per-token estimate overstates by about 35 % (2848 estimated against about 2100 counted at 500 characters), which is why only prompts near the limit are counted. In the eval no request needed the rolling context dropped. Line prompts reached 2756 tokens at most (estimated); take prompts reached 2157.

## Latency notes

- **Cold first call:** 21.7 s on-device, against 2.2 s for Haiku and 4.0 s for Sonnet.
- **Back-to-back calls:** the eval's warm p50 is 11.7–18.1 s per line, and every take stops at its deadline. A diagnostic probe measured the share of prewarming: with 1420-token instructions, a short German line took 14.7 s in a fresh session, 7.4 s in a prewarmed one, and 15.0 s when the next session was prewarmed alongside the request. The model runs one prefill at a time. `SystemOnDeviceModel` now prepares the next session only after a request ends. The cost of the instructions alone shows in the same probe: a 25-token instruction took 3.9 s.
- **Spaced calls:** the opt-in live router test (`onDeviceCleansGermanAndEnglishThroughTheRouter`, headless) measured 9.8 s for a cold German line, then 2.5 s for a prewarmed English line that followed. Dictation with pauses between lines should therefore see some lines near 2.5 s. That is an estimate from one sample, not a measured p50.
- **App timeouts:** a line waits 6 s and a short take 4 s, so on this Mac nearly every on-device line and take lands raw with the "took too long" notice.

## Evidence by surface

| Surface | What ran | Result |
|---|---|---|
| Headless (Mac) | Eval: 126 calls per engine; `prompt-size`; the opt-in live router test | The numbers above. The router, set to on-device, cleaned a German and an English line through Apple's model with identity, language and guard intact and no notice. |
| Simulator | `legato-e2e`, iOS 26.5 runtime, headless. The eval built for `arm64-apple-ios26.0-simulator`, run with `simctl spawn` | Foundation Models is **available** in the simulator; token counting matches the Mac. Five heldout lines went through `OnDeviceSentenceCleaner`: all returned, guard-accepted and in their own language. p50 27.3 s, p95 76.5 s, cold 10.9 s. The simulator is backed by the host, so this is not phone evidence. |
| Mac app (signed Debug, `derived/mac`) | Built and signed. One Magic run in a second, isolated instance before live testing on the real Mac was withdrawn | Magic on-device hit its 3.7 s deadline, and the "On-device cleanup took too long; this text was typed as heard." notice was posted. The instance was terminated by its PID; the installed app and the user's defaults were untouched. No further Mac UI testing. |
| VM | not run | The Mac Settings picker and the unavailable reason are **untested** in the UI. |
| iPhone | not run (the phone was disconnected) | Untested; see the keyboard section for the spike's device numbers. |

## Keyboard extension

The spike on the iPhone 17 (iOS 26.6.1) is in [keyboard-local-model.md](keyboard-local-model.md). **Verdict: go.** The keyboard extension can call Foundation Models itself because the model runs out of process. Measured `phys_footprint` was about 9 MiB at rest and about 14 MiB at peak, against a measured 177 MiB extension limit. Latency was 9.5 s for the first request in a cold process and 1.3–4.2 s warm: 4.2 s for the first prewarmed request, then 1.3–2.4 s. The spike used a short instruction and saw the German-to-English and lead-in failure described above. The app's path now guards against it. The shipping keyboard still does not link `LegatoOnDevice`: the iPhone app process cleans, and the keyboard reaches it over the App Group.

## MLX follow-up: recommendation

An MLX arm was **not run**. It would not fit the roughly 30-minute budget next to a full on-device eval pass of about 35 minutes. Here is what the numbers suggest:

- The bottleneck on the M1 Pro is prefill of a 1.4–2.4 k-token prompt plus Apple's model's own speed. Even a 25-token instruction took 3.9 s.
- An estimate, not measured here: Qwen3-1.7B 4-bit on MLX on an M1 Pro should prefill at roughly 500–1000 tokens/s and decode at roughly 40–60 tokens/s, so about 2–5 s for a short line with the shared prompt. The repo's earlier native Core ML measurement of Qwen3-1.7B on this Mac took 6.7–7.2 s per short input and passed 3 of 3 references (`backup/main-before-slimming-2026-10-30`).
- **Recommendation: try two cheap experiments with this eval first, before an MLX follow-up.** (a) A compact on-device prompt of a few hundred tokens instead of the shared 1.4 k prompt. (b) Unguided generation for lines, now that the drift check catches lead-ins and translations: in the probe, the free-text reply cased and punctuated where the guided one echoed. If neither brings Apple's model under the 6 s line timeout with useful recall, a time-boxed MLX eval arm is worth doing, outside the root package, as the plan allows. Shipping MLX would still need its own CI-budget plan.

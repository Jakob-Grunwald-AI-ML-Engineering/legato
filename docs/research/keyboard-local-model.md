# Keyboard extension → Apple's on-device model (#228 task 6)

**Verdict: go.** The keyboard extension can call Foundation Models (`SystemLanguageModel.default`, `LanguageModelSession`) itself. The model runs out of process, so the extension pays about **+2–4 MiB** of `phys_footprint` for availability, session, prewarm and five generations, against a measured **177 MiB** extension limit. Latency, not memory, sets the budget: **9.5 s** for the first request in a fresh process without prewarm and **1.3–2.4 s** warm.

## Environment

| | |
|---|---|
| Device | iPhone 17 (iPhone18,3), iOS 26.6.1 (23G83), Apple Intelligence on |
| Build | Xcode 27.2 (27B52), iPhoneOS 27.2 SDK, deployment target iOS 26.0, Debug, `APPLICATION_EXTENSION_API_ONLY=YES` |
| Spike | [`spikes/keyboard-local-model/`](../../spikes/keyboard-local-model/README.md): standalone host `de.gruenwald.legato.fmspike` + keyboard extension, no App Group |
| Date | 2026-11-28 |

## Method

The keyboard has no typing keys, only buttons that run a probe inside the extension process. A 5 ms background sampler reads `task_vm_info.phys_footprint` (the jetsam-accounted figure), the lifetime `ledger_phys_footprint_peak` and `os_proc_available_memory()`. The implied limit is footprint + available. Each probe step inserts one JSON line into the host app's field through `textDocumentProxy`, so lines survive a later crash and need neither Full Access nor an App Group. The host mirrors the field to its Documents folder, which was copied off with `devicectl`.

Requests: a fresh `LanguageModelSession` per request (stateless cleanup), greedy sampling, ≤ 120 response tokens, a two-sentence cleanup instruction, alternating a German line (`ähm also ich wollte nur kurz sagen dass das treffen morgen um drei uhr stattfindet …`) and an English line (`so um i think we should move the deploy to friday because uh …`). **Cold 1** = one request without prewarm. **Run 5** = create + `prewarm()`, 2 s settle, then five requests (the first on the prewarmed session). Taps came from the device-measure harness (synthesised touches on the phone); the keyboard was picked from the globe menu.

## Measured (device, keyboard extension, one process, pid 57967)

| Step | Latency | Footprint after | Peak in window (5 ms sampling) | Available min | Confidence |
|---|---|---|---|---|---|
| At rest, keyboard shown (17 s old) | — | 9.2 MiB | 10.0 MiB | 167.0 MiB | high |
| `availability` + `supportsLocale` | 2 ms | 11.5 MiB | 11.5 MiB | 165.5 MiB | high |
| Cold 1, DE, no prewarm, first in process | **9471 ms** | 13.5 MiB | 13.6 MiB | 163.4 MiB | high (n = 1) |
| Session + `prewarm()` call (+2 s settle) | 64 ms call | 13.6 MiB | 13.8 MiB | 163.2 MiB | high |
| Run 5 #0, DE, prewarmed session | 4237 ms | 13.6 MiB | 14.0 MiB | 163.0 MiB | high (n = 1) |
| Run 5 #1, EN | 1255 ms | 13.6 MiB | 14.0 MiB | 163.0 MiB | high |
| Run 5 #2, DE | 2354 ms | 13.7 MiB | 13.7 MiB | 163.3 MiB | high |
| Run 5 #3, EN | 1339 ms | 13.7 MiB | 13.9 MiB | 163.1 MiB | high |
| Run 5 #4, DE | 2368 ms | 13.7 MiB | 13.7 MiB | 163.3 MiB | high |
| 3 s after the run | — | 13.6 MiB | 13.7 MiB | 163.3 MiB | high |

- **Limit:** footprint + `os_proc_available_memory()` = **177 MiB** in every sample. `limit_bytes_remaining` agrees with `os_proc_available_memory()`. This is the extension's jetsam limit on this device and OS (measured, not inferred). The ~140–155 MiB "idle headroom" cited in #228 is consistent with a ~22–37 MiB resting Legato keyboard under this limit; Legato's own keyboard footprint was not measured here.
- **Model memory cost in the extension:** lifetime peak rose from 10.5 MiB to 14.0 MiB across all FM work, i.e. **≈ +3.5 MiB**, most of it framework load and the first session. Warm requests add no measurable growth (≤ 0.4 MiB window spikes).
- **Survival:** the same pid answered all six requests and the settle step. No jetsam, no keyboard reload.
- **Availability inside the extension:** `available`; `supportsLocale(de_DE)` and `(en_US)` both true. No entitlement, sandbox or XPC error was raised. The extension compiled with `APPLICATION_EXTENSION_API_ONLY=YES`; the SDK marks no FoundationModels API as extension-unavailable.
- **Full Access:** `hasFullAccess` reported **true** in this run although the spike never toggled *Allow Full Access*. See *Not measured*.

## Quality observation (not the question, but decisive for product use)

With this short instruction the model answered every German line in English with a chatty preface: `Sure, here is the cleaned text:\n\nAlso, I wanted to just say that the meeting tomorrow at 3 PM is happening and please bring the documents with you.` The English line came back clean (`We should move the deployment to Friday because the tests are still flaky on main.`). Legato's cleanup prompt would need explicit language-keeping instructions or guided generation before this path can ship; that is prompt work, not a capability blocker.

## What it means for Legato

- **Direct call from the keyboard is viable.** Memory cost is ~2 % of the 177 MiB limit, so it fits next to the existing keyboard without touching the headroom budget that dictation needs. No App Group round-trip, no containing app in the background, no URL-scheme bounce.
- **Via the containing app over the App Group** still makes sense only if the app is already running the take (e.g. background recording) and cleanup belongs to that pipeline. For keyboard-side cleanup or suggestions, the round-trip buys nothing on memory and adds wake-up latency and failure modes.
- **Latency shapes the UX:** call `prewarm()` when the keyboard appears or dictation starts; expect ~1.3 s (EN) to ~2.4 s (DE) per short line warm, and up to ~10 s for the first request in a cold keyboard process. Keep the raw transcript inserted first and treat cleanup as a replaceable follow-up with a timeout.
- Availability can change (Apple Intelligence off, model not ready); the keyboard must read `availability` every time and fall back silently.

## Not measured / open

- **Full Access off:** not yet separated, because `hasFullAccess` reported true without the toggle; the Settings state was not read back. The phone became `unavailable` to CoreDevice at ~09:21 (error 4016) while the Mac also lost internet, and had not reconnected by 09:40.
- **In-app baseline** (same probe in the host app): run on device (harness step passed) but not retrieved for the same reason; it still sits in the host's `Documents/field.txt` until the spike is uninstalled.
- Energy, thermal, and output quality beyond the two fixture lines; longer inputs near the 4096-token context; behaviour under memory pressure from a real Legato keyboard (STT plus model). Latency numbers are single samples per row.

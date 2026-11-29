# Keyboard → Foundation Models spike (#228 task 6)

Question: can the iOS keyboard extension call Apple's on-device model (`SystemLanguageModel.default`, `LanguageModelSession`) itself, and what does it cost in extension memory? Findings: [docs/research/keyboard-local-model.md](../../docs/research/keyboard-local-model.md). Raw numbers: `results/*.json`.

Standalone and isolated: its own host app `de.gruenwald.legato.fmspike` with keyboard `de.gruenwald.legato.fmspike.keyboard` ("FM Spike Keyboard"), no App Group, no root package dependency. The installed Legato app is untouched.

## Pieces

- `Shared/Probe.swift` samples `phys_footprint`, `ledger_phys_footprint_peak` and `os_proc_available_memory()` every 5 ms, and runs the probe: availability → optional prewarm (2 s settle) → N requests (fresh session each, greedy, ≤120 tokens; alternating a German and an English dictation line) → 3 s settle. Each step emits one JSON line.
- `Keyboard/` has no typing keys: **Idle** reports the footprint at rest, **Cold 1** runs one request without prewarm, **Run 5** runs prewarm plus five requests. Lines are inserted into the host field as `KFM {…}`, so they survive even if a later step is jetsammed, and need no Full Access or App Group.
- `Host/` holds the field (prefers the spike keyboard when enabled), an **In-app run 5** baseline (`HFM {…}` lines), and mirrors the field to `Documents/field.txt`.

## Rebuild and run

```bash
scripts/spike.sh build       # xcodegen + signed Debug build in the GUI launchd domain (team XWSGN23W75)
scripts/spike.sh install     # to the paired iPhone
# Settings → General → Keyboard → Keyboards → Add New Keyboard → FM Keyboard Spike (+ Allow Full Access as needed)
# Open "FM Keyboard Spike", tap the field, long-press the globe and pick FM Spike Keyboard, tap the buttons.
scripts/spike.sh pull <name> # Documents/field.txt → results/raw-<name>.txt (gitignored)
scripts/spike.sh uninstall   # removes app and keyboard
```

The build copies the sources to `~/Library/Caches/legato/derived/spike-keyboard-fm/src` and builds there (`…/spike-keyboard-fm` is the only build output; delete it to prune). A launchd build agent reading `~/Documents` blocks on a TCC prompt, hence the copy. On-device driving used the device-measure harness (`~/.cache/device-measure`).

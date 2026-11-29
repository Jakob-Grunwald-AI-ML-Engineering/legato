# Local build caches

Legato keeps the latest build output of each build target and nothing else. Under `${LEGATO_CACHE_DIR:-~/Library/Caches/legato}`:

| Path | Used by |
| --- | --- |
| `derived/gate` | `scripts/ci/test.sh` (iOS and macOS app builds) |
| `derived/mac` | `scripts/ci/release.sh mac-build\|mac-release`, `scripts/device/ctl.sh --target mac build` |
| `derived/ios-sim` | `scripts/e2e/ios-sim.sh` (including `release-check`), `ctl.sh --target sim build` |
| `derived/ios-device` | `ctl.sh build` for the phone, and the XCTest runner of `scripts/device/native-control.sh` |
| `SourcePackages` | the single SwiftPM clone set, shared by all of the above |

Every checkout and worktree uses the same directories, so a build overwrites the previous one in place and Xcode rebuilds incrementally from it. Debug and Release share a target directory: Xcode separates configurations inside `Build/Products` and `Build/Intermediates.noindex`. `native-control.sh` reuses `ios-device` because it builds the same project for the same device SDK; a separate tree would only duplicate gigabytes. `LEGATO_E2E_DERIVED` (ios-sim) and `LEGATO_NATIVE_BUILD` (native-control) override the directory; overrides are never pruned.

## Locking

Builds of one target serialize on that directory's lock, and every build also holds the `SourcePackages` lock. Both are a macOS `lockf` descriptor lock on a persistent sibling `.guard` file, plus a `.lock` owner directory for older scripts. A waiting build blocks up to `LEGATO_LOCK_WAIT` seconds (default 3600). Dead owners are recovered under the same OS lock. Never remove `.guard` files while builds may be running. CI builds use unique disposable directories under `RUNNER_TEMP` and never touch this cache.

## Pruning

`scripts/dev/prune-build-caches.sh` previews cleanup. Pass `--delete` to remove old `build-derived/`, `e2e-derived/`, `device-derived/` and extra entries under `derived/`, stale `$TMPDIR/legato-*` and dead `legato-e2e.*` work dirs, and Xcode's `~/Library/Developer/Xcode/DerivedData/Legato*`. It skips locked paths, paths modified within `LEGATO_PRUNE_GRACE_SECONDS` (default 3600) and symlinks. It keeps the fixed build directories, `SourcePackages`, the `legato-xcodegen-*` tool cache, `~/Library/Caches/LegatoTests` (downloaded models), agent scratchpads, installed apps and the shared spike cache below. Run it at session start and wrap-up. The laptop's nightly disk sweep also calls this script.

For simulators, the project pruner selects shut-down devices whose names start with `legato`, regardless of case, including `Legato … UAT`. This rule has no age or size threshold. The project pruner keeps `legato-e2e` (which `ios-sim.sh` reuses), the device in `LEGATO_E2E_UDID`, and booted devices. Set `LEGATO_PRUNE_SIMULATORS=0` to skip this project's simulator pruning. The nightly sweep also has a separate name-independent rule for large, idle, shut-down simulators, with a 48-hour idle threshold. Stop test-owned simulators after UAT so the sweeps can reclaim them. For Mac guests, see the [VM runbook](../device/mac-vm.md#storage-and-pins).

`scripts/dev/prune-build-caches.sh --report` prints the sizes of fixed directories, prunable items, matching simulators and the shared spike cache without deleting anything. Simulator rows marked `KEEP` are excluded from the prunable total.

## Spike cache

`spikes/ane-cleanup` keeps its ANEMLL source, build output and model weights (tens of GB) in `<cache>/spikes/ane-cleanup/{cache,models}`, shared by every worktree. `scripts/setup.sh --prepare` (and `stage-model.sh --download`) runs `scripts/cache-link.sh`, which symlinks the spike's `.cache` and `models` to it and migrates an existing real directory instead of overwriting it. A fresh worktree therefore reuses the download. The pruner reports this directory and never deletes it; to reclaim the space, `rm -rf ~/Library/Caches/legato/spikes/ane-cleanup` (the next `setup.sh --prepare` downloads again).

## Runtime state

`<cache>/debug-bridge` is the Mac app's debug bridge root (`scripts/device/ctl.sh --target mac`; `~/Library/Caches/Legato` is the same directory on a case-insensitive disk), not build output; the pruner leaves it and any other unknown entry in `<cache>` alone. The simulator `legato-e2e` (4–6 GB once used) is reused by every `ios-sim.sh` run; `--report` shows its size, and `LEGATO_E2E_ERASE=1 scripts/e2e/ios-sim.sh` erases it after a run.

## Tests

`scripts/e2e/tests/build-cache-test.sh` drives the pruner on private fixtures and the real `mac-build`, gate and simulator entry points with fake Xcode tools. `cache-lock-race-test.sh` covers lock interleavings; `cleanup-test.sh` covers simulator work-directory signal cleanup. `scripts/dev/tests/prune-sims-test.sh` covers simulator pruning (stubbed `xcrun`) and the spike cache link. Fixture tests that run `--delete` against the real PATH should export `LEGATO_PRUNE_SIMULATORS=0`.

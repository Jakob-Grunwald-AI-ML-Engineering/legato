# Native macOS VM testing

Use an isolated Apple Silicon macOS guest for Mac field/input acceptance when the host desktop is unavailable. The recovered working runner is Tart 2.41.1, which uses Apple's Virtualization framework. Run headlessly, with host audio and clipboard sharing disabled; send screenshots and input through the guest's own VNC endpoint or SSH session.

## Current readiness and provenance

On 2026-11-17 the same guest (macOS 26.6.2, 25G83) was brought to readiness and measured (`docs/field-editing.md`, "Measured host behaviour (Mac VM)"): `axTrusted: true`, `hotkeysEnabled: true`, native input idle with the offline-fixture app copy `~/legato-uat/ceb/Legato.app` (source ceb5070, ad-hoc signed as before; record in `incoming/Legato-ceb5070-adhoc.provenance.json`), launched once with `-LegatoDisableHotkeys NO`. The earlier `hotkeysEnabled: false` was a missing Input Monitoring grant (`CGPreflightListenEventAccess`); the old Accessibility row also no longer matched the rebuilt binary. Repair, all in guest Settings over guest VNC: remove the stale Accessibility row (it asks for the publisher's `admin` password), add the current `Legato.app` to both Accessibility and Input Monitoring (+, file picker, Later at the quit prompt), then quit and launch the app once. Every new ad-hoc build needs both rows again. The VM was stopped afterwards with disk and controls intact.
- The guest has no compiler (`xcode-select` empty) and a host-only network. Build tools on the host (`swiftc`) and pipe them in: `control/ssh 'cat > ~/legato-uat/probe/x' < x`; a file rewritten in place on the `incoming` share can look empty to the guest. Edge was copied from the host's `/Applications` as a tar (`incoming/edge-stage`; the share breaks symlinked frameworks), unpacked to `~/legato-uat/edge` and started with `--user-data-dir`. Safari and TextEdit are in the image. Test pages: `artifacts/mac-probe-2026-11-17/page-{ta,ce,ul,cm}.html`, copied to `~/legato-uat/pages`.
- Open one with `open -a <app> /path/page.html` over SSH (a query or hash is dropped; Edge's AppleScript times out). `vnc type` drops repeated and capital characters and `key super-l` types an `l`: click, do not type paths. SSH-run tools can read Accessibility (the `sshd-keygen-wrapper` row), so `scripts/device/mac-ax-probe.swift` runs from SSH. `control/ctl` still targets `apps/Legato.app`; the ceb5070 copy needs its own bridge root. The app's edit journal rotates at 2 MB; read it from its start when the line count shrank.

On 2026-11-16, the prior working Tart VM and its controls were absent from their old cache/tmp locations. After approved, specifically listed test-data cleanup, the pinned VM was recreated under the durable root and booted as macOS 26.6.2 (25G83), `VirtualMac2,1`. Guest SSH and VNC worked. The final app readiness snapshot had Accessibility trusted and offline fixtures enabled, but the actual native observer reported `hotkeysEnabled: false`; its input lease was idle with zero held/captured/replayed events or failures. Repairs stopped at the user's instruction, the guest test app and Settings were closed, and the VM was stopped with its disk and controls preserved. Native typing/cursor acceptance had not passed then (observer repaired 2026-11-17 below; acceptance itself is still to run). Private evidence is under the durable root's `artifacts`, particularly `mac-uat-access.md`, `guest-readiness.json` and `guest-signature-changes.json`. The separate UTM `macOS.utm` entry remains an empty, uninstalled guest.

The 2026-11-13 guest ran macOS 26.6.2 with four CPUs and 6 GiB RAM, SSH and guest-only VNC. It supported native TextEdit acceptance. Its former paths were `~/Library/Caches/legato-vm-tart`, `/tmp/legato-tart-2.41.1` and `/tmp/legato-vm-control`; do not rely on them for reuse. The build-cache pruner can remove stale `legato-*` temporary directories.

The final staged source candidate was `incoming/Legato-af26fef.app`, preserving bundle ID `de.gruenwald.legato.mac` and the original Apple Development signature; its source/build/signature record is adjacent in `incoming`. Its plist, launcher and debug dylib require macOS 26.0. Strict signature and hash checks passed inside the guest, but its development provisioning profile excluded the VM. A separately authorized guest-only ad-hoc copy launched after the recorded signing adjustments below. Signature/build evidence is distinct from acceptance. For each new candidate, record the source revision, build command, signing identity and hashes alongside the app; never reuse an earlier copy merely because its filename matches.

## Storage and pins

Use dedicated storage such as `~/Library/Application Support/LegatoTestVM`, or an explicitly selected external volume. Keep the runner, VM state, host-key file, controls and working files together. At the default path, the laptop's nightly disk sweep removes a stopped guest after 48 hours without writes. It also clears the contents of idle `incoming/` and `artifacts/` folders after 48 hours without writes while no test guest is running. Use the pinned steps below to recreate a swept guest, and reapply the guest permissions when staging the next build.

Pinned runner archive: [Tart 2.41.1](https://github.com/openai/tart/releases/tag/2.41.1), 22,959,557 bytes, SHA-256 `e680a734febccfce7d4e910c1f7f13fc3b00f19a181c945e2d746de3214c32c2`.

Pinned guest: `ghcr.io/cirruslabs/macos-tahoe-vanilla@sha256:eeec54bfe1f076e27786c5d92b89187a05b1d109b5071eb2dcdf02d596e34640` (macOS 26.6.2 in the previous runtime).

Public OCI metadata checked on 2026-11-16:

| Image | Unique compressed blobs | Nonzero disk-chunk upper bound | Logical disk |
| --- | ---: | ---: | ---: |
| Pinned macOS 26.6.2 vanilla | 22.24 GiB | 28.57 GiB | 50,000,000,000 bytes |
| macOS 26.1 vanilla tag | 21.43 GiB | 28.57 GiB | 50,000,000,000 bytes |
| macOS 26.0 vanilla tag | 22.22 GiB | 30.07 GiB | 50,000,000,000 bytes |

Compressed size, sparse allocation and logical size are different. The chunk bound is not a measured installed allocation. The prior pinned-image pull took approximately 10 minutes 46 seconds; this is historical timing, not a current throughput estimate. Plan for approximately 40 GiB free before recreation and retain at least 8 GiB free during the pull and guest operation. Recheck actual APFS free space and monitor the owned pull; stop it if the reserve is threatened. The approximately 22 GiB available during the initial 2026-11-16 preflight was insufficient for this budget. Storage cleanup requires a separate exact proposal and approval; these instructions do not authorize deletion or stopping another test session. Sequoia 15 is incompatible with the current app.

## Recreate after storage is available

These commands describe the recreated workflow. The observed blocked readiness and stopped state above remain separate from acceptance. Use an Apple Silicon host with macOS 26 or newer for `--net-host`. Confirm the chosen root is new or already owned by this workflow before writing into it.

```bash
set -euo pipefail
legato_vm_root="$HOME/Library/Application Support/LegatoTestVM"
export TART_HOME="$legato_vm_root/state"
export TART_NO_AUTO_PRUNE=1
mkdir -p "$legato_vm_root/runner/2.41.1" "$legato_vm_root/incoming" "$legato_vm_root/artifacts" "$TART_HOME"
curl -fL --output "$legato_vm_root/runner/2.41.1/tart.tar.gz" https://github.com/openai/tart/releases/download/2.41.1/tart.tar.gz
printf '%s  %s\n' e680a734febccfce7d4e910c1f7f13fc3b00f19a181c945e2d746de3214c32c2 "$legato_vm_root/runner/2.41.1/tart.tar.gz" | shasum -a 256 -c -
tar -xzf "$legato_vm_root/runner/2.41.1/tart.tar.gz" -C "$legato_vm_root/runner/2.41.1"
legato_tart="$legato_vm_root/runner/2.41.1/tart.app/Contents/MacOS/tart"
"$legato_tart" --version
"$legato_tart" list
```

Use the executable inside `tart.app`; the app bundle carries the runner's provisioning profile. The scoped `TART_HOME` separates this workflow's state. `TART_NO_AUTO_PRUNE` disables automatic reclamation; it does not make an undersized volume safe. Verify archive checksum success before extraction. If the intended VM name already exists, inspect it and reuse it rather than overwriting it.

```bash
"$legato_tart" clone ghcr.io/cirruslabs/macos-tahoe-vanilla@sha256:eeec54bfe1f076e27786c5d92b89187a05b1d109b5071eb2dcdf02d596e34640 legato-mac-uat --concurrency 4
"$legato_tart" set legato-mac-uat --cpu 4 --memory 6144 --display 1440x900
"$legato_tart" run legato-mac-uat --no-graphics --no-audio --no-clipboard --vnc-experimental --net-host --dir "incoming:$legato_vm_root/incoming:ro" --dir "artifacts:$legato_vm_root/artifacts" > "$legato_vm_root/run.log" 2>&1
```

The run command stays in the foreground of its terminal/tool session. `--no-graphics` prevents a host viewer window; `--net-host` restricts the guest network to the host. The input share is read-only and the artifact share writable. Share only staged app, fixture and control files needed for the task; do not expose the home directory, personal accounts or host permission databases. A compiler is unnecessary when accepting an already built app. Guest builds require a separately verified compiler/SDK setup; the former shared-Xcode workaround is not part of this runtime-only workflow.

## Guest controls and prerequisites

Before acceptance, establish guest login, SSH access and a desktop session, then verify the actual guest OS. The published image has a test `admin` account; obtain its current test credentials from the [publisher's instructions](https://tart.run/quick-start/) or use a scoped guest key. Keep credentials out of committed files and public logs. Use a dedicated host-key file, not a blanket host-key-check bypass.

In a second terminal/tool session, restore the same root variables and runner path, then discover the address:

```bash
legato_vm_ip=$("$legato_tart" ip legato-mac-uat --wait 30)
ssh -o "UserKnownHostsFile=$legato_vm_root/known_hosts" "admin@$legato_vm_ip" /usr/bin/sw_vers
```

Read the guest VNC URL emitted into the private `run.log`. Confirm its host is exactly `127.0.0.1` before using it. A pinned `vncdotool==1.2.0` client previously provided screenshots and individual clicks/keys without opening a host viewer. Keep the endpoint password private. For example, with the endpoint's port and password supplied through private environment variables:

```bash
uv run --with vncdotool==1.2.0 vncdo --timeout 20 --server "127.0.0.1::$LEGATO_VM_VNC_PORT" --password "$LEGATO_VM_VNC_PASSWORD" capture "$legato_vm_root/artifacts/guest.png"
```

Verify that the screenshot belongs to the guest before sending input. Each UAT action must target that endpoint, or execute inside the verified guest SSH connection. Host `osascript`, host CGEvent injection and host Accessibility controls are outside this workflow.

On the pinned SIP-enabled image, direct writes to the system TCC database failed as read-only; native guest Settings provided the grants. Keep SIP and AMFI enabled. Verify the actual app observer as well as Accessibility: permission rows or switches alone are insufficient.

The guest needs its own Accessibility authorization for Legato and whichever guest process sends native input/AppleEvents. Existing host grants do not transfer. Set up and verify those grants only inside the guest, using guest VNC when necessary. Never change host privacy settings to repair guest access. Missing login, permissions, transport or desktop access means blocked/untested, not passed.

## Stage the candidate and hand off

A host-bound development profile can prevent guest launch even when strict signature checks pass. In this session, `taskgated-helper` reported that the profile did not allow the VM and `amfid` found no matching profile. The explicitly authorized fallback preserved the signed originals and created a separate guest-only ad-hoc copy. That copy omitted the embedded development profile and the application-identifier, team-identifier and get-task-allow entitlements; it added `com.apple.security.cs.disable-library-validation` because the hardened Debug loader otherwise rejected its ad-hoc debug dylib. Product source was unchanged; the exact entitlements, hashes and signature evidence are private artifacts. This copy is limited to offline guest behavior checks and does not establish original developer-signature, Keychain, provider or distribution behavior. Re-establish guest permissions for the actual test signature.

Copy the verified app and its provenance record into the host `incoming` directory. In the guest, that directory appears at `/Volumes/My Shared Files/incoming`. Copy the app into a guest-owned test directory before launch and verify its signature there. Keep the original signed input unchanged, preserve the bundle ID in any separately authorized guest test copy, and use separate guest bridge/data roots as described in the [internal harness](README.md). Native typing/cursor acceptance needs the real input observer active: launch the sole isolated guest copy with `-LegatoDisableHotkeys NO`, exactly once. Disabling hotkeys can also suppress input observation and cannot establish that behavior. This guest-only launch does not activate host hotkeys. Verify the bridge actually connects to the staged candidate. Offline fixtures require no microphone/provider call; microphone or real-provider behavior needs explicit authorization and separate evidence.

A fresh acceptance agent receives the running guest's SSH/control access, the app identity and plain-language user changes, limits and evidence destination. It explores one or two actions at a time and returns real field state plus guest screenshots and friction. A scripted replay is an integration check. This guide and the historical guest result do not replace current candidate acceptance.

For offline meeting speaker acceptance, launch an internal build with `--meetings-speaker-fixture <guest-directory>`. The directory holds `audio.wav` (16 kHz mono PCM16) and `turns.json` with a `turns` array of `start`, `end`, `speaker`, and `text` fields. Times are seconds on the WAV timeline. An optional `reconnectAt` on a 100 ms boundary restarts the fixture transcription stream and allows the speaker labels to start over. The Meetings window starts the fixture through its usual recording control. Stage the pinned voice model in the guest first. Fixture recordings are saved under that directory's `Meetings` folder.

After testing, end guest takes/probes, release input, and close only test-owned guest windows. Record the tested revision, environment, observations and limits in the bundle's report under `docs/uat/`. Include only redacted excerpts or images needed to understand or reproduce a finding. Keep staged apps, raw logs and captures in the VM shares for the nightly sweep. Once all guest users have released it, stop this owned VM with the same `TART_HOME` and runner:

```bash
"$legato_tart" stop legato-mac-uat
"$legato_tart" list
```

Record what remains running. The nightly sweep handles idle VM storage at the default path.

To verify the bundled Mac meeting driver without contacting a provider, install the guest build and driver together using the [Mac installer build](../ci/mac-installer.md). Restart the guest and confirm **Legato Meeting Audio** appears while the prior microphone is still the default. Launch an internal build with both `--meetings-speaker-fixture <guest-directory>` and `--meetings-loopback-fixture`. The fixture supplies the mic and transcript while the normal meeting route records separate audio played from another guest process. The saved system track and the guest’s default output before, during, and after the meeting show capture continuity and route restoration.

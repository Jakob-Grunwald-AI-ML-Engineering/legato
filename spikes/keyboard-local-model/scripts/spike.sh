#!/bin/bash
# Build, install, pull results from and uninstall the keyboard Foundation Models spike.
#   spike.sh build            generate + signed Debug build for the paired iPhone
#   spike.sh install          install the built host app (with keyboard) on the phone
#   spike.sh pull <name>      copy the host's Documents/field.txt to results/raw-<name>.txt (gitignored)
#   spike.sh uninstall        remove the spike app (and its keyboard) from the phone
# Env: SPIKE_UDID (default: the one paired physical iPhone), SPIKE_DERIVED (build output).
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
DD=${SPIKE_DERIVED:-$HOME/Library/Caches/legato/derived/spike-keyboard-fm}
BUNDLE=de.gruenwald.legato.fmspike
APP=$DD/Build/Products/Debug-iphoneos/FMSpikeHost.app

udid() {
  if [ -n "${SPIKE_UDID:-}" ]; then echo "$SPIKE_UDID"; return; fi
  xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /physical/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) print $i}' | head -1
}

# Builds from an agent or SSH shell cannot reach the login keychain (errSecInternalComponent); run
# the build in the GUI launchd domain instead and wait for it.
gui_run() {
  local script=$1 label=de.gruenwald.legato.fmspike.build out=$DD/build.log uid plist=$DD/build.plist
  uid=$(id -u); mkdir -p "$DD"; rm -f "$out.done"
  cat > "$plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>-c</string><string>/bin/bash '$script' > '$out' 2>&amp;1; touch '$out.done'</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
P
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
  launchctl bootstrap "gui/$uid" "$plist"
  while [ ! -f "$out.done" ]; do sleep 1; done
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
  tail -3 "$out"; grep -E "error:|errSec" "$out" | sort -u | head || true
}

case "${1:-}" in
  build)
    U=$(udid)
    # The GUI-domain build agent may not read ~/Documents (TCC), so build from a copy next to the output.
    mkdir -p "$DD/src"
    rsync -a --delete --exclude results --exclude '*.xcodeproj' --exclude Gen "$HERE/" "$DD/src/"
    (cd "$DD/src" && xcodegen generate --quiet)
    cat > "$DD/build.sh" <<S
cd '$DD/src'
PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
xcodebuild build -project KeyboardFMSpike.xcodeproj -scheme KeyboardFMSpike -configuration Debug \
  -destination 'id=$U' -derivedDataPath '$DD' -allowProvisioningUpdates
echo "build exit=\$?"
S
    gui_run "$DD/build.sh"
    ;;
  install) xcrun devicectl device install app --device "$(udid)" "$APP" ;;
  pull)
    NAME=${2:?name}
    xcrun devicectl device copy from --device "$(udid)" --domain-type appDataContainer \
      --domain-identifier "$BUNDLE" --source Documents/field.txt --destination "$HERE/results/raw-$NAME.txt"
    ;;
  uninstall) xcrun devicectl device uninstall app --device "$(udid)" "$BUNDLE" ;;
  *) sed -n '2,7p' "$0"; exit 1 ;;
esac

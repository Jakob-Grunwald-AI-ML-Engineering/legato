#!/usr/bin/env bash
# Assemble one macOS Installer package from prebuilt app and HAL driver bundles.
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
}

if [ "$#" -ne 3 ]; then
  die 'usage: release.sh mac-installer <Legato.app> <LegatoMeetingLoopback.driver> <Legato.pkg>'
fi

app="$1"
driver="$2"
output="$3"
[[ "$output" == *.pkg && ! -d "$output" ]] || die 'output must be a .pkg file'

bundle_value() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"
}

check_bundle() {
  local bundle="$1" package_type="$2" executable
  [ "$(bundle_value "$bundle" CFBundlePackageType)" = "$package_type" ] || die "unexpected bundle type in $bundle"
  executable="$(bundle_value "$bundle" CFBundleExecutable)"
  [[ -n "$executable" && "$executable" != */* ]] || die "invalid executable name in $bundle"
  /usr/bin/lipo -verify_arch arm64 "$bundle/Contents/MacOS/$executable" || die "missing arm64 executable in $bundle"
}

# Build alongside the output so the final rename is atomic. An interrupted or
# failed assembly cannot leave a partial installer at the requested path.
output_dir="$(dirname "$output")"
mkdir -p "$output_dir"
scratch="$(mktemp -d "$output_dir/.legato-installer.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

app_path="Applications/Legato.app"
driver_path="Library/Audio/Plug-Ins/HAL/LegatoMeetingLoopback.driver"
root="$scratch/root"
mkdir -p "$root/$(dirname "$app_path")" "$root/$(dirname "$driver_path")"
/usr/bin/ditto "$app" "$root/$app_path"
/usr/bin/ditto "$driver" "$root/$driver_path"

check_bundle "$root/$app_path" APPL
check_bundle "$root/$driver_path" BNDL
version="$(bundle_value "$root/$app_path" CFBundleVersion)"
minimum_os="$(bundle_value "$root/$app_path" LSMinimumSystemVersion)"
[[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "invalid app build version: $version"
[[ "$minimum_os" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die "invalid minimum macOS version: $minimum_os"

set -- --distribution "$scratch/Distribution" --package-path "$scratch"
if [ -n "${LEGATO_INSTALLER_IDENTITY:-}" ]; then
  requirement='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  /usr/bin/codesign --verify --deep --strict --test-requirement "$requirement" "$root/$app_path" "$root/$driver_path" \
    || die 'distribution inputs must already be signed with Developer ID Application'
  set -- "$@" --sign "$LEGATO_INSTALLER_IDENTITY" --timestamp
fi

# Install to the fixed app and HAL directories even when users have other
# copies. Replace the bundle as a unit so obsolete files cannot survive.
cat > "$scratch/components.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
EOF
for path in "$app_path" "$driver_path"; do
  cat >> "$scratch/components.plist" <<EOF
  <dict>
    <key>RootRelativeBundlePath</key><string>$path</string>
    <key>BundleIsRelocatable</key><false/>
    <key>BundleIsVersionChecked</key><false/>
    <key>BundleHasStrictIdentifier</key><true/>
    <key>BundleOverwriteAction</key><string>upgrade</string>
  </dict>
EOF
done
printf '</array>\n</plist>\n' >> "$scratch/components.plist"

cat > "$scratch/requirements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>arch</key><array><string>arm64</string></array>
  <key>os</key><array><string>$minimum_os</string></array>
  <key>home</key><false/>
</dict>
</plist>
EOF

/usr/bin/pkgbuild --root "$root" --component-plist "$scratch/components.plist" \
  --identifier de.gruenwald.legato.mac.installer --version "$version" \
  --install-location / "$scratch/LegatoPayload.pkg"
/usr/bin/productbuild --synthesize --product "$scratch/requirements.plist" \
  --package "$scratch/LegatoPayload.pkg" "$scratch/generated.xml"
sed -e '/<installer-gui-script /a\
    <title>Legato</title>
' -e 's/ onConclusion="[^"]*"//' \
  -e 's@\(<pkg-ref id="de.gruenwald.legato.mac.installer" version="[^"]*"\)@\1 onConclusion="RequireRestart"@' \
  "$scratch/generated.xml" > "$scratch/Distribution"
# The installer carries one required payload, with no second installer or audio-service scripts.
/usr/bin/productbuild "$@" "$scratch/Legato.pkg"
mv -f "$scratch/Legato.pkg" "$output"
printf 'Created %s\n' "$output"

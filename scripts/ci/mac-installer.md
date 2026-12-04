# Build the Legato Mac installer

The Mac installer delivers Legato and its meeting audio driver in one package. Apple Installer places the app in `/Applications` and the driver in the system CoreAudio plug-in directory. The package asks for a restart so macOS can load the installed driver.

## Local build

Build the arm64 app and [meeting loopback driver](../../Drivers/MeetingLoopback/README.md), then package the two bundles.

```bash
output="$PWD/.claude/tmp/mac-installer"
cache="${LEGATO_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/Library/Caches}/legato}"
bash scripts/ci/release.sh mac-release
bash Drivers/MeetingLoopback/build.sh "$output/driver"
bash scripts/ci/release.sh mac-installer \
  "$cache/derived/mac/Build/Products/Release/Legato.app" \
  "$output/driver/LegatoMeetingLoopback.driver" \
  "$output/Legato.pkg"
```

For guest testing, pass the staged guest app bundle as the first argument. The packager preserves the bundles’ signatures. It produces an unsigned installer by default for local testing.

Inspect the package without installing it with `pkgutil --expand-full`. The expanded payload should include both `Applications/Legato.app` and `Library/Audio/Plug-Ins/HAL/LegatoMeetingLoopback.driver`.

## Distribution signing

Sign the app and driver with Developer ID Application before packaging. Set `LEGATO_INSTALLER_IDENTITY` to the Developer ID Installer identity to have the packager verify the inputs and sign the package. Submit the signed package for notarization and staple the ticket as part of the distribution pipeline. [Apple’s Mac packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) · [Apple’s notarization guide](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

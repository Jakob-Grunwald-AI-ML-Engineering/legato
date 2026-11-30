#!/usr/bin/env bash
# Builds llama.cpp b12843 as one llama.xcframework for the local cleanup pilot (scripts/dev/local-llama.md):
#   ios-arm64    the iPhone, CPU kernels for the A19 (armv8.6-a+dotprod+i8mm)
#   macos-arm64  the Mac, Metal plus CPU kernels every Apple silicon Mac has (armv8.4-a+dotprod)
# Upstream's build-xcframework.sh is copied and patched (it builds with GGML_NATIVE=OFF, so the CPU arch is set here);
# the checkout itself stays untouched. Output: $LEGATO_VENDOR/llama-b12843-apple/llama.xcframework.
set -euo pipefail

TAG=b12843
VENDOR=${LEGATO_VENDOR:-$HOME/Library/Caches/legato/vendor}
SRC=$VENDOR/llama-$TAG-src
OUT=$VENDOR/llama-$TAG-apple

[ -d "$SRC" ] || git clone --depth 1 --branch "$TAG" https://github.com/ggml-org/llama.cpp "$SRC"
cd "$SRC"

perl -0pe '
  s/(build_ios_device\(\) \{.*?-DCMAKE_OSX_ARCHITECTURES="arm64" \\\n)/$1        -DGGML_CPU_ARM_ARCH=armv8.6-a+dotprod+i8mm \\\n/s or die "ios patch";
  s/(build_macos\(\) \{.*?)-DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \\\n/$1-DCMAKE_OSX_ARCHITECTURES="arm64" \\\n        -DGGML_CPU_ARM_ARCH=armv8.4-a+dotprod \\\n/s or die "macos patch";
  s/(sdk="macosx"\n\s*)archs="arm64 x86_64"/$1archs="arm64"/ or die "macos archs patch";
' build-xcframework.sh > build-legato-xcframework.sh
chmod +x build-legato-xcframework.sh

rm -rf build-apple
./build-legato-xcframework.sh ios-device macos

rm -rf "$OUT" && mkdir -p "$OUT"
cp -R build-apple/llama.xcframework "$OUT/"
ls "$OUT/llama.xcframework"

#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || $1 != /* ]]; then
  echo "Usage: $0 <absolute-build-directory>" >&2
  exit 2
fi

source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
output_dir="$1"
libaspl_commit=47f688ed6bb637ab8b7f4b36864734b2b1f69b6b
dependency="$output_dir/libASPL-$libaspl_commit"

mkdir -p "$output_dir"
if [[ ! -d "$dependency/.git" ]]; then
  git clone --quiet --depth 1 --branch v3.1.2 \
    https://github.com/gavv/libASPL.git "$dependency"
fi

if [[ "$(git -C "$dependency" rev-parse HEAD)" != "$libaspl_commit" ]] \
  || [[ -n "$(git -C "$dependency" status --porcelain)" ]]; then
  echo "Expected a clean libASPL v3.1.2 checkout at $libaspl_commit in $dependency." >&2
  exit 1
fi

cmake -S "$source_dir" -B "$output_dir/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DBUILD_TESTING=OFF \
  -DLEGATO_LOOPBACK_DIAGNOSTICS="${LEGATO_LOOPBACK_DIAGNOSTICS:-OFF}" \
  -DLEGATO_DRIVER_OUTPUT="$output_dir" \
  -DLIBASPL_SOURCE_DIR="$dependency"
cmake --build "$output_dir/build" --target LegatoMeetingLoopback

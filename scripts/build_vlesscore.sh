#!/usr/bin/env bash
set -euo pipefail

# Build minimal VlessCore.xcframework from go-core/ using gomobile bind (macOS + Xcode required).
# Only registers tun inbound, vless(+REALITY+Vision)/direct/block outbounds, and udp/https/local DNS.
#
# Output:
#   Frameworks/VlessCore.xcframework

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/Frameworks}"
IOS_VERSION="${IOS_VERSION:-17.4}"
GO_TAGS="${GO_TAGS:-with_gvisor,with_utls}"
TARGET="${TARGET:-ios/arm64}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Building VlessCore.xcframework requires macOS + Xcode." >&2
  exit 1
fi

if ! command -v gomobile >/dev/null 2>&1; then
  echo "==> Installing gomobile & gobind"
  go install golang.org/x/mobile/cmd/gomobile@latest
  go install golang.org/x/mobile/cmd/gobind@latest
fi

mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/VlessCore.xcframework"

echo "==> Initializing gomobile"
gomobile init

echo "==> Building VlessCore.xcframework ($TARGET, iOS $IOS_VERSION, tags=$GO_TAGS)"
pushd "$REPO_ROOT/go-core" >/dev/null
gomobile bind -v \
  -target="$TARGET" \
  -iosversion="$IOS_VERSION" \
  -tags="$GO_TAGS" \
  -ldflags="-s -w" \
  -o "$OUT_DIR/VlessCore.xcframework" \
  .
popd >/dev/null

echo "==> Built $OUT_DIR/VlessCore.xcframework"

#!/usr/bin/env bash
set -euo pipefail

# Build a minimal Libbox.xcframework on macOS for VLESS + TCP + REALITY + Vision.
# Requirements on macOS: Xcode, Go (matching sing-box's go.mod), git.
#
# Usage:
#   SINGBOX_REF=v1.12.12 ./scripts/build_libbox.sh
#
# Note on licensing:
#   sing-box / libbox is licensed under GPL-3.0-or-later. If you distribute binaries,
#   you must comply with GPL source-offer obligations.

SINGBOX_REF="${SINGBOX_REF:-main}"
WORKDIR="${WORKDIR:-$(pwd)/.build-libbox}"
OUT_DIR="${OUT_DIR:-$(pwd)/Frameworks}"

# Minimal build tags: uTLS is required for REALITY client fingerprint impersonation.
# Heavy tags (naive, acme, quic, clash_api, etc.) are intentionally omitted to reduce
# binary size and keep PacketTunnel memory well below iOS's ~50 MB Jetsam ceiling.
LIBBOX_TAGS="${LIBBOX_TAGS:-with_gvisor,with_utls,with_lwip}"

echo "==> Checking host OS"
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Building Apple XCFramework requires macOS + Xcode." >&2
  exit 1
fi

mkdir -p "$WORKDIR" "$OUT_DIR"

if [[ ! -d "$WORKDIR/sing-box" ]]; then
  echo "==> Cloning SagerNet/sing-box ($SINGBOX_REF)"
  git clone --depth 1 --branch "$SINGBOX_REF" https://github.com/SagerNet/sing-box.git "$WORKDIR/sing-box"
else
  echo "==> Using existing checkout at $WORKDIR/sing-box"
fi

pushd "$WORKDIR/sing-box" >/dev/null

echo "==> Installing SagerNet gomobile toolchain"
go run ./cmd/internal/build_libbox --help >/dev/null 2>&1 || true
make lib_install

echo "==> Building Libbox.xcframework with tags: $LIBBOX_TAGS"
# Depending on your pinned sing-box version, pass custom tags via TAGS or build_libbox flags.
# Inspect `cmd/internal/build_libbox/main.go` in your checked-out tag if flags differ.
TAGS="$LIBBOX_TAGS" go run -v ./cmd/internal/build_libbox -target apple -platform ios

if [[ -d "Libbox.xcframework" ]]; then
  rm -rf "$OUT_DIR/Libbox.xcframework"
  cp -R "Libbox.xcframework" "$OUT_DIR/Libbox.xcframework"
  echo "==> Copied to $OUT_DIR/Libbox.xcframework"
else
  echo "NOTE: Check build output location inside $WORKDIR/sing-box and copy Libbox.xcframework to $OUT_DIR/"
fi

popd >/dev/null

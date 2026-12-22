#!/usr/bin/env bash
set -euo pipefail

# Build jkcoxson/idevice FFI static library for iOS (arm64) on macOS.
# Requirements: macOS + Xcode, Rust (rustup target add aarch64-apple-ios), cbindgen.
#
# Usage:
#   IDEVICE_REF=main ./scripts/build_idevice_xcframework.sh
#
# TIP: Pin `IDEVICE_REF` to a known-good commit SHA because jkcoxson/idevice is pre-0.2.0
# and breaking API changes happen between releases.

IDEVICE_REF="${IDEVICE_REF:-main}"
WORKDIR="${WORKDIR:-$(pwd)/.build-idevice}"
OUT_DIR="${OUT_DIR:-$(pwd)/Frameworks}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Building iOS Rust XCFramework requires macOS + Xcode." >&2
  exit 1
fi

mkdir -p "$WORKDIR" "$OUT_DIR/idevice"

if [[ ! -d "$WORKDIR/idevice" ]]; then
  echo "==> Cloning jkcoxson/idevice"
  git clone https://github.com/jkcoxson/idevice.git "$WORKDIR/idevice"
fi

pushd "$WORKDIR/idevice" >/dev/null
git checkout "$IDEVICE_REF"

rustup target add aarch64-apple-ios

echo "==> Building idevice-ffi staticlib for aarch64-apple-ios (Approach A minimal features)"
# Approach A: link this static library into `PacketTunnel` (and Main App only if testing fallback Mode B).
# Pass IDEVICE_FEATURES to trim out unused modules (screenshot/AFC/backup/WDA) and stay well below
# iOS Network Extension's ~50 MB Jetsam ceiling. Check `ffi/Cargo.toml` for exact feature names.
if [[ -n "${IDEVICE_FEATURES:-}" ]]; then
  cargo build --release --manifest-path ffi/Cargo.toml --target aarch64-apple-ios --no-default-features --features "$IDEVICE_FEATURES"
else
  cargo build --release --manifest-path ffi/Cargo.toml --target aarch64-apple-ios
fi

LIB_PATH="target/aarch64-apple-ios/release/libidevice_ffi.a"
if [[ ! -f "$LIB_PATH" ]]; then
  echo "ERROR: Expected $LIB_PATH not found. Check ffi/Cargo.toml crate-type and package name." >&2
  exit 1
fi

cp "$LIB_PATH" "$OUT_DIR/idevice/libidevice_ffi.a"
if [[ -f "ffi/idevice.h" ]]; then
  cp "ffi/idevice.h" "$OUT_DIR/idevice/idevice.h"
elif command -v cbindgen >/dev/null 2>&1; then
  cbindgen --config ffi/cbindgen.toml --crate idevice-ffi --output "$OUT_DIR/idevice/idevice.h"
fi

echo "==> Built static library and headers under $OUT_DIR/idevice/"
echo "    Remember to link libidevice_ffi.a into PacketTunnel (Approach A) and add idevice.h + plist.h + module.modulemap."

popd >/dev/null

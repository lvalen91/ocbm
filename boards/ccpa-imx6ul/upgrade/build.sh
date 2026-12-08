#!/bin/sh
# Build ocbm-stage for the CCPA (armv7-unknown-linux-musleabihf, static) the way ./build.sh builds the box
# daemons: nightly cargo-zigbuild with -Z build-std (size-first release profile applies to std too).
# Output: $CARGO_TARGET_DIR/armv7-unknown-linux-musleabihf/release/ocbm-stage; CARGO_TARGET_DIR defaults to
# $OCBM_CACHE/cargo-ocbm-stage (OCBM_CACHE defaults to ${TMPDIR:-/tmp}/ocbm-cache), never inside the tree.
# Offline: the dependencies (aes, sha2, libc) must already be in the local cargo registry cache.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
export PATH="$HOME/.cargo/bin:$PATH"
: "${OCBM_CACHE:=${TMPDIR:-/tmp}/ocbm-cache}"
: "${CARGO_TARGET_DIR:=$OCBM_CACHE/cargo-ocbm-stage}"
export CARGO_TARGET_DIR
case "$CARGO_TARGET_DIR/" in "$REPO"/*) echo "CARGO_TARGET_DIR $CARGO_TARGET_DIR is inside the working tree" >&2; exit 2 ;; esac
T=armv7-unknown-linux-musleabihf
# cwd below the repo root so cargo also reads the repo's .cargo/config.toml (armv7 target-cpu=cortex-a7).
cd "$HERE/ocbm-stage"
rustup run nightly cargo zigbuild -Z build-std=std,panic_abort --offline --locked \
    --manifest-path "$HERE/ocbm-stage/Cargo.toml" --target "$T" --release
B="$CARGO_TARGET_DIR/$T/release/ocbm-stage"
file "$B" | grep -q 'ELF 32-bit LSB.*ARM.*statically linked' || { echo "error: $B is not a static armv7 ELF: $(file -b "$B")" >&2; exit 1; }
echo "built  $B  ($(wc -c < "$B" | tr -d ' ') bytes, armv7 static)"

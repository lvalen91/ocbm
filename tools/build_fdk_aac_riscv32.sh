#!/usr/bin/env bash
# build_fdk_aac_riscv32.sh — cross-build libfdk-aac 2.0.3 for riscv32 musl (C2Air, rv32imafdc / ilp32d), so
# `TARGET=riscv32 ./build.sh` builds carplayd WITH its default `mic-uplink-eld` feature (the wireless AAC-ELD
# mic uplink; without it iOS negotiates the uplink and receives silence).
#
#   tools/build_fdk_aac_riscv32.sh
#
# Source: the pinned upstream release tarball, sha256-checked; never downloaded by this script. Looked up in
# $FDK_AAC_TARBALL, then $OCBM_CACHE/src/, then the gitignored scratchpad/fdk/ (where the armv7 build took it from).
# Upstream: https://downloads.sourceforge.net/opencore-amr/fdk-aac-2.0.3.tar.gz
#
# Toolchain: zig cc/c++ -target riscv32-linux-musl, the same compiler build.sh links the riscv32 box binaries
# with (zig's riscv32-linux-musl default is rv32imafdc, ilp32d). No log/log.h stub: that header is only
# included under __ANDROID__.
#
# Output (outside the working tree, CLAUDE.md): $OCBM_CACHE/fdk-aac/riscv32-linux-musl/{include/fdk-aac,lib}
# OCBM_CACHE defaults to ${TMPDIR:-/tmp}/ocbm-cache; build.sh's riscv32 target uses that prefix by default.
set -euo pipefail
export LC_ALL=C
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=2.0.3
SHA256=829b6b89eef382409cda6857fd82af84fabb63417b08ede9ea7a553f811cb79e
CACHE="${OCBM_CACHE:-${TMPDIR:-/tmp}/ocbm-cache}"
PREFIX="${CACHE%/}/fdk-aac/riscv32-linux-musl"
case "$PREFIX" in "$REPO"/*) echo "refusing to install inside the working tree $REPO (CLAUDE.md)" >&2; exit 2 ;; esac

TARBALL="${FDK_AAC_TARBALL:-}"
if [ -z "$TARBALL" ]; then
  for t in "${CACHE%/}/src/fdk-aac-$VERSION.tar.gz" "$REPO/scratchpad/fdk/fdk-aac-$VERSION.tar.gz"; do
    [ -f "$t" ] && { TARBALL="$t"; break; }
  done
fi
[ -n "$TARBALL" ] && [ -f "$TARBALL" ] || {
  echo "no fdk-aac-$VERSION.tar.gz: set FDK_AAC_TARBALL or place it in ${CACHE%/}/src/ (sha256 $SHA256)" >&2; exit 1; }
HAVE=$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)
[ "$HAVE" = "$SHA256" ] || { echo "sha256 mismatch for $TARBALL: $HAVE (want $SHA256)" >&2; exit 1; }
command -v zig >/dev/null || { echo "zig not found" >&2; exit 1; }

W=$(mktemp -d "${TMPDIR:-/tmp}/fdk-aac-riscv32.XXXXXX")
trap 'rm -rf "$W"' EXIT
tar -xzf "$TARBALL" -C "$W"
mkdir -p "$W/build"
cd "$W/build"
FLAGS="-O2 -fPIC -fno-sanitize=all -Wno-date-time -Wno-error"
echo "configure (fdk-aac $VERSION, riscv32-linux-musl) -> $PREFIX"
"$W/fdk-aac-$VERSION/configure" --host=riscv32-linux-musl --prefix="$PREFIX" \
  --enable-static --disable-shared --disable-dependency-tracking \
  CC="zig cc -target riscv32-linux-musl" CXX="zig c++ -target riscv32-linux-musl" \
  AR="zig ar" RANLIB="zig ranlib" CFLAGS="$FLAGS" CXXFLAGS="$FLAGS" > configure.log 2>&1 || {
    tail -30 configure.log >&2; exit 1; }
echo "make"
make -j"$(sysctl -n hw.ncpu 2>/dev/null || nproc)" > build.log 2>&1 || { tail -30 build.log >&2; exit 1; }
rm -rf "$PREFIX"
make install > install.log 2>&1 || { tail -30 install.log >&2; exit 1; }

# Every member must be a riscv32 hard-float object (a host-arch archive links nowhere useful).
LIB="$PREFIX/lib/libfdk-aac.a"
X=$(mktemp -d "$W/x.XXXXXX")
(cd "$X" && zig ar x "$LIB")
N=0
for o in "$X"/*.o; do
  file "$o" | grep -q 'UCB RISC-V.*double-float ABI' || { echo "not a riscv32 ilp32d object: $o ($(file -b "$o"))" >&2; exit 1; }
  N=$((N + 1))
done
printf 'version=%s\ntarball_sha256=%s\ntarget=riscv32-linux-musl\nzig=%s\n' "$VERSION" "$SHA256" "$(zig version)" > "$PREFIX/BUILDINFO"
echo "built  $LIB  ($(wc -c < "$LIB" | tr -d ' ') bytes, $N riscv32 ilp32d objects)"
echo "use:   FDK_AAC_PREFIX=$PREFIX TARGET=riscv32 ./build.sh   (that prefix is its default)"

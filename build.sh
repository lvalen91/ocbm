#!/bin/sh
# Build OCBM v1 (Rust). Box daemon = armv7-musl via cargo-zigbuild (zig linker, no Linux VM);
# host client = native. Needs: rustup + `rustup target add armv7-unknown-linux-musleabihf`
# + `cargo install cargo-zigbuild`.
set -e
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"

# BOX BINARIES COMPILE std FROM SOURCE (`-Z build-std`), so the size-first release profile
# (opt-level="z" + lto + panic=abort + codegen-units=1) applies to the standard library too,
# not just to our crates. Against a prebuilt std this project was paying a ~307 KB floor per
# binary; measured on ocbmd, build-std takes 512,960 -> 432,160 bytes (-15.8%) with no code
# change. That is the cheapest size lever available here: it moves no process boundary, changes
# no behaviour, and needs no on-box verification beyond "it still runs".
#
# Deliberately NOT `build-std-features=panic_immediate_abort`. That is worth roughly another
# 160 KB per binary, but it strips the panic message text — and on this box a panic message in
# /tmp/box.log is often the only diagnostic anyone gets, since there is no UART on most units and
# no debugger anywhere. Keep the messages; take the 15%.
#
# Requires nightly + the `rust-src` component (`rustup component add rust-src --toolchain
# nightly`). The riscv32 C2Air target needs it (below); the armv7 CCPA target uses the same toolchain.
# The host binaries below (ocbm-host, mfi-probe) stay on stable: they are not size-constrained.
BOX_CARGO="rustup run nightly cargo"
BOX_STD="-Z build-std=std,panic_abort"

# --target armv7 (default; the CCPA set, everything below) | riscv32 (the C2Air set: Allwinner V821,
# rv32imafdc / ilp32d, riscv32gc-unknown-linux-musl). Each builds the COMPLETE set,
# baseline/common/shared/ocbm-set, for its arch; tools/ocbm_overlay.sh --target packs the same choice.
BUILD_TARGET=armv7
while [ $# -gt 0 ]; do
  case "$1" in
    --target) [ $# -ge 2 ] || { echo "--target needs armv7|riscv32" >&2; exit 2; }; BUILD_TARGET="$2"; shift 2 ;;
    *) echo "unknown argument: $1 (usage: ./build.sh [--target armv7|riscv32])" >&2; exit 2 ;;
  esac
done
case "$BUILD_TARGET" in
  armv7) ;;
  riscv32)
    # riscv32gc-unknown-linux-musl is Tier 3 (no prebuilt std), so -Z build-std is required here, not just a size
    # lever. Plain cargo + zig as linker/CC; the
    # time64 cfg this target needs is in .cargo/config.toml. carplayd links a riscv32 libfdk-aac from
    # tools/build_fdk_aac_riscv32.sh (default prefix under $OCBM_CACHE, outside the tree). No SKIP_CARPLAYD here:
    # a riscv32 build without carplayd is not the set.
    RV=riscv32gc-unknown-linux-musl
    RVOUT="target/$RV/release"
    mkdir -p "target/$RV"
    RVCC="$PWD/target/$RV/zigcc"
    printf '#!/bin/sh\nexec zig cc -target riscv32-linux-musl -Wno-unused-command-line-argument -Wno-ignored-optimization-argument "$@"\n' > "$RVCC"
    chmod +x "$RVCC"
    export CARGO_TARGET_RISCV32GC_UNKNOWN_LINUX_MUSL_LINKER="$RVCC"
    export CC_riscv32gc_unknown_linux_musl="$RVCC -fno-sanitize=all" AR_riscv32gc_unknown_linux_musl="zig ar"
    RVFDK="${FDK_AAC_PREFIX:-${OCBM_CACHE:-${TMPDIR:-/tmp}/ocbm-cache}/fdk-aac/riscv32-linux-musl}"
    [ -f "$RVFDK/lib/libfdk-aac.a" ] || {
      echo "error  carplayd: no riscv32 fdk-aac at $RVFDK; run tools/build_fdk_aac_riscv32.sh or set FDK_AAC_PREFIX" >&2; exit 1; }
    for p in ocbmd iap2d btd aa-bridge airplayd; do
      $BOX_CARGO build $BOX_STD --target $RV --release -p $p
    done
    FDK_AAC_PREFIX="$RVFDK" $BOX_CARGO build $BOX_STD --target $RV --release -p carplayd
    zig cc -target riscv32-linux-musl -static -Os -s -o "$RVOUT/iap_role_switch" boards/ccpa-imx6ul/tools/iap_role_switch.c
    # Check against the set itself, so a bin added to ocbm-set but not built above fails here, not at install.
    for p in $(awk '$1 == "bin" { print $2 }' baseline/common/shared/ocbm-set); do
      [ -f "$RVOUT/$p" ] || { echo "error  $RVOUT/$p missing: ocbm-set lists it, this riscv32 build does not make it" >&2; exit 1; }
      file "$RVOUT/$p" | grep -q 'UCB RISC-V.*double-float ABI.*static' || {
        echo "error  $RVOUT/$p is not a static riscv32 ilp32d binary: $(file -b "$RVOUT/$p")" >&2; exit 1; }
      echo "built  $RVOUT/$p  ($(wc -c < "$RVOUT/$p") bytes, riscv32 static)"
    done
    exit 0 ;;
  *) echo "unknown --target '$BUILD_TARGET' (armv7|riscv32)" >&2; exit 2 ;;
esac

$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p ocbmd
echo "built  target/armv7-unknown-linux-musleabihf/release/ocbmd  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/ocbmd) bytes, armv7 static)"

cargo build --release -p ocbm-host
echo "built  target/release/ocbm-host  ($(wc -c < target/release/ocbm-host) bytes)"

# iap2d (phone-side iAP2 accessory daemon) — its carplay-iap2-core dependency is in-tree
# (crates/vendor/iap2-core), so a failure here is a real build failure and is fatal like btd/aa-bridge.
$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p iap2d
echo "built  target/armv7-unknown-linux-musleabihf/release/iap2d  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/iap2d) bytes, armv7 static)"

# carplayd (box AirPlay/CarPlay daemon) — receiver's mic-uplink-eld feature statically links the
# cross-built libfdk-aac, so the eld-codec C shim needs the zig toolchain + FDK_AAC_PREFIX.
# Env per docs/ops/04_OPEN_ITEMS.md. A missing prefix is an error. SKIP_CARPLAYD=1 builds the rest for development
# only: a build without carplayd is not the OCBM set, and both installers refuse it (missing artifact).
FDK="${FDK_AAC_PREFIX:-$PWD/scratchpad/fdk/install}"
if [ -d "$FDK" ]; then
  FDK_AAC_PREFIX="$FDK" \
  CC="zig cc -target arm-linux-musleabihf -mcpu=cortex_a7 -fno-sanitize=all" \
  AR="zig ar" \
  $BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p carplayd
  echo "built  target/armv7-unknown-linux-musleabihf/release/carplayd  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/carplayd) bytes, armv7 static)"
elif [ -n "${SKIP_CARPLAYD:-}" ]; then
  echo "skip   carplayd (SKIP_CARPLAYD set; no fdk-aac prefix at $FDK — see docs/ops/04_OPEN_ITEMS.md). NOT installable: the OCBM set needs carplayd"
else
  echo "error  carplayd: no fdk-aac prefix at $FDK; set FDK_AAC_PREFIX (see docs/ops/04_OPEN_ITEMS.md) or SKIP_CARPLAYD=1 to skip carplayd" >&2
  exit 1
fi

# airplayd (AirPlay-only mode receiver, docs/ocbm/02_AIRPLAY_ONLY_MODE.md) — part of the OCBM set
# (baseline/common/shared/ocbm-set); plain cross build, no codec (it forwards encrypted media, decodes nothing).
$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p airplayd
echo "built  target/armv7-unknown-linux-musleabihf/release/airplayd  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/airplayd) bytes, armv7 static)"

# btd (BT bring-up/SSP/SDP/RFCOMM + WiFi handoff) — part of the OCBM set, plain cross build.
# NO rx-connect line: the mDNS advertiser was merged into carplayd on 2026-09-08
# (box/carplayd/src/discovery.rs), which also removed tokio from the box set entirely.
$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p btd
echo "built  target/armv7-unknown-linux-musleabihf/release/btd  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/btd) bytes, armv7 static)"

# aa-bridge (Android Auto AOAP pump, docs/androidauto/00_ARCHITECTURE.md) — part of the OCBM set; every installer
# installs it, so it has to be built here or the install refuses (missing artifact).
$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p aa-bridge
# NOTE: no aa-wireless line. Wireless Android Auto is a LIBRARY linked into btd, not a
# daemon of its own — see box/aa-wireless/src/lib.rs. It builds as part of that binary.
echo "built  target/armv7-unknown-linux-musleabihf/release/aa-bridge  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/aa-bridge) bytes, armv7 static)"

# iap_role_switch (phone-side 0x51 USB host-role switch helper) — part of the OCBM set; static armv7 C, zig cc
# (zig is already required above by cargo-zigbuild).
zig cc -target arm-linux-musleabihf -static -Os -s -o boards/ccpa-imx6ul/tools/iap_role_switch.armv7 boards/ccpa-imx6ul/tools/iap_role_switch.c
echo "built  boards/ccpa-imx6ul/tools/iap_role_switch.armv7  ($(wc -c < boards/ccpa-imx6ul/tools/iap_role_switch.armv7) bytes, armv7 static)"

# mfid + mfi-probe — NCM bring-up instruments, NOT shipped. mfid serves the two MFi chip ops over
# TCP so the Pi can reach the coprocessor while OCBM is not the transport; mfi-probe exercises it
# from the host. Deployed only via tools/run_mfid.sh, which stages to /tmp and cleans up after.
$BOX_CARGO zigbuild $BOX_STD --target armv7-unknown-linux-musleabihf --release -p mfid
echo "built  target/armv7-unknown-linux-musleabihf/release/mfid  ($(wc -c < target/armv7-unknown-linux-musleabihf/release/mfid) bytes, armv7 static, bring-up only)"
cargo build --release -p mfi-probe
echo "built  target/release/mfi-probe  ($(wc -c < target/release/mfi-probe) bytes, host)"

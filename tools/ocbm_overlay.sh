#!/usr/bin/env bash
# ocbm_overlay.sh — build the OCBM overlay image for the mainline baseline (baseline/README.md §2.8, §7.0e).
#
# The baseline rootfs is a GPL-3.0 image built by baseline/build.sh from pinned upstream sources; the OCBM set
# (this repository's own programs and scripts) is NOT part of it. It travels as this separate image, written into the last 0x460000 bytes of the unit's 'rootfs' MTD
# (rootfs+0x800000) and unpacked into RAM at boot by the baseline's `ocbm-overlay` — whose header format this
# script produces:
#
#   4096-byte header: "OCBM-OVERLAY 1\n" "payload_bytes=<n>\n" "payload_sha256=<hex>\n" "version=<text>\n", NUL pad
#   payload:          gzip'd ustar archive, unpacked at /opt/ocbm:
#                       bin/<program> script/<script>  the WHOLE OCBM set: every line of
#                                                 baseline/common/shared/ocbm-set, nothing less, no options
#                       bin/ocbmd-launch          the command the baseline's relay spawns (boot glue)
#                       etc/rc.ocbm etc/*.conf    boards/<board>/overlay/etc (boot glue: boot hook, AP templates)
#                       etc/BUNDLE                bundle identity: commit, dirty flag, built, content_id (read by ocbmd)
#                       etc/MANIFEST              sha256 of every file above (BUNDLE included)
# OCBM installs as ONE set (owner rule 2026-11-30): leaving a part off a unit is a manual change on that unit.
#
# usage: tools/ocbm_overlay.sh [--target armv7|riscv32] [--out FILE] [--authv3-signer FILE]
#   --target armv7    (default) CCPA: bins from target/armv7-unknown-linux-musleabihf (./build.sh), glue
#                     boards/ccpa-imx6ul/overlay, region 0x460000 (baseline/arm-imx6ul/board.env OVERLAY_SIZE)
#   --target riscv32  C2Air: bins from target/riscv32gc-unknown-linux-musl (./build.sh --target riscv32), glue
#                     boards/c2air-v821b/overlay; no region size is defined for this board yet (size is reported)
#   --authv3-signer FILE  also provision a bench signer for the target arch; output contains private key material
# Output: $OCBM_CACHE/carlink-artifacts/ocbm-overlay/ocbm-overlay-<stamp>.img (riscv32: ocbm-overlay-riscv32-<stamp>.img)
# (+ .sha256); OCBM_CACHE defaults to ${TMPDIR:-/tmp}/ocbm-cache. Never inside the working tree (CLAUDE.md). Install on the unit (rootfs, any USB mode): get the file into /tmp (UART:
# baseline/common/tools/uart_xmodem_send.py into `rx`; NCM: scp -O), then
#   ocbm-overlay write /tmp/<file> <sha256>     (0 written, 3 already there, 4 refused; the next boot uses it)
set -euo pipefail
export LC_ALL=C COPYFILE_DISABLE=1
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OCBM_SET="$REPO/baseline/common/shared/ocbm-set"
OUT=""
SIGNER=""
TARGET=armv7
while [ $# -gt 0 ]; do
  case "$1" in
    --target)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "--target requires armv7|riscv32" >&2; exit 2; }
      TARGET="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --authv3-signer)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "--authv3-signer requires a file" >&2; exit 2; }
      SIGNER="$2"; shift 2 ;;
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
# Per target: where the set's programs come from, the arch every program must be, the board glue, the region.
# The set itself (every line of ocbm-set) is the same for every target.
case "$TARGET" in
  armv7)
    BINDIR=""                 # ocbm-set's own source paths (they name the armv7 build)
    ARCH_RE='ARM, EABI5'; ARCH_NAME=armv7
    OV="$REPO/boards/ccpa-imx6ul/overlay"
    REGION=4587520            # baseline/arm-imx6ul/board.env OVERLAY_SIZE (0x460000)
    NAME_TAG="" ;;
  riscv32)
    BINDIR="$REPO/target/riscv32gc-unknown-linux-musl/release"   # ./build.sh --target riscv32
    ARCH_RE='UCB RISC-V.*double-float ABI'; ARCH_NAME="riscv32 (ilp32d)"
    OV="$REPO/boards/c2air-v821b/overlay"
    REGION=4390912            # baseline/riscv-v821b/board.env OVERLAY_SIZE (0x430000)
    NAME_TAG="riscv32-" ;;
  *) echo "unknown --target '$TARGET' (armv7|riscv32)" >&2; exit 2 ;;
esac
[ -d "$OV" ] || { echo "no board glue for --target $TARGET: $OV does not exist (bin/ocbmd-launch, etc/rc.ocbm, etc/hostapd.conf, etc/udhcpd.conf)" >&2; exit 1; }
STAMP=$(date -u +%Y%m%dT%H%MZ)
CACHE="${OCBM_CACHE:-${TMPDIR:-/tmp}/ocbm-cache}"
[ -n "$OUT" ] || OUT="${CACHE%/}/carlink-artifacts/ocbm-overlay/ocbm-overlay-$NAME_TAG$STAMP.img"
case "$OUT" in "$REPO"/*) echo "refusing to write inside the working tree $REPO (it may be cloud-synced; CLAUDE.md)" >&2; exit 2 ;; esac
if [ -n "$SIGNER" ]; then
  umask 077
fi
mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd -P)/$(basename "$OUT")"
case "$OUT" in "$REPO"/*) echo "refusing to write inside the working tree $REPO" >&2; exit 2 ;; esac
if [ -n "$SIGNER" ]; then
  for path in "$OUT" "$OUT.sha256"; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || { echo "signer overlay output already exists: $path" >&2; exit 2; }
  done
fi

W=$(mktemp -d /tmp/ocbm-overlay.XXXXXX)
trap 'rm -rf "$W"' EXIT
R=$W/root
mkdir -p "$R/bin" "$R/etc" "$R/script"

BUILD_HINT="./build.sh"; [ "$TARGET" = armv7 ] || BUILD_HINT="./build.sh --target $TARGET"
need() { [ -f "$1" ] || { echo "missing: $1 (build first: $BUILD_HINT; the set is installed complete or not at all)" >&2; exit 1; }; }
put() { need "$1"; cp "$1" "$2"; chmod "$3" "$2"; }

# Boot glue for this layout, then the whole OCBM set.
put "$OV/bin/ocbmd-launch" "$R/bin/ocbmd-launch" 755
put "$OV/etc/rc.ocbm" "$R/etc/rc.ocbm" 755
put "$OV/etc/hostapd.conf" "$R/etc/hostapd.conf" 644
put "$OV/etc/udhcpd.conf" "$R/etc/udhcpd.conf" 644
need "$OCBM_SET"
SET_BINS=()
while read -r kind name src; do
  case $kind in
    bin)
      if [ -n "$BINDIR" ]; then src_path="$BINDIR/$name"; else src_path="$REPO/$src"; fi
      put "$src_path" "$R/bin/$name" 755; SET_BINS+=("$R/bin/$name") ;;
    script) put "$REPO/$src" "$R/script/$name" 755 ;;
    ''|'#'*) continue ;;
    *) echo "ocbm-set: unknown kind '$kind'" >&2; exit 1 ;;
  esac
done < "$OCBM_SET"
if [ -n "$SIGNER" ]; then
  put "$SIGNER" "$R/bin/authv3-sign" 700
  SET_BINS+=("$R/bin/authv3-sign")
fi
CHECK_SCRIPTS=()
for s in "$R"/script/*.sh "$R/etc/rc.ocbm" "$R/bin/ocbmd-launch"; do
  [ -f "$s" ] || continue
  sh -n "$s" || { echo "syntax error: $s" >&2; exit 1; }
  CHECK_SCRIPTS+=("$s")
done
# a detached `sh -c` block whose own text matches its `pkill -f "[x]yz"` kills itself (2026-10-30)
python3 -I "$REPO/tools/pkill_selfmatch_check.py" "${CHECK_SCRIPTS[@]}" || { echo "self-matching pkill in a packed script" >&2; exit 1; }
for b in "${SET_BINS[@]}"; do
  file "$b" | grep -q "$ARCH_RE" || { echo "not an $ARCH_NAME binary: $b ($(file -b "$b"))" >&2; exit 1; }
done
# BUNDLE: the identity of this OCBM set as a whole (what ocbmd reports to the host; never compiled into a binary).
# content_id = sha256 over the per-file hashes of everything except BUNDLE and MANIFEST, so it does not depend on
# the stamp or on the gzip/tar framing; the payload sha256 lives in the image header (it cannot be inside itself).
GIT=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo nogit)
DIRTY=0
# tracked changes only: untracked scratch files do not change what was built
[ -n "$(git -C "$REPO" status --porcelain --untracked-files=no 2>/dev/null | head -1)" ] && DIRTY=1
CID=$(cd "$R" && find . -type f | sort | xargs shasum -a 256 | sed 's|  \./|  |' | shasum -a 256 | cut -d' ' -f1)
printf 'bundle_format=1\ncommit=%s\ndirty=%s\nbuilt=%s\ncontent_id=%s\n' \
  "$GIT" "$DIRTY" "$STAMP" "$CID" > "$R/etc/BUNDLE"
chmod 644 "$R/etc/BUNDLE"
(cd "$R" && find . -type f ! -name MANIFEST | sort | xargs shasum -a 256 | sed 's|  \./|  |') > "$R/etc/MANIFEST"
find "$R" -exec touch -h -t 202610300000 {} +

(cd "$R" && find . -mindepth 1 | sort | sed 's|^\./||') > "$W/list"
tar --format ustar --no-recursion --uid 0 --gid 0 --uname root --gname root --no-xattrs --no-mac-metadata \
  -cf "$W/payload.tar" -C "$R" -T "$W/list"
gzip -9 -n -c "$W/payload.tar" > "$W/payload.tgz"

[ "$DIRTY" = 1 ] && GIT="$GIT-dirty"
OMD5=$(md5 -q "$R/bin/ocbmd" 2>/dev/null || md5sum "$R/bin/ocbmd" | cut -c1-32)
VERSION="$STAMP $GIT ocbmd-md5=${OMD5:0:12}"
PBYTES=$(wc -c < "$W/payload.tgz" | tr -d ' ')
PSHA=$(shasum -a 256 "$W/payload.tgz" | cut -d' ' -f1)
HDR=$(printf 'OCBM-OVERLAY 1\npayload_bytes=%s\npayload_sha256=%s\nversion=%s\n' "$PBYTES" "$PSHA" "$VERSION")
HDR="$HDR"$'\n'
[ ${#HDR} -lt 4096 ] || { echo "header too long" >&2; exit 1; }
{ printf '%s' "$HDR"; head -c $((4096 - ${#HDR})) /dev/zero; cat "$W/payload.tgz"; } > "$OUT"

# self-check, the same rules ocbm-overlay applies on the unit
SZ=$(wc -c < "$OUT" | tr -d ' ')
[ "$SZ" -eq $((4096 + PBYTES)) ] || { echo "size mismatch" >&2; exit 1; }
[ -z "$REGION" ] || [ "$SZ" -le "$REGION" ] || { echo "image $SZ B does not fit the region ($REGION B)" >&2; exit 1; }
[ "$(head -n 1 "$OUT")" = "OCBM-OVERLAY 1" ] || { echo "header check failed" >&2; exit 1; }
[ "$(tail -c +4097 "$OUT" | shasum -a 256 | cut -d' ' -f1)" = "$PSHA" ] || { echo "payload hash check failed" >&2; exit 1; }
tail -c +4097 "$OUT" | tar -tzf - | grep -qx 'bin/ocbmd-launch' || { echo "archive has no bin/ocbmd-launch" >&2; exit 1; }
ISHA=$(shasum -a 256 "$OUT" | cut -d' ' -f1)
echo "$ISHA  $(basename "$OUT")" > "$OUT.sha256"
echo "overlay: $OUT"
if [ -n "$REGION" ]; then REGION_TXT="$REGION B"; else REGION_TXT="not defined for $TARGET"; fi
echo "  $SZ B (payload $PBYTES B, unpacked $(du -sk "$R" | cut -f1) KiB), region $REGION_TXT"
echo "  version: $VERSION"
echo "  image sha256 $ISHA"
echo "  contents:"; sed "s/^/    /" "$R/etc/MANIFEST" || true
echo "  on the unit: ocbm-overlay write /tmp/$(basename "$OUT") $ISHA"

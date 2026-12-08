#!/usr/bin/env bash
# ocbm_upgrade_img.sh — build A15W_Update.img: the one-file stock -> OCBM baseline upgrade for the CPC200-CCPA
# (boards/ccpa-imx6ul/upgrade/README.md). The stock updater decrypts it (AES-128-CBC, key = IV =
# 'AutoPlay9uPT4n17', the trailing len%16 bytes in the clear) into a tar.gz, extracts it to /tmp/update and runs
# tmp/once.sh. The tar holds only tmp/:
#   tmp/once.sh tmp/finish.sh                    boards/ccpa-imx6ul/upgrade/img/tmp
#   tmp/ocbm/ocbm-stage                          static armv7 (boards/ccpa-imx6ul/upgrade/build.sh)
#   tmp/ocbm/zImage tmp/ocbm/dtb/<radio>.dtb     the four ccpa-baseline-<radio>.zimg, split (one shared zImage)
#   tmp/ocbm/kernel.sha256                       sha256 of each zImage+DTB (= the .zimg), per radio
#   tmp/ocbm/radio-map                           SDIO id -> radio (boards/ccpa-imx6ul/upgrade/radio-map)
#   tmp/ocbm/ccpa-baseline/rootfs.img(.sha256)   rootfs squashfs + 0xFF to OVERLAY_OFFSET + OCBM overlay (complete set)
#   tmp/ocbm/version tmp/ocbm/MANIFEST
#
# usage: tools/ocbm_upgrade_img.sh --rootfs FILE --overlay FILE
#                                  (--zimg-dir DIR | --zimg none=F --zimg iw416=F --zimg rtl8822cs=F --zimg rtl8822bs=F)
#                                  [--stage FILE] [--out DIR]
#        tools/ocbm_upgrade_img.sh --verify FILE.img
# --stage defaults to $CARGO_TARGET_DIR (else $OCBM_CACHE/cargo-ocbm-stage)/armv7-unknown-linux-musleabihf/release/ocbm-stage.
# Output: $OCBM_CACHE/ocbm-upgrade/<stamp>/ (OCBM_CACHE defaults to ${TMPDIR:-/tmp}/ocbm-cache), never inside the
# tree: stick/A15W_Update.img (copy that file to the root of a FAT32 stick), A15W_Update.img.sha256, build.txt.
set -euo pipefail
export LC_ALL=C COPYFILE_DISABLE=1
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UP="$REPO/boards/ccpa-imx6ul/upgrade"
CHECKS=(python3 -I "$UP/tools/upgrade_checks.py")
KEYHEX=4175746f506c617939755054346e3137   # 'AutoPlay9uPT4n17' (stock A15W .img key, also the IV)
: "${OCBM_CACHE:=${TMPDIR:-/tmp}/ocbm-cache}"

die() { echo "ocbm_upgrade_img: $*" >&2; exit 1; }
# inside_tree PATH: PATH (existing or not) lies inside the working tree (checked on its nearest existing ancestor)
inside_tree() {
    local d=$1
    while [ ! -d "$d" ]; do d=$(dirname "$d"); done
    case "$(cd "$d" && pwd -P)/" in "$(cd "$REPO" && pwd -P)"/*) return 0 ;; esac
    return 1
}
fsize() { wc -c < "$1" | tr -d ' '; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# decrypt IMG OUT: the block-aligned part with -nopad, the remainder appended as is (stock format)
decrypt() {
    local sz t r
    sz=$(fsize "$1"); t=$((sz - sz % 16)); r=$((sz % 16))
    head -c "$t" "$1" | openssl enc -d -aes-128-cbc -nopad -K "$KEYHEX" -iv "$KEYHEX" > "$2"
    [ "$r" -eq 0 ] || tail -c "$r" "$1" >> "$2"
}
encrypt() {
    local sz t r
    sz=$(fsize "$1"); t=$((sz - sz % 16)); r=$((sz % 16))
    head -c "$t" "$1" | openssl enc -e -aes-128-cbc -nopad -K "$KEYHEX" -iv "$KEYHEX" > "$2"
    [ "$r" -eq 0 ] || tail -c "$r" "$1" >> "$2"
}

verify() {
    local img=$1 w
    [ -f "$img" ] || die "--verify: no file $img"
    VW=$(mktemp -d "${TMPDIR:-/tmp}/ocbm-upgrade-verify.XXXXXX")
    w=$VW
    decrypt "$img" "$w/u.tgz"
    [ "$(head -c 2 "$w/u.tgz" | od -An -tx1 | tr -d ' \n')" = 1f8b ] || die "--verify: decrypted data is not gzip (wrong key or not a stock-format .img)"
    gzip -t "$w/u.tgz" || die "--verify: gzip stream damaged"
    echo "== $img: $(fsize "$img") B, sha256 $(sha "$img"); decrypts to gzip ($(fsize "$w/u.tgz") B)"
    tar -tvzf "$w/u.tgz"
    local bad
    bad=$(tar -tzf "$w/u.tgz" | grep -v -E '^(\./)?tmp(/|$)' || true)
    [ -z "$bad" ] || die "--verify: members outside tmp/: $bad"
    if tar -tvzf "$w/u.tgz" | grep -q -E '^[lhcbp]'; then die "--verify: links or special files in the tar"; fi
    mkdir "$w/x"
    tar -xzf "$w/u.tgz" -C "$w/x"
    local p="$w/x/tmp/ocbm" n=0 h f
    [ -f "$p/MANIFEST" ] || die "--verify: no tmp/ocbm/MANIFEST"
    while read -r h f; do
        [ "$(sha "$w/x/tmp/$f")" = "$h" ] || die "--verify: $f does not match MANIFEST"
        n=$((n + 1))
    done < "$p/MANIFEST"
    for f in once.sh finish.sh; do [ -x "$w/x/tmp/$f" ] || die "--verify: tmp/$f missing or not executable"; done
    file "$p/ocbm-stage" | grep -q 'ELF 32-bit LSB.*ARM.*statically linked' || die "--verify: ocbm-stage is not a static armv7 ELF"
    "${CHECKS[@]}" composite "$p/ccpa-baseline/rootfs.img" "$p/ccpa-baseline/rootfs.img.sha256" || die "--verify: rootfs.img fails the flash-rootfs/ocbm-overlay checks"
    local r
    while read -r h r; do
        [ "$(cat "$p/zImage" "$p/dtb/$r.dtb" | shasum -a 256 | cut -d' ' -f1)" = "$h" ] || die "--verify: zImage + dtb/$r.dtb != kernel.sha256"
    done < "$p/kernel.sha256"
    echo "== verified: $n files match MANIFEST; only tmp/; zImage + each DTB match kernel.sha256; version: $(cat "$p/version")"
    rm -rf "$VW"
}
VW="" W=""
trap 'rm -rf ${W:+"$W"} ${VW:+"$VW"}' EXIT

if [ "${1:-}" = --verify ]; then
    [ $# -eq 2 ] || die "usage: --verify FILE.img"
    verify "$2"
    exit 0
fi

ROOTFS="" OVERLAY="" ZDIR="" STAGE="" OUT=""
declare -a ZIMG=()
while [ $# -gt 0 ]; do
    case "$1" in
        --rootfs) ROOTFS=${2:?}; shift 2 ;;
        --overlay) OVERLAY=${2:?}; shift 2 ;;
        --zimg-dir) ZDIR=${2:?}; shift 2 ;;
        --zimg) ZIMG+=("${2:?}"); shift 2 ;;
        --stage) STAGE=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        *) die "unknown argument $1 (see the header of $0)" ;;
    esac
done
if [ -z "$ROOTFS" ] || [ -z "$OVERLAY" ]; then die "--rootfs and --overlay are required (the complete OCBM set is in the overlay)"; fi
if [ -n "$ZDIR" ]; then
    [ ${#ZIMG[@]} -eq 0 ] || die "--zimg-dir and --zimg are exclusive"
    for r in none iw416 rtl8822cs rtl8822bs; do ZIMG+=("$r=$ZDIR/ccpa-baseline-$r.zimg"); done
fi
[ ${#ZIMG[@]} -eq 4 ] || die "need the four radio images (--zimg-dir DIR or four --zimg RADIO=FILE)"
: "${STAGE:=${CARGO_TARGET_DIR:-$OCBM_CACHE/cargo-ocbm-stage}/armv7-unknown-linux-musleabihf/release/ocbm-stage}"
[ -f "$STAGE" ] || die "no ocbm-stage at $STAGE (run boards/ccpa-imx6ul/upgrade/build.sh)"
file "$STAGE" | grep -q 'ELF 32-bit LSB.*ARM.*statically linked' || die "$STAGE is not a static armv7 ELF"
for t in openssl shasum gzip tar file python3; do command -v "$t" > /dev/null || die "$t not found"; done
# the rootfs's own .sha256 (baseline/build.sh output), when present, must match
for f in "$ROOTFS" "$OVERLAY"; do
    [ -f "$f" ] || die "no file $f"
    if [ -f "$f.sha256" ]; then [ "$(cut -d' ' -f1 < "$f.sha256")" = "$(sha "$f")" ] || die "$f does not match $f.sha256"; fi
done

STAMP=$(date -u +%Y%m%dT%H%MZ)
: "${OUT:=$OCBM_CACHE/ocbm-upgrade/$STAMP}"
if inside_tree "$OUT"; then die "output $OUT is inside the working tree"; fi
mkdir -p "$OUT"
[ ! -e "$OUT/stick/A15W_Update.img" ] || die "$OUT/stick/A15W_Update.img exists"
W=$(mktemp -d "${TMPDIR:-/tmp}/ocbm-upgrade-build.XXXXXX")
T="$W/stage/tmp"
P="$T/ocbm"
mkdir -p "$P/ccpa-baseline"

install -m 755 "$UP/img/tmp/once.sh" "$T/once.sh"
install -m 755 "$UP/img/tmp/finish.sh" "$T/finish.sh"
install -m 755 "$STAGE" "$P/ocbm-stage"
install -m 644 "$UP/radio-map" "$P/radio-map"
"${CHECKS[@]}" zimg-split "$P" "${ZIMG[@]}"
"${CHECKS[@]}" compose "$ROOTFS" "$OVERLAY" "$P/ccpa-baseline/rootfs.img"
"${CHECKS[@]}" composite "$P/ccpa-baseline/rootfs.img"
echo "$(sha "$P/ccpa-baseline/rootfs.img")  rootfs.img" > "$P/ccpa-baseline/rootfs.img.sha256"
COMMIT=$(git -C "$REPO" rev-parse --short HEAD 2> /dev/null || echo unknown)
DIRTY=""
if git -C "$REPO" status --porcelain 2> /dev/null | grep -q .; then DIRTY="+dirty"; fi
OVER_VER=$(head -c 4096 "$OVERLAY" | sed -n 's/^version=//p' | tr -cd ' -~' | head -c 100)
echo "ocbm-upgrade $STAMP $COMMIT$DIRTY overlay '$OVER_VER'" > "$P/version"
chmod 644 "$P"/dtb/*.dtb "$P/zImage" "$P/kernel.sha256" "$P/version" "$P/ccpa-baseline/"*
(cd "$T" && find ocbm finish.sh -type f ! -name MANIFEST | sort | while read -r f; do echo "$(shasum -a 256 "$f" | cut -d' ' -f1)  $f"; done) > "$W/MANIFEST"
mv "$W/MANIFEST" "$P/MANIFEST"

# ustar, root-owned, no macOS metadata; members ./tmp/...
if tar --version 2> /dev/null | grep -q bsdtar; then
    TAROPT=(--format ustar --uid 0 --gid 0 --uname root --gname root)
else
    TAROPT=(--format=ustar --owner=0 --group=0 --numeric-owner --sort=name)
fi
(cd "$W/stage" && tar "${TAROPT[@]}" -cf "$W/u.tar" ./tmp)
gzip -9 -n -c "$W/u.tar" > "$W/u.tgz"
mkdir -p "$OUT/stick"
encrypt "$W/u.tgz" "$OUT/stick/A15W_Update.img"
decrypt "$OUT/stick/A15W_Update.img" "$W/back.tgz"
cmp -s "$W/u.tgz" "$W/back.tgz" || die "the .img does not decrypt back to the tar.gz"
verify "$OUT/stick/A15W_Update.img"
echo "$(sha "$OUT/stick/A15W_Update.img")  A15W_Update.img" > "$OUT/A15W_Update.img.sha256"
{
    echo "built $STAMP from $COMMIT$DIRTY"
    echo "A15W_Update.img $(fsize "$OUT/stick/A15W_Update.img") B sha256 $(sha "$OUT/stick/A15W_Update.img")"
    echo "tar.gz $(fsize "$W/u.tgz") B; unpacked payload $(du -sk "$W/stage" | cut -f1) KiB"
    echo "inputs:"
    echo "  rootfs  $(sha "$ROOTFS")  $ROOTFS"
    echo "  overlay $(sha "$OVERLAY")  $OVERLAY ($OVER_VER)"
    for z in "${ZIMG[@]}"; do echo "  zimg    $(sha "${z#*=}")  ${z%%=*} ${z#*=}"; done
    echo "  stage   $(sha "$STAGE")  $STAGE"
    echo "payload MANIFEST:"
    sed 's/^/  /' "$P/MANIFEST"
} > "$OUT/build.txt"
echo "built $OUT/stick/A15W_Update.img ($(fsize "$OUT/stick/A15W_Update.img") B); $OUT/build.txt"

#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# OCBM upgrade, stage 1, on the STOCK CPC200-CCPA firmware (boards/ccpa-imx6ul/upgrade/README.md).
#
# The stock updater (/script/update_box.sh, run by /etc/mdev/udisk_insert.sh when a stick with
# A15W_Update.img is plugged in) decrypts the .img into /tmp/update and runs /tmp/update/tmp/once.sh. A
# non-zero exit here makes it write 3 to /tmp/update_status and stop: nothing is copied into the rootfs.
# On exit 0 it copies /tmp/update/* to / (only tmp/finish.sh is left by then, so only /tmp is touched)
# and runs tmp/finish.sh, which reboots into the staged kernel.
#
# Order: verify the payload -> ocbm-stage --self-test -> --check-stock -> select the radio DTB ->
# --dry-run -> copy + verify the stage-2 bundle (ccpa-baseline/) on the stick -> ocbm-stage (backup to the
# stick, re-read; then the kernel partition, read back; then the env block). Flash is written only in the
# last step, after everything else passed.
#
# No vendor upg/AutoBox.img is in this .img; nothing outside /tmp/update/tmp is in its tar.
U=/tmp/update/tmp
P=$U/ocbm
STICK=/mnt/UPAN
LOG=$STICK/ocbm-upgrade.log
OK_MARK=/tmp/ocbm-upgrade.ok
rm -f "$OK_MARK"

progress() { echo "$1" > /tmp/update_progress; }
stamp() { date '+%Y-%m-%d %H:%M:%S' 2> /dev/null; }
log() {
    echo "$(stamp) once.sh: $*" >> "$LOG" 2> /dev/null
    echo "ocbm-upgrade: $*" > /dev/console 2> /dev/null
}
cleanup() { rm -rf "$P"; }
fail() {
    log "FAILED: $*"
    log "nothing was written to the flash before this point unless a line above says so; the unit keeps the stock firmware"
    cleanup
    sync
    exit 1
}

# ---- the stick (mounted by udisk_insert.sh) must be writable: the log, backup and bundle go there
grep -q " $STICK vfat " /proc/mounts || { echo "ocbm-upgrade: $STICK is not a mounted vfat stick" > /dev/console; cleanup; exit 1; }
echo "" >> "$LOG" 2> /dev/null || { echo "ocbm-upgrade: cannot write $LOG (stick read-only or full)" > /dev/console; cleanup; exit 1; }
log "start: OCBM upgrade stage 1 ($(cat "$P/version" 2> /dev/null)); stock $(cat /etc/software_version 2> /dev/null), kernel $(uname -r)"
progress 10

# ---- payload integrity (MANIFEST: sha256  path, relative to /tmp/update/tmp)
[ -r "$P/MANIFEST" ] || fail "payload has no MANIFEST"
n=0
while read -r h f; do
    [ -n "$h" ] || continue
    g=$(sha256sum "$U/$f" 2> /dev/null | cut -d' ' -f1)
    [ "$g" = "$h" ] || fail "payload file $f: sha256 ${g:-unreadable}, MANIFEST $h"
    n=$((n + 1))
done < "$P/MANIFEST"
[ "$n" -ge 9 ] || fail "MANIFEST lists $n files, expected at least 9"
log "payload: $n files match MANIFEST"
chmod 755 "$P/ocbm-stage"
S=$P/ocbm-stage

"$S" --self-test >> "$LOG" 2>&1 || fail "ocbm-stage --self-test failed on this unit"
progress 15
"$S" --check-stock >> "$LOG" 2>&1 || fail "pre-flight refused (see ocbm-stage lines above)"
progress 20

# ---- radio -> appended DTB. ISOLATED SELECTION (README "Radio selection"): the SDIO vendor:device the stock
# kernel enumerated, looked up in radio-map (from baseline/README.md §2.5). No SDIO function, several
# different ids, or an id not in the map: refused.
select_radio() {
    ids=
    for d in /sys/bus/sdio/devices/*; do
        if [ ! -r "$d/vendor" ] || [ ! -r "$d/device" ]; then continue; fi
        id="$(cat "$d/vendor") $(cat "$d/device")"
        case " $ids " in *" $id "*) ;; *) ids="${ids:+$ids }$id" ;; esac
    done
    # shellcheck disable=SC2086 # split the "vendor device" words on purpose
    set -- $ids
    [ $# -eq 2 ] || { log "radio: SDIO ids found: '${ids}' (need exactly one vendor:device)"; return 1; }
    while read -r v d r; do
        case $v in '#'* | '') continue ;; esac
        [ "$v" = "$1" ] && [ "$d" = "$2" ] && { log "radio: SDIO $1:$2 -> $r"; RADIO=$r; return 0; }
    done < "$P/radio-map"
    log "radio: SDIO $1:$2 is not one the baseline supports (radio-map)"
    return 1
}
RADIO=
select_radio || fail "radio selection refused"
DTB=$P/dtb/$RADIO.dtb
[ -r "$DTB" ] || fail "no DTB for radio $RADIO in the payload"
KSHA=$(while read -r h r; do [ "$r" = "$RADIO" ] && echo "$h"; done < "$P/kernel.sha256")
[ ${#KSHA} -eq 64 ] || fail "no kernel sha256 for radio $RADIO"

"$S" --dry-run --stick "$STICK" --zimage "$P/zImage" --dtb "$DTB" --expect-sha256 "$KSHA" >> "$LOG" 2>&1
rc=$?
case $rc in
    0 | 3) ;;
    *) fail "dry run refused (exit $rc)" ;;
esac
progress 30

# ---- stage-2 bundle onto the stick: ccpa-baseline/rootfs.img (+ .sha256), read by the baseline recovery's
# usb-update (rootfs squashfs + OCBM overlay at +0x800000, one image)
B=$STICK/ccpa-baseline
RSHA=$(cut -d' ' -f1 < "$P/ccpa-baseline/rootfs.img.sha256")
[ ${#RSHA} -eq 64 ] || fail "payload rootfs.img.sha256 is malformed"
mkdir -p "$B" || fail "cannot create $B"
for k in kernel-part.img kernel-part.img.sha256; do
    # a kernel-part.img on the stick would make the baseline recovery try a manual kernel flash
    [ -e "$B/$k" ] && { mv "$B/$k" "$B/$k.moved-by-ocbm-upgrade" || fail "cannot move $B/$k aside"; log "moved $B/$k aside"; }
done
have=
[ -f "$B/rootfs.img" ] && [ "$(sha256sum "$B/rootfs.img" | cut -d' ' -f1)" = "$RSHA" ] && have=1
if [ -z "$have" ]; then
    SIZE=$(wc -c < "$P/ccpa-baseline/rootfs.img")
    FREE=$(df -k "$STICK" | awk 'NR == 2 { print $4 }')
    NEED=$(( (SIZE + 17825792) / 1024 + 1024 ))
    if [ -z "$FREE" ] || [ "$FREE" -lt "$NEED" ]; then fail "stick: ${FREE:-?} KiB free, $NEED KiB needed (bundle + backup)"; fi
    rm -f "$B/rootfs.img" "$B/rootfs.img.sha256" "$B/rootfs.img.part"
    cp "$P/ccpa-baseline/rootfs.img" "$B/rootfs.img.part" || fail "copying rootfs.img to the stick failed"
    sync
    mv "$B/rootfs.img.part" "$B/rootfs.img" || fail "renaming rootfs.img on the stick failed"
fi
cp "$P/ccpa-baseline/rootfs.img.sha256" "$B/rootfs.img.sha256" || fail "copying rootfs.img.sha256 failed"
sync
echo 3 > /proc/sys/vm/drop_caches
[ "$(sha256sum "$B/rootfs.img" | cut -d' ' -f1)" = "$RSHA" ] || fail "rootfs.img on the stick does not read back as $RSHA"
[ "$(cut -d' ' -f1 < "$B/rootfs.img.sha256")" = "$RSHA" ] || fail "rootfs.img.sha256 on the stick does not read back"
log "stage-2 bundle on the stick and verified: ccpa-baseline/rootfs.img sha256 $RSHA"
rm -f "$P/ccpa-baseline/rootfs.img"
progress 40

# ---- backup, kernel partition, env block (the only flash writes; ocbm-stage refuses or restores on doubt)
log "ocbm-stage: backup to ocbm-backup/, then the kernel. Do not unplug the power."
progress 50
"$S" --stick "$STICK" --zimage "$P/zImage" --dtb "$DTB" --expect-sha256 "$KSHA" >> "$LOG" 2>&1
rc=$?
sync
case $rc in
    0) log "kernel staged; env erased" ;;
    3) log "kernel already staged or installed; nothing written" ;;
    4) fail "ocbm-stage refused (exit 4): nothing written to the flash" ;;
    1) fail "ocbm-stage failed after writing and RESTORED the stock kernel partition (verified, exit 1)" ;;
    *)
        log "CRITICAL: ocbm-stage exit $rc: the kernel partition could not be restored. Do not unplug the power; keep this stick (ocbm-backup/ holds this unit's flash backup for an SPI programmer)"
        echo 3 > /tmp/update_status
        cleanup
        sync
        exit 1
        ;;
esac
progress 95
cleanup
touch "$OK_MARK"
log "stage 1 done; finish.sh reboots. Leave the stick in: the baseline recovery installs ccpa-baseline/rootfs.img from it"
sync
exit 0
